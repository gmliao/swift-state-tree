// Sources/SwiftStateTreeTesting/DeterminismCheck.swift
//
// A land author's determinism check (#854): one script, applied to several live keepers of the
// same land, compared after every tick. Plan: Notes/plans/2026-12-03-determinism-test-helper.md.

import Foundation
import SwiftStateTree

/// Runs a land's handlers on one script several times and fails when two runs differ.
///
/// Replay re-runs a land's handlers and expects the same state. A handler that reads the clock,
/// shares a counter between lands, or walks a dictionary in hash order passes its own tests and
/// fails only in replay. This check finds those in a unit test:
///
/// - Two keepers, A and B, take the script in lockstep. After every tick their full state
///   snapshots (every `@Sync` field) are compared, and so is each input's outcome at intake.
/// - After A and B are released, a third keeper, C, runs the script alone and is compared with
///   A's run. C's storage lands at other addresses, which is what catches some hash-order
///   dependencies that lockstep doesn't.
/// - `sessions` repeats both.
/// - `trace` compares the per-tick hashes with a file written by an earlier process. Each process
///   has its own hash seed, so this catches a dictionary walked in hash order inside a handler,
///   which one process catches only sometimes.
///
/// Every keeper gets the same land ID, so the same RNG seed. What it doesn't catch: action
/// responses (a tick land acknowledges an action at intake and runs its handler in the tick, so
/// the response isn't returned to the caller), values that only go out in server events,
/// `@Internal` properties until they reach a `@Sync` field,
/// nondeterminism shared by every run (a service that answers the same in each), and the
/// framework's own replay bugs. `SWIFT_DETERMINISTIC_HASHING` must be unset: it hides the
/// hash-order class, so the check refuses to run with it.
///
/// Every failure is a thrown `DeterminismFailure`, so the check works under Swift Testing and
/// XCTest:
///
/// ```swift
/// @Test func handlersAreDeterministic() async throws {
///     try await DeterminismCheck.run(
///         myLand, initialState: MyState(),
///         script: [.join("p1"), .action("p1", Move(dx: 1)), .ticks(600)],
///         ticks: 600
///     )
/// }
/// ```
public enum DeterminismCheck {
    /// Checks `definition`'s handlers on `script`.
    ///
    /// - Parameters:
    ///   - definition: The land.
    ///   - initialState: Called once per keeper.
    ///   - services: The land's services, the same instance in every keeper. A service with
    ///     state shared by the keepers (a counter) is caught as a divergence.
    ///   - script: The inputs, in order; `.ticks(n)` steps every run `n` ticks.
    ///   - ticks: The sum of the script's `.ticks` steps, stated again so a script edit that
    ///     drops a `.ticks` step fails (`scriptTickMismatch`) instead of checking less.
    ///   - sessions: How many times A, B and C run.
    ///   - trace: A file of the per-tick hashes. Missing or written for another script, it fails
    ///     unless `SST_DETERMINISM_TRACE_UPDATE` is truthy, which writes it instead of comparing.
    /// - Throws: `DeterminismFailure`.
    public static func run<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>,
        initialState: @autoclosure () -> State,
        services: LandServices = LandServices(),
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int = 1,
        trace: URL? = nil
    ) async throws {
        try await run(
            definition, initialState: initialState(), services: services, script: script,
            ticks: ticks, sessions: sessions, trace: trace,
            environment: defaultEnvironment
        )
    }

    /// Checks a land that declares its services type, with `resolverServices` as its value.
    ///
    /// The parameters are `run(_:initialState:services:script:ticks:sessions:trace:)`'s.
    public static func run<State: StateNodeProtocol, Services: Sendable>(
        _ land: TypedLand<State, Services>,
        resolverServices: Services,
        initialState: @autoclosure () -> State,
        services: LandServices = LandServices(),
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int = 1,
        trace: URL? = nil
    ) async throws {
        try await check(
            land.definition, script: script, ticks: ticks, sessions: sessions, trace: trace,
            environment: defaultEnvironment
        ) { landID in
            LandKeeper(
                land: land, resolverServices: resolverServices, initialState: initialState(),
                services: services, autoStartLoops: false, enableLoopPhaseOffset: false, landID: landID
            )
        }
    }

    /// The environment the public `run`s read.
    static var defaultEnvironment: [String: String] { ProcessInfo.processInfo.environment }

    /// `run` with the environment passed in, for the check's own tests. `inProcess: false` runs
    /// one keeper and only compares it with the trace: the cross-process tests use it, so an
    /// in-process catch, which is probabilistic for a hash-order walk, can't stop the trace
    /// being written.
    static func run<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>,
        initialState: @autoclosure () -> State,
        services: LandServices = LandServices(),
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int = 1,
        trace: URL? = nil,
        environment: [String: String],
        inProcess: Bool = true
    ) async throws {
        try await check(
            definition, script: script, ticks: ticks, sessions: sessions, trace: trace,
            environment: environment, inProcess: inProcess
        ) { landID in
            LandKeeper(
                definition: definition, initialState: initialState(),
                services: services, autoStartLoops: false, enableLoopPhaseOffset: false, landID: landID
            )
        }
    }

    // MARK: - The check

    static func check<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>,
        script: [DeterminismStep],
        ticks: Int,
        sessions: Int,
        trace: URL?,
        environment: [String: String],
        inProcess: Bool = true,
        makeKeeper: (String) async -> LandKeeper<State>
    ) async throws {
        if let hashing = environment[DeterminismEnvKeys.deterministicHashing], !hashing.isEmpty {
            throw DeterminismFailure.deterministicHashingSet
        }
        guard definition.lifetimeHandlers.tickInterval != nil else {
            throw DeterminismFailure.ticklessLand
        }
        let scripted = script.reduce(0) { total, step in
            if case let .ticks(n) = step.kind { return total + n }
            return total
        }
        guard scripted == ticks else {
            throw DeterminismFailure.scriptTickMismatch(declared: ticks, scripted: scripted)
        }
        precondition(sessions >= 1, "DeterminismCheck.run: sessions must be at least 1")

        let landID = "determinism:\(definition.id)"
        var firstRecord: RunRecord?
        if !inProcess {
            var record = RunRecord()
            try await drive(
                [await makeKeeper(landID)], script: script, labels: ["A"], session: 1, record: &record,
                expected: nil
            )
            firstRecord = record
        }
        for session in 1...sessions where inProcess {
            // A and B in lockstep; A's run is recorded for C and the trace. Both are released at
            // the end of this scope, before C is made.
            var record = RunRecord()
            do {
                let a = await makeKeeper(landID)
                let b = await makeKeeper(landID)
                try await drive(
                    [a, b], script: script, labels: ["A", "B"], session: session, record: &record,
                    expected: nil
                )
            }
            do {
                let c = await makeKeeper(landID)
                var unused = RunRecord()
                try await drive(
                    [c], script: script, labels: ["C"], session: session, record: &unused,
                    expected: record
                )
            }
            if firstRecord == nil { firstRecord = record }
        }

        if let trace, let record = firstRecord {
            try compareTrace(
                at: trace, record: record,
                fingerprint: fingerprint(definition, script: script, ticks: ticks),
                update: EnvHelpers.getEnvBool(
                    key: DeterminismEnvKeys.traceUpdate, defaultValue: false, environment: environment
                )
            )
        }
    }

    /// One run's observations, kept from A for C and the trace.
    struct RunRecord {
        /// Each input's outcome, in script order, with the tick it was applied before.
        var outcomes: [(tick: Int64, inputs: [String], outcome: String)] = []
        /// The snapshot after each tick.
        var snapshots: [StateSnapshot] = []
        /// The inputs applied before each tick.
        var tickInputs: [[String]] = []
    }

    /// Applies `script` to `keepers`, comparing them with each other after every input and tick
    /// (lockstep), or with `expected` (one keeper, C). Records the first keeper's run.
    private static func drive<State: StateNodeProtocol>(
        _ keepers: [LandKeeper<State>],
        script: [DeterminismStep],
        labels: [String],
        session: Int,
        record: inout RunRecord,
        expected: RunRecord?
    ) async throws {
        let between = expected == nil
            ? "\(labels.joined(separator: " and ")), session \(session)"
            : "A and \(labels[0]), session \(session)"
        for keeper in keepers { await keeper.awaitInitialization() }

        var tick: Int64 = 0
        var inputs: [String] = []
        var outcomeIndex = 0
        for step in script {
            if case let .ticks(n) = step.kind {
                for _ in 0..<n {
                    // An action with resolvers is a job that delivers its action when its
                    // resolvers end; a tick land applies it at the next tick after that. Every
                    // keeper steps only once its jobs have delivered, so one keeper's slower
                    // resolver can't move its action to a later tick than another's.
                    for keeper in keepers { await keeper.waitForActionJobs() }
                    var snapshots: [StateSnapshot] = []
                    for (index, keeper) in keepers.enumerated() {
                        await keeper.stepTickOnce()
                        snapshots.append(try await snapshot(of: keeper, run: labels[index]))
                    }
                    let reference = expected.map { $0.snapshots[Int(tick)] } ?? snapshots[0]
                    for other in (expected == nil ? snapshots.dropFirst() : snapshots[...]) where other != reference {
                        throw DeterminismFailure.diverged(
                            tick: tick, between: between, inputs: inputs,
                            fields: differingFields(reference, other), outcome: nil,
                            hashes: (hash(reference), hash(other))
                        )
                    }
                    record.snapshots.append(snapshots[0])
                    record.tickInputs.append(inputs)
                    inputs = []
                    tick += 1
                }
                continue
            }

            inputs.append(step.description)
            var outcomes: [String] = []
            for keeper in keepers {
                outcomes.append(await apply(step, to: keeper))
            }
            let reference = expected.map { $0.outcomes[outcomeIndex].outcome } ?? outcomes[0]
            for other in (expected == nil ? outcomes.dropFirst() : outcomes[...]) where other != reference {
                throw DeterminismFailure.diverged(
                    tick: tick, between: between, inputs: inputs, fields: [],
                    outcome: "\(reference) vs \(other)",
                    hashes: (hashString(reference), hashString(other))
                )
            }
            record.outcomes.append((tick: tick, inputs: inputs, outcome: outcomes[0]))
            outcomeIndex += 1
        }
    }

    /// Applies one input and describes its outcome at intake: accepted, an action job started,
    /// a server input's outcome, or the error any input threw. A tick land acknowledges an
    /// action at intake and runs its handler in the tick, so the handler's response isn't seen
    /// here (`LandKeeper.submit`'s tick-land branch).
    private static func apply<State: StateNodeProtocol>(
        _ step: DeterminismStep, to keeper: LandKeeper<State>
    ) async -> String {
        do {
            switch step.kind {
            case let .join(player):
                let ids = ids(player)
                try await keeper.join(playerID: ids.player, clientID: ids.client, sessionID: ids.session)
                return "joined"
            case let .leave(player):
                let ids = ids(player)
                try await keeper.leave(playerID: ids.player, clientID: ids.client, sessionID: ids.session)
                return "left"
            case let .action(player, typeIdentifier, payload):
                let ids = ids(player)
                // Not awaited: a job's result comes after a tick, which the driver steps only
                // after this returns. `waitForActionJobs` before the tick lets the job deliver.
                switch try await keeper.submitAction(
                    ActionEnvelope(typeIdentifier: typeIdentifier, payload: payload),
                    playerID: ids.player, clientID: ids.client, sessionID: ids.session
                ) {
                case .completed: return "accepted"
                case .pending: return "accepted, resolving"
                }
            case let .event(player, event):
                let ids = ids(player)
                try await keeper.handleClientEvent(
                    event, playerID: ids.player, clientID: ids.client, sessionID: ids.session
                )
                return "sent"
            case let .serverInput(input):
                return "\(await submit(input, to: keeper))"
            case .ticks:
                preconditionFailure("DeterminismCheck: .ticks is stepped, not applied")
            }
        } catch {
            return "error \(String(reflecting: error))"
        }
    }

    private static func submit<State: StateNodeProtocol, I: ServerInputPayload>(
        _ input: I, to keeper: LandKeeper<State>
    ) async -> ServerInputOutcome {
        await keeper.submitServerInput(input)
    }

    private static func ids(_ player: String) -> (player: PlayerID, client: ClientID, session: SessionID) {
        (PlayerID(player), ClientID("determinism-client-\(player)"), SessionID("determinism-session-\(player)"))
    }

    private static func snapshot<State: StateNodeProtocol>(
        of keeper: LandKeeper<State>, run: String
    ) async throws -> StateSnapshot {
        if let failure = keeper.failure {
            throw DeterminismFailure.landFailed(run: run, reason: failure.description)
        }
        let state = await keeper.currentState()
        do {
            return try state.fullStateSnapshot()
        } catch {
            throw DeterminismFailure.landFailed(run: run, reason: "its state didn't convert: \(error)")
        }
    }

    // MARK: - Hashes

    private static func sortedEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// The snapshot's hash: FNV-1a 64 over its sorted-key JSON.
    static func hash(_ snapshot: StateSnapshot) -> String {
        guard let data = try? sortedEncoder().encode(snapshot) else { return "<unencodable>" }
        return DeterministicHash.toHex64(DeterministicHash.fnv1a64(data))
    }

    static func hashString(_ text: String) -> String {
        DeterministicHash.toHex64(DeterministicHash.fnv1a64(Data(text.utf8)))
    }

    /// The top-level fields whose values differ, sorted.
    private static func differingFields(_ lhs: StateSnapshot, _ rhs: StateSnapshot) -> [String] {
        Set(lhs.values.keys).union(rhs.values.keys)
            .filter { lhs.values[$0] != rhs.values[$0] }
            .sorted()
    }

    // MARK: - Trace

    /// The trace file's contents.
    struct Trace: Codable, Equatable {
        var format: Int = 1
        /// The script's and the land schema's hash: a trace is valid only for both.
        var fingerprint: String
        /// The state hash after each tick.
        var ticks: [String]
        /// Each input's outcome hash, in script order.
        var outcomes: [String]
    }

    /// The hash of the script, the tick count and the land's schema.
    static func fingerprint<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>, script: [DeterminismStep], ticks: Int
    ) -> String {
        var text = "ticks \(ticks)\n" + script.map(\.description).joined(separator: "\n")
        let schema = (try? AnyLandDefinition(definition).extractSchema())
            .flatMap { try? sortedEncoder().encode($0) }
            .map { String(decoding: $0, as: UTF8.self) }
        text += "\nschema " + (schema ?? "state \(String(reflecting: State.self))")
        return hashString(text)
    }

    static func compareTrace(at url: URL, record: RunRecord, fingerprint: String, update: Bool) throws {
        let current = Trace(
            fingerprint: fingerprint,
            ticks: record.snapshots.map(hash),
            outcomes: record.outcomes.map { hashString($0.outcome) }
        )
        if update {
            let encoder = sortedEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try encoder.encode(current).write(to: url, options: .atomic)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DeterminismFailure.traceMissing(url)
        }
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Trace.self, from: data) else {
            throw DeterminismFailure.traceStale(url, expected: fingerprint, found: "unreadable")
        }
        guard stored.format == current.format, stored.fingerprint == fingerprint,
              stored.ticks.count == current.ticks.count, stored.outcomes.count == current.outcomes.count else {
            throw DeterminismFailure.traceStale(url, expected: fingerprint, found: stored.fingerprint)
        }
        // The first difference in script order: an input's outcome before the tick it precedes.
        var outcomeIndex = 0
        for tick in current.ticks.indices {
            while outcomeIndex < record.outcomes.count, record.outcomes[outcomeIndex].tick == Int64(tick) {
                if stored.outcomes[outcomeIndex] != current.outcomes[outcomeIndex] {
                    let entry = record.outcomes[outcomeIndex]
                    throw DeterminismFailure.diverged(
                        tick: entry.tick, between: "this run and the trace", inputs: entry.inputs,
                        fields: [], outcome: "outcome of \(entry.inputs.last ?? "an input") differs: \(entry.outcome)",
                        hashes: (stored.outcomes[outcomeIndex], current.outcomes[outcomeIndex])
                    )
                }
                outcomeIndex += 1
            }
            if stored.ticks[tick] != current.ticks[tick] {
                throw DeterminismFailure.diverged(
                    tick: Int64(tick), between: "this run and the trace", inputs: record.tickInputs[tick],
                    fields: [], outcome: nil, hashes: (stored.ticks[tick], current.ticks[tick])
                )
            }
        }
        for index in outcomeIndex..<current.outcomes.count where stored.outcomes[index] != current.outcomes[index] {
            let entry = record.outcomes[index]
            throw DeterminismFailure.diverged(
                tick: entry.tick, between: "this run and the trace", inputs: entry.inputs,
                fields: [], outcome: "outcome of \(entry.inputs.last ?? "an input") differs: \(entry.outcome)",
                hashes: (stored.outcomes[index], current.outcomes[index])
            )
        }
    }
}
