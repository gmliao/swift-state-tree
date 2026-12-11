// Tests/SwiftStateTreeTestingTests/DeterminismTraceTests.swift
//
// The determinism check's trace file (#854): in-process rules, and the two halves of the CI
// step "Determinism trace across processes".

import Foundation
import Testing
import SwiftStateTree
@testable import SwiftStateTreeTesting

private let update = [DeterminismEnvKeys.traceUpdate: "1"]

private func temporaryTrace() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("determinism-\(UUID().uuidString)")
        .appendingPathComponent("trace.json")
}

private func runTrace(
    _ flaw: DetFlaw, at url: URL, script: [DeterminismStep] = detScript, ticks: Int = 5,
    environment: [String: String]
) async throws {
    try await DeterminismCheck.run(
        detLand(flaw), initialState: DetState(), script: script, ticks: ticks, trace: url,
        environment: environment
    )
}

@Suite("DeterminismCheck trace")
struct DeterminismTraceTests {
    @Test("With the update variable set, a missing trace is written; without it, it then compares")
    func writtenThenCompared() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await runTrace(.none, at: url, environment: update)
        #expect(FileManager.default.fileExists(atPath: url.path))
        try await runTrace(.none, at: url, environment: [:])
    }

    @Test("Without the update variable, a missing trace fails and isn't written")
    func missingFails() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let error = await #expect(throws: DeterminismFailure.self) {
            try await runTrace(.none, at: url, environment: [:])
        }
        guard case .traceMissing = error else {
            Issue.record("expected traceMissing, got \(String(describing: error))")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A trace written for another script is stale")
    func otherScriptIsStale() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await runTrace(.none, at: url, environment: update)
        var other = detScript
        other.append(.ticks(1))
        let error = await #expect(throws: DeterminismFailure.self) {
            try await runTrace(.none, at: url, script: other, ticks: 6, environment: [:])
        }
        guard case .traceStale = error else {
            Issue.record("expected traceStale, got \(String(describing: error))")
            return
        }
    }

    @Test("A script edit that keeps the tick count is stale too")
    func sameCountEditIsStale() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await runTrace(.none, at: url, environment: update)
        var edited = detScript
        edited[2] = .action("p1", DetBump(tag: "z"))
        do {
            try await runTrace(.none, at: url, script: edited, environment: [:])
            Issue.record("expected traceStale")
        } catch let DeterminismFailure.traceStale(_, expected, found) {
            #expect(expected != found)
        }
    }

    @Test("An unreadable trace, or one in another format, is stale")
    func unreadableOrOtherFormatIsStale() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await runTrace(.none, at: url, environment: update)
        var trace = try JSONDecoder().decode(DeterminismCheck.Trace.self, from: Data(contentsOf: url))
        // Format 3 since a join's tick is in the trace (#954 5c); the previous format reads stale.
        #expect(trace.format == 3)
        trace.format = 2
        try JSONEncoder().encode(trace).write(to: url)
        do {
            try await runTrace(.none, at: url, environment: [:])
            Issue.record("expected traceStale")
        } catch let DeterminismFailure.traceStale(_, _, found) {
            #expect(found == "format 2")
        }
        try Data("not a trace".utf8).write(to: url)
        do {
            try await runTrace(.none, at: url, environment: [:])
            Issue.record("expected traceStale")
        } catch let DeterminismFailure.traceStale(_, _, found) {
            #expect(found == "unreadable")
        }
    }

    @Test("An input whose outcome at intake differs from the trace's fails before its tick")
    func outcomeDivergesFromTheTrace() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let script: [DeterminismStep] = [.join("p1"), .ticks(1)]
        // The same land ID and state: only CanJoin's answer differs, which the fingerprint
        // doesn't see. Each land is deterministic, so only the trace can tell them apart.
        try await DeterminismCheck.run(
            detJoinGateLand { false }, initialState: DetState(), script: script, ticks: 1, trace: url,
            environment: update
        )
        do {
            try await DeterminismCheck.run(
                detJoinGateLand { true }, initialState: DetState(), script: script, ticks: 1, trace: url,
                environment: [:]
            )
            Issue.record("expected diverged")
        } catch let DeterminismFailure.diverged(tick, between, inputs, fields, outcome, _) {
            #expect(tick == 0)
            #expect(between == "this run and the trace")
            #expect(inputs == [detJoinInput("p1")])
            #expect(fields.isEmpty)
            #expect(outcome != nil)
        }
    }

    @Test("A changed tick hash fails at that tick")
    func changedHashDiverges() async throws {
        let url = temporaryTrace()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await runTrace(.none, at: url, environment: update)
        var trace = try JSONDecoder().decode(DeterminismCheck.Trace.self, from: Data(contentsOf: url))
        // The leave's tick: two later on the join flow, where each of the two joins took one.
        let leaveTick = 3 + 2 * Int(detJoinTicks)
        trace.ticks[leaveTick] = "0000000000000000"
        try JSONEncoder().encode(trace).write(to: url)
        let error = await #expect(throws: DeterminismFailure.self) {
            try await runTrace(.none, at: url, environment: [:])
        }
        guard case let .diverged(tick, between, inputs, _, outcome, _) = error else {
            Issue.record("expected diverged, got \(String(describing: error))")
            return
        }
        #expect(tick == Int64(leaveTick))
        #expect(between == "this run and the trace")
        #expect(inputs == [#".leave("p2")"#])
        #expect(outcome == nil)
    }
}

