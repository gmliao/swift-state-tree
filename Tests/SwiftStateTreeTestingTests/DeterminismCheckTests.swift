// Tests/SwiftStateTreeTestingTests/DeterminismCheckTests.swift
//
// The determinism check's in-process tests (#854).

import Foundation
import Testing
import SwiftStateTree
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct DetState: StateNodeProtocol {
    @Sync(.broadcast) var counter: Int = 0
    @Sync(.broadcast) var log: [String] = []
    @Sync(.broadcast) var stamp: Double = 0
    @Sync(.broadcast) var scores: [String: Int] = [:]
}

@Payload
struct DetBump: ActionPayload {
    typealias Response = DetAck
    let tag: String
}

@Payload
struct DetAck: ResponsePayload {
    let count: Int
    let at: Double
}

@Payload
struct DetTagged: ActionPayload {
    typealias Response = DetAck
    let tags: [String: Int]
}

/// A state whose default differs on every construction, as a `UUID()` default does.
@StateNodeBuilder
struct DetStampedState: StateNodeProtocol {
    @Sync(.broadcast) var token: String = UUID().uuidString
}

/// A private payload: `String(reflecting:)` prints its type with a per-launch address.
@Payload
private struct DetPrivateBump: ActionPayload {
    typealias Response = DetAck
    let tag: String
}

@Payload
struct DetPing: ClientEventPayload {
    let note: String
}

@Payload
struct DetGrant: ServerInputPayload {
    let amount: Int
}

/// A service with state: each call returns the next number. One instance is shared by every
/// keeper the check makes, so A and B read different numbers. Marked pure so a handler can fetch
/// it, it breaks that contract: the flaw the check must catch.
final class DetCounter: PureLandService, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// A per-call nonce, as a clock read gives: every call returns a new number, so two runs never
/// read the same one.
enum DetNonce {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var n = 0
    static func next() -> Int { lock.withLock { n += 1; return n } }
}

/// Answers its first two calls alike and its third differently: A's and B's reads match, C's
/// doesn't. Marked pure, it breaks that contract, as `DetCounter` does.
final class DetThirdCallDiffers: PureLandService, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func value() -> Int { lock.withLock { calls += 1; return calls < 3 ? 0 : 1 } }
}

/// Counts OnInitialize calls: one per keeper. A sink: the check's keepers are live, so it stays.
final class DetInitCounter: LandSinkService, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func note() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

enum DetFlaw: String, Sendable {
    /// Deterministic.
    case none
    /// The action writes a per-call nonce into `stamp`, as a clock read would.
    case nonce
    /// The action writes a shared counter service's next number into `counter`.
    case service
    /// The tick appends the state dictionary's whole iteration order (across processes only).
    case stateDictWalk
    /// The tick appends a handler-local dictionary's whole iteration order (across processes only).
    case localDictWalk
    /// The tick adds `DetThirdCallDiffers`'s answer to `counter`.
    case thirdCall
    /// The tick writes NaN into `stamp`.
    case nan
}

func detLand(_ flaw: DetFlaw, id: String = "determinism-test") -> LandDefinition<DetState> {
    Land(id, using: DetState.self) {
        ClientEvents { Register(DetPing.self) }
        Rules {
            HandleAction(DetBump.self) { state, action, ctx in
                state.counter += 1
                state.log.append(action.tag)
                switch flaw {
                case .nonce: state.stamp = Double(DetNonce.next())
                case .service: state.counter = ctx.services.get(DetCounter.self)!.next()
                default: break
                }
                return DetAck(count: state.counter, at: 0)
            }
            HandleEvent(DetPing.self) { state, event, _ in
                state.log.append("ping:\(event.note)")
            }
            HandleServerInput(DetGrant.self) { state, input, _ in
                state.counter += input.amount
            }
        }
        Lifetime {
            OnInitialize { state, ctx in
                ctx.services.get(DetInitCounter.self)?.note()
                for i in 0..<16 { state.scores["k\(i)"] = i }
            }
            // Hourly and stepped by hand: no real tick runs during a test.
            Tick(every: .seconds(3600)) { state, ctx in
                state.counter += ctx.random.nextInt(in: 0..<3)
                switch flaw {
                case .stateDictWalk:
                    state.log.append(state.scores.keys.joined(separator: ","))
                case .localDictWalk:
                    var local: [String: Int] = [:]
                    for i in 0..<16 { local["t\(i)"] = i }
                    state.log.append(local.keys.joined(separator: ","))
                case .thirdCall:
                    state.counter += ctx.services.get(DetThirdCallDiffers.self)?.value() ?? 0
                case .nan:
                    state.stamp = .nan
                default:
                    break
                }
            }
        }
    }
}

