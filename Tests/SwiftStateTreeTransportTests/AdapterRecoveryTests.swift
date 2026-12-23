import Foundation
import Logging
import Synchronization
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurns

/// Sample the real logger callbacks synchronously on the shared executor. Never borrow
/// the model to inspect a failed ordering while the machine still owns it.
private final class RecoveryTrace: Sendable {
    private let events = Mutex<[String]>([])
    private let observer = Mutex<(@Sendable (Bool) -> String)?>(nil)

    func observe(_ fixture: HostRemovalFixture) {
        observer.withLock { callback in
            callback = { [weak adapter = fixture.adapter, weak live = fixture.keeper.liveTurns] overflow in
                guard let adapter, let live else { return "fixture gone" }
                let writing = live.assumeIsolated { $0.core.isStepping }
                if overflow { return writing ? "keeper overflow" : "overflow" }
                if writing { return "recovered during keeper write" }
                return adapter.assumeIsolated { adapter in
                    if adapter.core.isStepping { return "recovered during adapter write" }
                    if adapter.sessionsRemovedByHost != 0 { return "recovered after retirement" }
                    return adapter.core.read { $0.sessions.joinAttempts.isEmpty } ? "recovered" : "recovered before decision"
                }
            }
        }
    }

    func record(overflow: Bool) {
        let event = observer.withLock { $0 }?(overflow) ?? "unexpected report"
        events.withLock { $0.append(event) }
    }

    var log: [String] { events.withLock { $0 } }
}

private struct NoticeReporter: LogHandler {
    let trace: RecoveryTrace
    var logLevel: Logger.Level = .warning
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        switch event.message.description {
        case "The full adapter mailbox refused a keeper entry notice": trace.record(overflow: true)
        case "Entry notices recovered after an overflow": trace.record(overflow: false)
        default: break
        }
    }
}

private extension TransportAdapter {
    func fillNoticeMailbox() {
        for _ in 0..<(mailbox?.capacity ?? 0) {
            if !post(.entryRemoved(PlayerID("filler"), Epoch(rawValue: 1))) { break }
        }
    }

    /// The watermark selected the mail but it has not stepped yet. Fill behind
    /// it and refuse a notice, so that this exact mail must publish recovery first.
    func overflowOnNextTake() {
        core.hooks.onMailboxCheckForTesting = { [weak self] in
            guard let self else { return }
            self.assumeIsolated { adapter in
                adapter.core.hooks.onMailboxCheckForTesting = nil
                adapter.fillNoticeMailbox()
                adapter.entryNoticeSink.post(.removed(PlayerID("lost"), Epoch(rawValue: 1)))
            }
        }
    }

    #if DEBUG
    func holdNoticeWake(_ gate: TestGate) {
        core.hooks.onEdgeWakeHoldForTesting = { { await gate.arrive() } }
        fillNoticeMailbox()
    }
    #endif
}

@Suite("Adapter notice recovery after the mail step (#1625 P9)")
struct AdapterRecoveryTests {
    private func fixture(_ trace: RecoveryTrace) async throws -> HostRemovalFixture {
        let logger = Logger(label: "notice") { _ in NoticeReporter(trace: trace) }
        let f = try await HostRemovalFixture(logger: logger)
        trace.observe(f)
        return f
    }

    @Test("Each mail recovers once before its decision or retirement", .callsOnly("recovery before the decision: by mail the hold's notice waits behind the reply already in the mailbox; by mail: MailedJoinPathTests › listingAfterTheReply"), arguments: [true, false])
    func recoveryOutsideAdapterBorrow(join: Bool) async throws {
        let trace = RecoveryTrace()
        let f = try await fixture(trace)
        let dropped = await f.adapter.coreDroppedOutputsForTesting
        if join {
            // The answer is now a query. Post real mail immediately before it so
            // recovery still has to run while the start awaits its decision.
            await f.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { [adapter = f.adapter] in
                await adapter.overflowOnNextTake()
                adapter.entryNoticeSink.post(.removed(PlayerID("before-answer"), Epoch(rawValue: 1)))
            })
            _ = try await f.join("p1", session: "s1", client: "c1")
        } else {
            _ = try await f.join("p1", session: "s1", client: "c1")
            let generation = try #require(await f.generation("p1"))
            await f.adapter.overflowOnNextTake()
            f.adapter.entryNoticeSink.post(.removed(PlayerID("p1"), generation))
        }
        await f.takeNotices()
        await f.takeNotices()
        #expect(trace.log == ["overflow", join ? "recovered before decision" : "recovered"])
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(await f.adapter.sessionsRemovedByHost == (join ? 0 : 1))
        #expect(await f.adapter.coreDroppedOutputsForTesting == dropped)
    }

    #if DEBUG
    @Test("A genuine keeper removal reports overflow inside the posting step")
    func overflowInsideKeeperBorrow() async throws {
        let trace = RecoveryTrace()
        let f = try await fixture(trace)
        _ = try await f.join("p1", session: "s1", client: "c1")
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.holdNoticeWake(gate)
        try #require(await gate.waitForArrivals(1))
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        gate.open()
        await f.takeNotices()
        #expect(trace.log == ["keeper overflow", "recovered"])
        #expect(f.adapter.entryNoticeSink.refusedDeliveries == 1)
    }
    #endif

    @Test("A live sink needs no report")
    func nonFullMailboxDoesNotRecover() async throws {
        let trace = RecoveryTrace()
        let f = try await fixture(trace)
        _ = try await f.join("p1", session: "s1", client: "c1")
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        await f.takeNotices()
        #expect(trace.log.isEmpty)
    }

    @Test("Neither a closed gate nor teardown suppresses recovery", arguments: [true, false])
    func recoveryAfterClosure(teardown: Bool) async throws {
        let trace = RecoveryTrace()
        let f = try await fixture(trace)
        if teardown {
            await f.adapter.endSessionTicketsForTeardown()
        } else {
            f.adapter.outputGate.close(LandFailure(kind: .syncEncode, detail: "closed", position: .init(stage: .syncPhase)))
        }
        await f.adapter.overflowOnNextTake()
        f.adapter.entryNoticeSink.post(.removed(PlayerID("unused"), Epoch(rawValue: 1)))
        await f.takeNotices()
        #expect(trace.log == ["overflow", "recovered"])
    }
}