// MARK: - Across processes (CI)

/// The directory the CI step names; unset, the cross-process tests don't run.
private let traceDirectory = ProcessInfo.processInfo.environment["SST_DETERMINISM_TRACE_DIR"]
    .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

/// The lands the CI step traces: a deterministic control and the two dictionary walks.
private let crossProcessFlaws: [DetFlaw] = [.none, .stateDictWalk, .localDictWalk]

/// Each land runs alone (`inProcess: false`), so an in-process catch can't stop the trace being
/// written; the land ID differs per flaw only in the trace's name.
private func crossProcessRun(_ flaw: DetFlaw, in directory: URL) async throws {
    try await DeterminismCheck.run(
        detLand(flaw), initialState: DetState(), script: detScript, ticks: 5,
        trace: directory.appendingPathComponent("\(flaw.rawValue).json"),
        environment: DeterminismCheck.defaultEnvironment, inProcess: false
    )
}

/// The CI step's first process: run with `SST_DETERMINISM_TRACE_UPDATE=1`, it writes one trace
/// per land. Reading the update variable from the process environment is what this step checks.
@Suite("DeterminismTraceWriteTests", .enabled(if: traceDirectory != nil))
struct DeterminismTraceWriteTests {
    @Test("Writes a trace for the control land and both dictionary walks")
    func write() async throws {
        let directory = try #require(traceDirectory)
        for flaw in crossProcessFlaws {
            try await crossProcessRun(flaw, in: directory)
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(flaw.rawValue).json").path))
        }
    }
}

/// The CI step's second process: without the variable, it compares against the first process's
/// traces. Its hash seed differs, so both walks diverge, and the control land still passes: a
/// fingerprint or hash that varied per process would fail the control too.
@Suite("DeterminismTraceCompareTests", .enabled(if: traceDirectory != nil))
struct DeterminismTraceCompareTests {
    @Test("The control land matches the previous process's trace")
    func controlMatches() async throws {
        try await crossProcessRun(.none, in: try #require(traceDirectory))
    }

    @Test("Both dictionary walks diverge from the previous process's trace", arguments: [DetFlaw.stateDictWalk, .localDictWalk])
    func walksDiverge(_ flaw: DetFlaw) async throws {
        let directory = try #require(traceDirectory)
        let error = await #expect(throws: DeterminismFailure.self) {
            try await crossProcessRun(flaw, in: directory)
        }
        guard case let .diverged(_, between, _, _, _, _) = error else {
            Issue.record("expected diverged, got \(String(describing: error))")
            return
        }
        #expect(between == "this run and the trace")
    }
}
