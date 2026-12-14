// Tests/SwiftStateTreeTests/ResolverLeakLogTests.swift
//
// #364: a resolver group whose caller stops waiting while resolvers still run logs one warning
// naming the counted kind and the resolvers still running. The kind is the one the gauge moved
// (Review on #1525): a merged CanJoin/OnJoin group is declared `.canJoin`, but an abandonment
// while an OnJoin resolver runs counts as `.onJoin`, and the log says so.

import Foundation
import Logging
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

private final class LeakLogCapture: LogHandler, @unchecked Sendable {
    struct Line: Sendable { let level: Logger.Level; let message: String; let metadata: Logger.Metadata }
    private let lock = NSLock()
    private var stored: [Line] = []
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    /// "logged" once a line is captured, so a test waits for the line by that event.
    let events = EventLog()

    var lines: [Line] { lock.withLock { stored } }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        lock.withLock { stored.append(Line(level: event.level, message: event.message.description, metadata: event.metadata ?? [:])) }
        events.append("logged")
    }
}

private struct HeldExecutor: AnyResolverExecutor {
    let resolverName: String
    let gate: WatermarkGate?

    func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput) {
        // A held resolver ignores the cancellation, as a leaked one does.
        await gate?.enterAndWait()
        return (resolverName, CoreDiffOutput(value: 0))
    }
}

@Suite("The leak log line (#364)", .timeLimit(.minutes(2)))
struct ResolverLeakLogTests {
    private func contexts() -> (LandContext, ResolverContext) {
        let landContext = LandContext(
            landID: "leak-log",
            playerID: PlayerID("p1"),
            clientID: ClientID("c1"),
            sessionID: SessionID("s1"),
            services: LandServices(),
            logger: Logger(label: "test"),
            deviceID: nil,
            metadata: [:],
            emitEventHandler: { _, _ in },
            requestSyncNowHandler: { },
            requestSyncBroadcastOnlyHandler: { }
        )
        return (landContext, ResolverContext(landContext: landContext, currentState: CoreDiffState()))
    }

    @Test("A merged join group abandoned while an OnJoin resolver runs logs onJoin, the kind the gauge counts, and names the resolver")
    func mergedGroupLogsCountedKind() async throws {
        let gate = WatermarkGate()
        defer { gate.release() }
        let capture = LeakLogCapture()
        let logger = Logger(label: "leak-test") { _ in capture }
        let metrics = ResolverDeadlineMetrics()
        let counter = LandAbandonmentCounter()
        let (landContext, resolverContext) = contexts()
        let abandonment = ResolverAbandonment(
            kind: .canJoin, counter: counter, metrics: metrics, canJoinNames: ["canJoinDone"]
        )
        let executors: [any AnyResolverExecutor] = [
            HeldExecutor(resolverName: "canJoinDone", gate: nil),
            HeldExecutor(resolverName: "onJoinHeld", gate: gate),
        ]
        // The deadline's timer waits, once the deadline has passed, until the group has collected
        // the ungated CanJoin resolver's output: it is finished before the timer reads which
        // resolvers still run, so the counted kind never depends on how fast it ran.
        let collected = EventLog()
        let collectedHook: @Sendable (String) -> Void = { collected.append("collected:\($0)") }
        let deadlinePassed: @Sendable () async -> Void = { _ = await collected.waitFor("collected:canJoinDone") }
        do {
            _ = try await ResolverDeadline.$leakLoggerForTesting.withValue(logger) {
                try await ResolverDeadline.$kindOverridesForTesting.withValue([.canJoin: .milliseconds(50)]) {
                    try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                        try await ResolverDeadline.$deadlinePassedForTesting.withValue(deadlinePassed) {
                            try await ResolverExecutor.$outputCollectedForTesting.withValue(collectedHook) {
                                try await ResolverExecutor.executeResolvers(
                                    executors: executors,
                                    resolverContext: resolverContext,
                                    landContext: landContext,
                                    abandonment: abandonment
                                )
                            }
                        }
                    }
                }
            }
            Issue.record("Expected the group to time out")
        } catch let error as ResolverExecutionError {
            guard case .timedOut(let names, _) = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
            #expect(names == ["onJoinHeld"])
        }
        // The gauge that moved is onJoin, and the log names the same kind.
        #expect(counter.count(.onJoin) == 1 && counter.count(.canJoin) == 0)
        // The caller resumes before the timer task logs: wait for the line by its event.
        try #require(await capture.events.waitFor("logged"), "no leak line was logged")
        let lines = capture.lines
        try #require(lines.count == 1, "\(lines)")
        #expect(lines[0].level == .warning)
        #expect(lines[0].metadata["kind"] == .string("onJoin"), "\(lines[0].metadata)")
        #expect(lines[0].metadata["resolvers"] == .string("onJoinHeld"))
        #expect(lines[0].message.contains("onJoinHeld") && lines[0].message.contains("(onJoin)"), "\(lines[0].message)")
        gate.release()
        await abandonment.waitUntilEnded()
        #expect(counter.count(.onJoin) == 0)
    }
}