/// A land whose CanJoin refuses a join when `refuse` says so.
func detJoinGateLand(refuse: @escaping @Sendable () -> Bool) -> LandDefinition<DetState> {
    Land("determinism-join-gate", using: DetState.self) {
        Rules {
            CanJoin { _, session, _ in
                if refuse() { throw JoinError.custom("refused") }
                return .allow
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
        }
    }
}

/// The leaving player's save, a resolver with no service: its output is the player's ID.
struct DetSaveResolver: ContextResolver {
    typealias Output = DetSaved

    static func resolve(ctx: ResolverContext) async throws -> DetSaved {
        DetSaved(player: ctx.playerID.rawValue)
    }
}

@PlainData
struct DetSaved: ResolverOutput {
    let player: String
}

/// A tick land whose OnLeave has a resolver: a leave stays in flight until its input applies.
func detLeaveResolverLand() -> LandDefinition<DetState> {
    Land("determinism-leave-resolver", using: DetState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
            OnLeave(resolvers: DetSaveResolver.self) { state, saved, _ in state.log.append("left:\(saved?.player ?? "-")") }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
        }
    }
}

/// The leaving player's save refused (#1326). `nonce` puts a per-call value in its description.
struct DetSaveRefused: Error, CustomStringConvertible {
    let player: String
    let nonce: Bool
    var description: String { "save refused for \(player)" + (nonce ? " #\(UUID().uuidString)" : "") }
}

/// A leave resolver that always throws `DetSaveRefused`.
struct DetFailingSaveResolver: ContextResolver {
    typealias Output = DetSaved
    static func resolve(ctx: ResolverContext) async throws -> DetSaved {
        throw DetSaveRefused(player: ctx.playerID.rawValue, nonce: false)
    }
}

/// As `DetFailingSaveResolver`, with a per-call value in the failure's description.
struct DetNonceFailingSaveResolver: ContextResolver {
    typealias Output = DetSaved
    static func resolve(ctx: ResolverContext) async throws -> DetSaved {
        throw DetSaveRefused(player: ctx.playerID.rawValue, nonce: true)
    }
}

/// A tick land whose OnLeave resolver fails and whose `OnLeaveFailed` writes the failure (#1326).
func detFailedLeaveLand<Save: ContextResolver>(_ save: Save.Type) -> LandDefinition<DetState> where Save.Output == DetSaved {
    Land("determinism-failed-leave", using: DetState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
            OnLeave(resolvers: save) { state, _, _ in state.log.append("left") }
            OnLeaveFailed { state, failure, ctx in
                state.log.append("failed:\(ctx.playerID.rawValue):\(failure.code):\(failure.description)")
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
        }
    }
}

/// A land with `Tick(every:)` and no body: the keeper runs it tickless.
func detBodylessTickLand() -> LandDefinition<DetState> {
    Land("determinism-bodyless-tick", using: DetState.self) {
        Lifetime {
            Tick(every: .seconds(3600))
        }
    }
}

func detTicklessLand() -> LandDefinition<DetState> {
    Land("determinism-tickless", using: DetState.self) {
        Rules {
            HandleAction(DetBump.self) { state, _, _ in
                state.counter += 1
                return DetAck(count: state.counter, at: 0)
            }
        }
    }
}

/// Every input kind, then ticks; an action before ticks 0 and 2.
/// A tick land's join takes its own tick (#954 5c): the ticks the joins before an input took,
/// which move the input's tick.
let detJoinTicks: Int64 = 1

/// The failure text's name for a join's input on a tick land: the join's own tick.
func detJoinInput(_ player: String) -> String {
    #".join(""# + player + #"") (its tick)"#
}

let detScript: [DeterminismStep] = [
    .join("p1"),
    .join("p2"),
    .action("p1", DetBump(tag: "a")),
    .ticks(2),
    .event("p2", DetPing(note: "hi")),
    .serverInput(DetGrant(amount: 5)),
    .action("p2", DetBump(tag: "b")),
    .ticks(1),
    .leave("p2"),
    .ticks(2),
]

let emptyEnvironment: [String: String] = [:]

