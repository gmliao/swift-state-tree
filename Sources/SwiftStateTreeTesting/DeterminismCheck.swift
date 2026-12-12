// Sources/SwiftStateTreeTesting/DeterminismCheck.swift
//
// A land author's determinism check (#854): one script, applied to several live keepers of the
// same land, compared after every tick. Plan: Notes/plans/2026-12-03-determinism-test-helper.md.

import Foundation
import Synchronization
import SwiftStateTree

/// The joins each keeper replied to, by session (#1154 D3): set through the harness seam's
/// `joinReplied`, in the keeper's segment that fixed the reply, so a tick land's join is
/// answered by its own mark, not by a count of every join the keeper finished.
private final class DeterminismJoinReplies: Sendable {
    private let replies = Mutex<[SessionID: Int]>([:])
    func mark(_ session: SessionID) { replies.withLock { $0[session, default: 0] += 1 } }
    func count(_ session: SessionID) -> Int { replies.withLock { $0[session, default: 0] } }
}

/// Runs a land's handlers on one script several times and fails when two runs differ.
///
/// Replay re-runs a land's handlers and expects the same state. A handler that reads the clock,
/// shares a counter between lands, or walks a dictionary in hash order passes its own tests and
/// fails only in replay. This check finds those in a unit test:
///
/// - Two keepers, A and B, take the script in lockstep. After every tick their full state
///   snapshots (every `@Sync` field) are compared, and so is each input's outcome at intake.
///   A resolver that never returns hangs the check: the wait after each action has no deadline.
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
/// the response isn't returned to the caller), an action job's resolver failure except through
/// its effect on state, steps after the script's last `.ticks` except through their outcome at
/// intake, values that only go out in server events, `@Internal` properties until they reach a
/// `@Sync` field, nondeterminism shared by every run (a service that answers the same in each),
/// and the framework's own replay bugs. `SWIFT_DETERMINISTIC_HASHING` must be unset: it hides
/// the hash-order class, so the check refuses to run with it.
///
/// A check failure is a thrown `DeterminismFailure`, so the check works under Swift Testing and
/// XCTest; writing the trace file can also throw Foundation's I/O error. For example:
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
    ///   - services: The land's services, the same instance in every keeper. A
    ///     `PureLandService` with state shared by the keepers (a counter, which breaks the pure
    ///     contract) is caught as a divergence. The keepers are live, so a `LandSinkService`
    ///     stays in each.
    ///   - script: The inputs, in order; `.ticks(n)` steps every run `n` ticks.
    ///   - ticks: The sum of the script's `.ticks` steps, stated again so a script edit that
    ///     drops a `.ticks` step fails (`scriptTickMismatch`) instead of checking less. A join
    ///     takes its own tick (a tick land's join commits at a tick, #954), which the check
    ///     steps and compares but doesn't count here.
    ///   - sessions: How many times A, B and C run; at least 1.
    ///   - trace: A file of the per-tick hashes. Missing or written for another script, it fails
    ///     unless `SST_DETERMINISM_TRACE_UPDATE` is truthy, which writes it instead of comparing.
    /// - Throws: `DeterminismFailure`, or Foundation's error when the trace can't be written.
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
        // The keeper's own rule (`KeeperModel.isTickless`): a `Tick(every:)` without a body
        // runs the land tickless.
        guard definition.lifetimeHandlers.tickHandler != nil else {
            throw DeterminismFailure.ticklessLand
        }
        let scripted = script.reduce(0) { total, step in
            if case let .ticks(n) = step.kind { return total + n }
            return total
        }
        guard scripted == ticks else {
            throw DeterminismFailure.scriptTickMismatch(declared: ticks, scripted: scripted)
        }
        guard sessions >= 1 else { throw DeterminismFailure.invalidSessions(sessions) }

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
        var outcomes: [(tick: Int64, inputs: [String], outcome: Outcome)] = []
        /// The state after each tick.
        var snapshots: [Observed] = []
        /// The inputs applied before each tick.
        var tickInputs: [[String]] = []
    }

    /// An input's outcome at intake. Runs in one process compare `detail`, the full text (a
    /// server input's sequence, the error's message). The trace compares `kind`: accepted,
    /// resolving, sent, joined, left, a server input's refusal case, or the error's type and
    /// case. The full text would make a committed trace fail when the framework renumbers or
    /// rewords.
    struct Outcome {
        let kind: String
        let detail: String
    }

    /// A state snapshot and its canonical encoding, which the runs compare.
    struct Observed {
        let snapshot: StateSnapshot
        let encoded: Data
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
        let replies = keepers.map { keeper in
            let replies = DeterminismJoinReplies()
            keeper.testPort.attach(KeeperHarnessSeams(joinReplied: { replies.mark($0) }))
            return replies
        }
        for (index, keeper) in keepers.enumerated() {
            do {
                try await keeper.initialize()
            } catch {
                throw DeterminismFailure.landFailed(run: labels[index], reason: "its initialization failed: \(error)")
            }
        }

        var tick: Int64 = 0
        var inputs: [String] = []
        var outcomeIndex = 0
        // One tick on every keeper, compared and recorded like every tick of the script.
        func stepTick() async throws {
            var snapshots: [Observed] = []
            for (index, keeper) in keepers.enumerated() {
                await keeper.stepTickOnce()
                snapshots.append(try await observe(keeper, run: labels[index]))
            }
            let reference = expected.map { $0.snapshots[Int(tick)] } ?? snapshots[0]
            for other in (expected == nil ? snapshots.dropFirst() : snapshots[...])
            where other.encoded != reference.encoded {
                throw DeterminismFailure.diverged(
                    tick: tick, between: between, inputs: inputs,
                    fields: differingFields(reference.snapshot, other.snapshot), outcome: nil,
                    hashes: (hash(reference), hash(other))
                )
            }
            record.snapshots.append(snapshots[0])
            record.tickInputs.append(inputs)
            inputs = []
            tick += 1
        }
        for step in script {
            if case let .ticks(n) = step.kind {
                for _ in 0..<n { try await stepTick() }
                continue
            }

            var outcomes: [Outcome] = []
            var outcomeTick = tick
            var outcomeInputs: [String] = []
            if case .join = step.kind, keepers[0].testPort.isTickLand {
                // On the join flow (#954 5c) a tick land's join commits at the land's next tick:
                // the join takes its own tick, stepped here on every keeper and recorded like any
                // other. The script's `ticks:` counts only its `.ticks` steps.
                inputs.append("\(step.description) (its tick)")
                var joins: [Task<Outcome, Never>] = []
                var repliedBefore: [Int] = []
                var waiting = false
                guard case let .join(player) = step.kind else { preconditionFailure("a join step") }
                let session = ids(player).session
                func answered(_ index: Int) -> Bool { replies[index].count(session) > repliedBefore[index] }
                for (index, keeper) in keepers.enumerated() {
                    repliedBefore.append(replies[index].count(session))
                    let join = Task { await apply(step, to: keeper) }
                    joins.append(join)
                    // The join waits for the tick once its resolved input turn is pending; one
                    // refused at intake ends without one, and takes no tick.
                    switch await joinWaitsForItsTick(keeper, join) {
                    case true?: waiting = true
                    case false?: break
                    case nil:
                        // Cancelled, not awaited, as for an unanswered join below.
                        for join in joins { join.cancel() }
                        throw DeterminismFailure.landFailed(run: labels[index], reason: "the join of \(step.description) neither ended nor waited for its tick")
                    }
                }
                outcomeTick = tick
                outcomeInputs = inputs
                // A join parked on its player's leave waits for a tick too: the leave's, which
                // steps it on to its own (#954 F2). So step until the joins are answered, the
                // same ticks on every keeper, at most `joinTicksBound`.
                var stepped = 0
                while waiting, stepped < joinTicksBound {
                    try await stepTick()
                    stepped += 1
                    waiting = false
                    for (index, keeper) in keepers.enumerated() {
                        let settled = await keeper.testPort.settle(within: joinArrivalBound)
                        if settled == .settled, !answered(index),
                           await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: .seconds(5)) {
                            waiting = true
                        }
                    }
                }
                // The answer can come in a step after the tick's (the admission's drain): the
                // keeper settles, then the join's own mark says whether the ticks answered it.
                for (index, keeper) in keepers.enumerated() {
                    let settled = await keeper.testPort.settle(within: joinArrivalBound)
                    guard settled == .settled || settled == .ended, answered(index) else {
                        // Cancelled, not awaited: a cancelled join ends at its input turn, which
                        // on a tick land waits for a tick nobody steps now, so an await would turn
                        // this failure into a hang. The tasks end with their keepers.
                        for join in joins { join.cancel() }
                        throw DeterminismFailure.joinUnanswered(run: labels[index], step: step.description)
                    }
                }
                for join in joins { outcomes.append(await join.value) }
            } else {
                inputs.append(step.description)
                for keeper in keepers {
                    outcomes.append(await apply(step, to: keeper))
                }
                outcomeTick = tick
                outcomeInputs = inputs
            }
            if case .action = step.kind {
                // An action with resolvers is a job that delivers its action when its resolvers
                // end; a tick land applies it at the next tick after that. Every keeper takes
                // the next step only once its jobs have delivered, so one keeper's slower
                // resolver can't move its action a tick later, and every intake sees the same
                // job table (a player's job cap counts the jobs not yet delivered).
                for keeper in keepers { await keeper.waitForActionJobs() }
            }
            // Runs in one process compare the full text: the same framework numbers and words
            // it alike, so any difference is the land's.
            let reference = expected.map { $0.outcomes[outcomeIndex].outcome } ?? outcomes[0]
            for other in (expected == nil ? outcomes.dropFirst() : outcomes[...]) where other.detail != reference.detail {
                throw DeterminismFailure.diverged(
                    tick: outcomeTick, between: between, inputs: outcomeInputs, fields: [],
                    outcome: "\(reference.detail) vs \(other.detail)",
                    hashes: (hashString(reference.detail), hashString(other.detail))
                )
            }
            record.outcomes.append((tick: outcomeTick, inputs: outcomeInputs, outcome: outcomes[0]))
            outcomeIndex += 1
        }
    }

    /// Whether `join` waits for the keeper's next tick (true), ended without one (false), or did
    /// neither within `joinArrivalBound` (nil).
    private static func joinWaitsForItsTick<State: StateNodeProtocol>(_ keeper: LandKeeper<State>, _ join: Task<Outcome, Never>) async -> Bool? {
        let (events, continuation) = AsyncStream<Bool?>.makeStream()
        let awaiting = Task {
            continuation.yield(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: joinArrivalBound) ? true : nil)
        }
        let ended = Task { _ = await join.value; continuation.yield(false) }
        defer { awaiting.cancel(); ended.cancel() }
        for await event in events { return event }
        return nil
    }

    /// A hang guard for a join reaching a keeper; the join's answer has no time limit: it comes
    /// at the join's tick or the check fails (`joinUnanswered`).
    private static let joinArrivalBound: Duration = .seconds(60)
    /// The most ticks a join takes: its player's leave's, then its own.
    private static let joinTicksBound = 2

    /// Applies one input and describes its outcome at intake: accepted, an action job started,
    /// a server input's outcome, or the error any input threw. A tick land acknowledges an
    /// action at intake and runs its handler in the tick, so the handler's response isn't seen
    /// here (`LandKeeper.submit`'s tick-land branch).
    private static func apply<State: StateNodeProtocol>(
        _ step: DeterminismStep, to keeper: LandKeeper<State>
    ) async -> Outcome {
        do {
            switch step.kind {
            case let .join(player):
                let ids = ids(player)
                try await keeper.join(playerID: ids.player, clientID: ids.client, sessionID: ids.session)
                return Outcome(kind: "joined", detail: "joined")
            case let .leave(player):
                let ids = ids(player)
                try await keeper.leave(playerID: ids.player, clientID: ids.client, sessionID: ids.session)
                return Outcome(kind: "left", detail: "left")
            case let .action(player, typeIdentifier, payload):
                let ids = ids(player)
                // Not awaited: a job's result comes after a tick, which the driver steps only
                // after this returns. `waitForActionJobs` after the action lets the job deliver.
                switch try await keeper.submitAction(
                    ActionEnvelope(typeIdentifier: typeIdentifier, payload: payload),
                    playerID: ids.player, clientID: ids.client, sessionID: ids.session
                ) {
                case .completed: return Outcome(kind: "accepted", detail: "accepted")
                case .pending: return Outcome(kind: "resolving", detail: "accepted, resolving")
                }
            case let .event(player, event):
                let ids = ids(player)
                try await keeper.handleClientEvent(
                    event, playerID: ids.player, clientID: ids.client, sessionID: ids.session
                )
                return Outcome(kind: "sent", detail: "sent")
            case let .serverInput(input):
                switch await submit(input, to: keeper) {
                case let .accepted(sequence):
                    return Outcome(kind: "accepted", detail: "accepted (sequence \(sequence))")
                case let .refused(refusal):
                    return Outcome(kind: "refused(\(caseName(refusal)))", detail: "refused(\(refusal))")
                }
            case .ticks:
                preconditionFailure("DeterminismCheck: .ticks is stepped, not applied")
            }
        } catch {
            // `String(describing:)` of the type: `String(reflecting:)` prints a private or local
            // type with an address that changes per launch.
            let type = String(describing: Swift.type(of: error))
            let kind = Mirror(reflecting: error).displayStyle == .enum ? "\(type).\(caseName(error))" : type
            return Outcome(kind: "error \(kind)", detail: "error \(String(reflecting: error))")
        }
    }

    /// An enum value's case name, without its associated values.
    private static func caseName(_ value: Any) -> String {
        Mirror(reflecting: value).children.first?.label ?? String(describing: value)
    }

    private static func submit<State: StateNodeProtocol, I: ServerInputPayload>(
        _ input: I, to keeper: LandKeeper<State>
    ) async -> ServerInputOutcome {
        await keeper.submitServerInput(input)
    }

    private static func ids(_ player: String) -> (player: PlayerID, client: ClientID, session: SessionID) {
        (PlayerID(player), ClientID("determinism-client-\(player)"), SessionID("determinism-session-\(player)"))
    }

    /// The keeper's state after a tick. A failed or destroyed land has no state to compare: a
    /// destroyed one stops stepping, so every run would compare the same last state.
    private static func observe<State: StateNodeProtocol>(
        _ keeper: LandKeeper<State>, run: String
    ) async throws -> Observed {
        if let failure = keeper.failure {
            throw DeterminismFailure.landFailed(run: run, reason: failure.description)
        }
        if let cause = keeper.destructionCause {
            throw DeterminismFailure.landFailed(run: run, reason: "the land was destroyed (\(cause))")
        }
        let state = await keeper.currentState()
        let snapshot: StateSnapshot
        do {
            snapshot = try state.fullStateSnapshot()
        } catch {
            throw DeterminismFailure.landFailed(run: run, reason: "its state didn't convert: \(error)")
        }
        do {
            return Observed(snapshot: snapshot, encoded: try canonicalEncoder().encode(snapshot))
        } catch {
            throw DeterminismFailure.landFailed(run: run, reason: "its state didn't encode: \(error)")
        }
    }

    // MARK: - Hashes

    /// Sorted keys; NaN and the infinities as strings, so a state holding one encodes, and NaN
    /// compares equal to NaN, as a synced leaf does (`SyncLeafWritable`'s `syncLeafSame`).
    static func canonicalEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan"
        )
        return encoder
    }

    /// The state's hash: FNV-1a 64 over its canonical encoding.
    static func hash(_ observed: Observed) -> String {
        DeterministicHash.toHex64(DeterministicHash.fnv1a64(observed.encoded))
    }

    static func hashString(_ text: String) -> String {
        DeterministicHash.toHex64(DeterministicHash.fnv1a64(Data(text.utf8)))
    }

    /// The top-level fields whose values differ, sorted, compared as the runs are: by their
    /// canonical encoding.
    private static func differingFields(_ lhs: StateSnapshot, _ rhs: StateSnapshot) -> [String] {
        let encoder = canonicalEncoder()
        return Set(lhs.values.keys).union(rhs.values.keys)
            .filter { (try? encoder.encode(lhs.values[$0])) != (try? encoder.encode(rhs.values[$0])) }
            .sorted()
    }

    // MARK: - Trace

    /// The trace file's contents.
    struct Trace: Codable, Equatable {
        /// 2: outcomes hash their kind only, states their canonical encoding. 3: on a tick land
        /// each join takes its own tick (#954 5c), so a trace's ticks include the joins' ticks.
        var format: Int = 3
        /// The script's and the land schema's hash: a trace is valid only for both.
        var fingerprint: String
        /// The state hash after each tick.
        var ticks: [String]
        /// Each input's outcome hash, in script order.
        var outcomes: [String]
    }

    /// The hash of the script, the tick count and the land's schema. A step counts by its
    /// canonical form (kind, player, type and sorted-key JSON payload), not its description,
    /// which can print a dictionary in hash order. The schema counts by the replay's schema
    /// fingerprint, which leaves out defaults computed when the process runs.
    static func fingerprint<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>, script: [DeterminismStep], ticks: Int
    ) -> String {
        var text = "ticks \(ticks)\n" + script.map(\.canonical).joined(separator: "\n")
        let schema = try? ReevaluationSchemaFingerprint.compute(for: definition)
        text += "\nschema " + (schema ?? "state \(String(describing: State.self))")
        return hashString(text)
    }

    static func compareTrace(at url: URL, record: RunRecord, fingerprint: String, update: Bool) throws {
        let current = Trace(
            fingerprint: fingerprint,
            ticks: record.snapshots.map(hash),
            outcomes: record.outcomes.map { hashString($0.outcome.kind) }
        )
        if update {
            let encoder = canonicalEncoder()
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
        guard stored.format == current.format else {
            throw DeterminismFailure.traceStale(url, expected: fingerprint, found: "format \(stored.format)")
        }
        guard stored.fingerprint == fingerprint,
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
                        fields: [], outcome: "outcome of \(entry.inputs.last ?? "an input") differs: \(entry.outcome.detail)",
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
                fields: [], outcome: "outcome of \(entry.inputs.last ?? "an input") differs: \(entry.outcome.detail)",
                hashes: (stored.outcomes[index], current.outcomes[index])
            )
        }
    }
}