@Suite("DeterminismCheck")
struct DeterminismCheckTests {
    @Test("A deterministic land passes 600 ticks of every input kind")
    func deterministicLandPasses() async throws {
        var script = detScript
        script.append(.ticks(595))
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), script: script, ticks: 600,
            environment: emptyEnvironment
        )
    }

    /// A tick land's rejoin behind its own leave: the join parks on the leave, whose tick steps
    /// it on, and commits at the tick after (#954 F2: the parked join counts as waiting for a
    /// tick). The check steps until the join is answered, the same ticks on every keeper.
    @Test("A rejoin behind the player's own leave on a tick land takes the leave's tick and its own")
    func rejoinBehindItsLeavePasses() async throws {
        try await DeterminismCheck.run(
            detLeaveResolverLand(), initialState: DetState(),
            script: [.join("p1"), .leave("p1"), .join("p1"), .ticks(1)], ticks: 1,
            environment: emptyEnvironment
        )
    }

    @Test("A leave whose OnLeave resolver throws runs OnLeaveFailed with the same failure on every keeper (#1326)")
    func failedLeavePasses() async throws {
        try await DeterminismCheck.run(
            detFailedLeaveLand(DetFailingSaveResolver.self), initialState: DetState(),
            script: [.join("p1"), .leave("p1"), .ticks(1)], ticks: 1,
            environment: emptyEnvironment
        )
    }

    @Test("A failure description with a per-call value diverges, naming log: the check compares what OnLeaveFailed wrote (#1326)")
    func failedLeaveWithANonceFails() async throws {
        do {
            try await DeterminismCheck.run(
                detFailedLeaveLand(DetNonceFailingSaveResolver.self), initialState: DetState(),
                script: [.join("p1"), .leave("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
            Issue.record("the check passed a description that differs per call")
        } catch let failure as DeterminismFailure {
            guard case let .diverged(_, between, _, fields, _, _) = failure else {
                Issue.record("expected diverged, got \(failure)"); return
            }
            #expect(between == "A and B, session 1")
            #expect(fields == ["log"])
        }
    }

    @Test("A per-call nonce (a clock read) in an action fails between A and B at that action's tick, naming the field")
    func nonceFails() async throws {
        let failure = await failure(of: detLand(.nonce))
        guard case let .diverged(tick, between, inputs, fields, outcome, _) = failure else {
            Issue.record("expected diverged, got \(String(describing: failure))")
            return
        }
        // Two joins before the action: on the join flow each took its own tick.
        #expect(tick == 2 * detJoinTicks)
        #expect(between == "A and B, session 1")
        #expect(fields == ["stamp"])
        #expect(outcome == nil)
        let joins = detJoinTicks == 0 ? [#".join("p1")"#, #".join("p2")"#] : []
        #expect(inputs == joins + [#".action("p1", DetBump(tag: "a"))"#])
    }

    @Test("A shared counter service fails at the first action, naming counter")
    func sharedServiceFails() async throws {
        var services = LandServices()
        services.register(DetCounter(), as: DetCounter.self)
        let failure = await failure(of: detLand(.service), services: services)
        guard case let .diverged(tick, between, _, fields, _, _) = failure else {
            Issue.record("expected diverged, got \(String(describing: failure))")
            return
        }
        #expect(tick == 2 * detJoinTicks)
        #expect(between == "A and B, session 1")
        #expect(fields == ["counter"])
    }

    @Test("C is compared: a service whose third answer differs fails between A and C")
    func thirdKeeperIsCompared() async throws {
        var services = LandServices()
        services.register(DetThirdCallDiffers(), as: DetThirdCallDiffers.self)
        do {
            try await DeterminismCheck.run(
                detLand(.thirdCall), initialState: DetState(), services: services,
                script: [.join("p1"), .ticks(1)], ticks: 1, environment: emptyEnvironment
            )
            Issue.record("expected diverged")
        } catch let DeterminismFailure.diverged(tick, between, _, fields, _, _) {
            #expect(tick == 0)
            #expect(between == "A and C, session 1")
            #expect(fields == ["counter"])
        }
    }

    @Test("An input whose outcome at intake differs fails before its tick, with both outcomes")
    func intakeOutcomeDiverges() async throws {
        let calls = DetCounter()
        do {
            try await DeterminismCheck.run(
                detJoinGateLand { calls.next() > 1 }, initialState: DetState(),
                script: [.join("p1"), .ticks(1)], ticks: 1, environment: emptyEnvironment
            )
            Issue.record("expected diverged")
        } catch let DeterminismFailure.diverged(tick, between, inputs, fields, outcome, _) {
            #expect(tick == 0)
            #expect(between == "A and B, session 1")
            #expect(inputs == [detJoinInput("p1")])
            #expect(fields.isEmpty)
            let text = try #require(outcome)
            #expect(text.hasPrefix("joined vs error"))
        }
    }

    @Test("Two refusals of one error type but different cases diverge at intake")
    func sameErrorTypeOtherCaseDiverges() async throws {
        let calls = DetCounter()
        let definition = Land("determinism-join-cases", using: DetState.self) {
            Rules {
                CanJoin { _, _, _ in
                    throw calls.next() == 1 ? JoinError.custom("first") : JoinError.roomIsFull
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
            }
        }
        do {
            try await DeterminismCheck.run(
                definition, initialState: DetState(), script: [.join("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
            Issue.record("expected diverged")
        } catch let DeterminismFailure.diverged(tick, between, _, fields, outcome, _) {
            #expect(tick == 0)
            #expect(between == "A and B, session 1")
            #expect(fields.isEmpty)
            #expect(outcome != nil)
        }
    }

    @Test("Two refusals of one error case with different associated values diverge at intake")
    func sameErrorCaseOtherValueDiverges() async throws {
        // The kind ("error JoinError.custom") is the same in both runs; only the detail differs.
        let calls = DetCounter()
        let definition = Land("determinism-join-values", using: DetState.self) {
            Rules {
                CanJoin { _, _, _ in
                    throw JoinError.custom(calls.next() == 1 ? "first" : "second")
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
            }
        }
        do {
            try await DeterminismCheck.run(
                definition, initialState: DetState(), script: [.join("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
            Issue.record("expected diverged")
        } catch let DeterminismFailure.diverged(tick, between, _, fields, outcome, _) {
            #expect(tick == 0)
            #expect(between == "A and B, session 1")
            #expect(fields.isEmpty)
            #expect(outcome != nil)
        }
    }

    @Test("A private payload type's name in the fingerprint is the same in every process")
    func privateTypeNameIsStable() {
        let step = DeterminismStep.action("p1", DetPrivateBump(tag: "a"))
        #expect(!step.canonical.contains("unknown context"))
        #expect(step.canonical.contains("DetPrivateBump"))
    }

    @Test("NaN in a synced field compares equal to NaN, in the runs and in the trace")
    func nanComparesEqual() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("determinism-\(UUID().uuidString)").appendingPathComponent("trace.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for environment in [[DeterminismEnvKeys.traceUpdate: "1"], emptyEnvironment] {
            try await DeterminismCheck.run(
                detLand(.nan), initialState: DetState(), script: detScript, ticks: 5, trace: url,
                environment: environment
            )
        }
    }

    @Test("A failing OnInitialize fails the check instead of comparing initial states")
    func initializationFailureFails() async throws {
        let definition = Land("determinism-init-fails", using: DetState.self) {
            Lifetime {
                OnInitialize().prepare { _, _ in DetFailingFetch() } apply: { state, fetched, _ in
                    state.counter = fetched?.value ?? -1
                }
                Tick(every: .seconds(3600)) { state, _ in state.counter += 1 }
            }
        }
        do {
            try await DeterminismCheck.run(
                definition, initialState: DetState(), script: [.ticks(2)], ticks: 2,
                environment: emptyEnvironment
            )
            Issue.record("expected landFailed")
        } catch let DeterminismFailure.landFailed(run, reason) {
            #expect(run == "A")
            #expect(reason.hasPrefix("its initialization failed"))
        }
    }

    @Test("Three keepers per session: OnInitialize runs three times a session")
    func everyKeeperRuns() async throws {
        let counter = DetInitCounter()
        var services = LandServices()
        services.register(counter, as: DetInitCounter.self)
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), services: services, script: detScript, ticks: 5,
            sessions: 3, environment: emptyEnvironment
        )
        #expect(counter.count == 9)
    }

    @Test("inProcess: false runs one keeper, so only the trace compares")
    func traceOnlyRunsOneKeeper() async throws {
        let counter = DetInitCounter()
        var services = LandServices()
        services.register(counter, as: DetInitCounter.self)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("determinism-\(UUID().uuidString)").appendingPathComponent("trace.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await DeterminismCheck.run(
            detLand(.none), initialState: DetState(), services: services, script: detScript, ticks: 5,
            sessions: 3, trace: url, environment: [DeterminismEnvKeys.traceUpdate: "1"], inProcess: false
        )
        #expect(counter.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("SWIFT_DETERMINISTIC_HASHING set, to any value, is refused")
    func deterministicHashingRefused() async throws {
        for value in ["1", "0", "yes"] {
            let error = await #expect(throws: DeterminismFailure.self) {
                try await DeterminismCheck.run(
                    detLand(.none), initialState: DetState(), script: detScript, ticks: 5,
                    environment: ["SWIFT_DETERMINISTIC_HASHING": value]
                )
            }
            guard case .deterministicHashingSet = error else {
                Issue.record("\(value): expected deterministicHashingSet, got \(String(describing: error))")
                continue
            }
        }
    }

    @Test("A land with Tick(every:) and no body runs tickless, and is refused")
    func bodylessTickRefused() async throws {
        let error = await #expect(throws: DeterminismFailure.self) {
            try await DeterminismCheck.run(
                detBodylessTickLand(), initialState: DetState(), script: [.join("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
        }
        guard case .ticklessLand = error else {
            Issue.record("expected ticklessLand, got \(String(describing: error))")
            return
        }
    }

    @Test("sessions: below 1 is refused with a thrown error")
    func zeroSessionsRefused() async throws {
        do {
            try await DeterminismCheck.run(
                detLand(.none), initialState: DetState(), script: detScript, ticks: 5, sessions: 0,
                environment: emptyEnvironment
            )
            Issue.record("expected invalidSessions")
        } catch let DeterminismFailure.invalidSessions(sessions) {
            #expect(sessions == 0)
        }
    }

    @Test("A tickless land is refused")
    func ticklessRefused() async throws {
        let error = await #expect(throws: DeterminismFailure.self) {
            try await DeterminismCheck.run(
                detTicklessLand(), initialState: DetState(), script: [.join("p1"), .ticks(1)], ticks: 1,
                environment: emptyEnvironment
            )
        }
        guard case .ticklessLand = error else {
            Issue.record("expected ticklessLand, got \(String(describing: error))")
            return
        }
    }

    @Test("ticks: that isn't the script's sum is refused")
    func tickMismatchRefused() async throws {
        do {
            try await DeterminismCheck.run(
                detLand(.none), initialState: DetState(), script: detScript, ticks: 600,
                environment: emptyEnvironment
            )
            Issue.record("expected scriptTickMismatch")
        } catch let DeterminismFailure.scriptTickMismatch(declared, scripted) {
            #expect(declared == 600)
            #expect(scripted == 5)
        }
    }

    @Test("A step prints as written")
    func stepDescription() {
        #expect(DeterminismStep.action("p1", DetBump(tag: "a")).description == #".action("p1", DetBump(tag: "a"))"#)
        #expect(DeterminismStep.ticks(3).description == ".ticks(3)")
        #expect(DeterminismStep.serverInput(DetGrant(amount: 5)).description == ".serverInput(DetGrant(amount: 5))")
    }

    @Test("A dictionary payload fingerprints by its sorted-key JSON, whatever order it prints in")
    func dictionaryPayloadFingerprintIsCanonical() {
        var forward: [String: Int] = [:]
        for i in 0..<32 { forward["k\(i)"] = i }
        var backward: [String: Int] = [:]
        backward.reserveCapacity(256)
        for i in (0..<32).reversed() { backward["k\(i)"] = i }
        let a = DeterminismStep.action("p1", DetTagged(tags: forward))
        let b = DeterminismStep.action("p1", DetTagged(tags: backward))
        #expect(a.canonical == b.canonical)
        #expect(a.canonical.contains(#""k0":0,"k1":1,"k10":10"#))
    }

    @Test("A state default computed per run doesn't change the fingerprint")
    func perRunDefaultKeepsTheFingerprint() {
        let definition = Land("determinism-per-run-default", using: DetStampedState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let first = DeterminismCheck.fingerprint(definition, script: [.ticks(1)], ticks: 1)
        let second = DeterminismCheck.fingerprint(definition, script: [.ticks(1)], ticks: 1)
        #expect(first == second)
    }

    @Test("The public run reads the process environment")
    func defaultEnvironmentIsTheProcesss() {
        #expect(DeterminismCheck.defaultEnvironment == ProcessInfo.processInfo.environment)
    }

    private func failure(
        of definition: LandDefinition<DetState>, services: LandServices = LandServices()
    ) async -> DeterminismFailure? {
        do {
            try await DeterminismCheck.run(
                definition, initialState: DetState(), services: services, script: detScript, ticks: 5,
                environment: emptyEnvironment
            )
            return nil
        } catch let failure as DeterminismFailure {
            return failure
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }
}
