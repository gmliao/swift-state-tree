// Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift
//
// The keeper's flows on a test `TurnCore` running `KeeperModel`, each case asserting the core's
// own replies, model and side. Until #700 K2-3 each case also drove the actor keeper on the same
// inputs and compared the two (K2-1 plan §6). The actor is gone, and so is the comparison
// (decision B, #135): it stays reproducible at the `actor-reference-final` tag
// (`git checkout actor-reference-final && swift test --filter KeeperCoreDifferentialTests`).
// A case kept here is the core half that asserted something itself.

import Foundation
import Testing
import SwiftStateTurns
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

// MARK: - The land

@StateNodeBuilder
struct CoreDiffState: StateNodeProtocol {
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

/// An error with an identity: the cases compare the value each path's caller gets.
struct CoreDiffError: Error, Equatable {
    let token: Int
}

@Payload
struct CoreDiffAck: ResponsePayload {
    let n: Int
}

/// No resolvers: answers `n`, or `validate` throws `CoreDiffError(token: n)` when `fails`.
@Payload
struct CoreDiffAction: ActionPayload {
    typealias Response = CoreDiffAck
    let n: Int
    let fails: Bool
}

/// Logs `n`, or `validate` throws `CoreDiffError(token: n)` when `fails`. Its `encode(to:)` fires
/// the callback a case registered for its `n` (`CoreDiffEncodeCallback`), as a payload's own
/// encoder could (Review r2 on #997, MF1).
@Payload
struct CoreDiffEvent: ClientEventPayload {
    let n: Int
    let fails: Bool

    func encode(to encoder: Encoder) throws {
        CoreDiffEncodeCallback.fire(n)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(n, forKey: .n)
        try container.encode(fails, forKey: .fails)
    }
}

/// A payload encoder's callback, by the payload's `n` (one-shot; parallel cases use their own `n`).
enum CoreDiffEncodeCallback {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hooks: [Int: @Sendable () -> Void] = [:]
    static func register(_ n: Int, _ hook: @escaping @Sendable () -> Void) { lock.withLock { hooks[n] = hook } }
    static func clear(_ n: Int) { _ = lock.withLock { hooks.removeValue(forKey: n) } }
    static func fire(_ n: Int) {
        let hook = lock.withLock { hooks.removeValue(forKey: n) }
        hook?()
    }
}

@Payload
struct CoreDiffServerEvent: ServerEventPayload {
    let n: Int
}

@Payload
struct CoreDiffServerInput: ServerInputPayload {
    let n: Int
}

/// A server input no handler declares (K2-2 commit 3, §3.2's refusal case).
@Payload
struct CoreDiffUndeclaredServerInput: ServerInputPayload {
    let n: Int
}

/// The core's clock in the freeze cases: `now` moves only by `advance`, and a sleep returns once
/// `now` reaches its instant, so a freeze's timeout fires when the case says (the keeper's path
/// keeps its own clock: its timeouts are a short one against a held work, or one that can't fire).
final class CoreDiffClock: TurnClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = TurnInstant(nanoseconds: 0)
    /// Each parked sleep, under its own id, so a cancellation wakes only its own sleep (#1105).
    private var sleepers: [(id: UInt64, instant: TurnInstant, resume: CheckedContinuation<Void, Never>)] = []
    private var nextSleeperID: UInt64 = 0
    /// The ids of sleeps cancelled before they parked: they return at once.
    private var cancelledBeforeParking: Set<UInt64> = []
    /// Set by `setNowHoldingWakes`: no sleep returns, a due one included, until `releaseWakes`
    /// (#953 §2.1 MF-1: `now` and the wake are separate controls).
    private var wakesHeld = false

    var now: TurnInstant { lock.withLock { current } }

    /// Moves `now` to `instant` and holds every wake, so a step reads `now == instant` before the
    /// sleeper due at `instant` takes its due list.
    func setNowHoldingWakes(_ instant: TurnInstant) {
        lock.withLock {
            wakesHeld = true
            current = instant
        }
    }

    /// Ends the hold: the sleepers due at `now` return.
    func releaseWakes() {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            wakesHeld = false
            let due = sleepers.filter { $0.instant <= current }
            sleepers.removeAll { $0.instant <= current }
            return due.map(\.resume)
        }
        woken.forEach { $0.resume() }
    }

    func sleep(until instant: TurnInstant) async {
        let id: UInt64 = lock.withLock {
            defer { nextSleeperID += 1 }
            return nextSleeperID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready: Bool = lock.withLock {
                    if (current >= instant && !wakesHeld) || cancelledBeforeParking.remove(id) != nil { return true }
                    sleepers.append((id, instant, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            // Wakes this sleep only; the others keep their instants (#1105). A cancellation that
            // runs before the sleep parks marks it, and the sleep returns as it parks; one that
            // runs after a wake leaves an inert mark (ids aren't reused).
            let woken: CheckedContinuation<Void, Never>? = lock.withLock {
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
                    cancelledBeforeParking.insert(id)
                    return nil
                }
                return sleepers.remove(at: index).resume
            }
            woken?.resume()
        }
    }

    func advance(by duration: Duration) {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            wakesHeld = false
            current = current + duration
            let due = sleepers.filter { $0.instant <= current }
            sleepers.removeAll { $0.instant <= current }
            return due.map(\.resume)
        }
        woken.forEach { $0.resume() }
    }
}

/// A gate armed after the setup, so the setup's own records pass: the next record (or the next
/// `.turnRecord` hold of the keeper's path) enters it.
final class CoreDiffArmedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: WatermarkGate?
    func arm(_ gate: WatermarkGate) { lock.withLock { armed = gate } }
    func take() -> WatermarkGate? { lock.withLock { defer { armed = nil }; return armed } }
}

/// The latest value set, read from any task.
final class CoreDiffLatest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Value?
    func set(_ value: Value) { lock.withLock { latest = value } }
    var value: Value? { lock.withLock { latest } }
}

@PlainData
struct CoreDiffOutput: ResolverOutput {
    let value: Int
}

/// What a land's OnLeave resolver does, keyed by its land ID: succeeds, or throws
/// `CoreDiffError(token: 77)`.
private enum CoreDiffLeaveFailures {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failing: Set<String> = []

    static func set(_ landID: String, failing fails: Bool) {
        lock.withLock { if fails { failing.insert(landID) } else { failing.remove(landID) } }
    }
    static func fails(_ landID: String) -> Bool { lock.withLock { failing.contains(landID) } }
}

/// An action whose resolver runs in a job (K2-2 plan, commit 0): it throws
/// `CoreDiffError(token: n)` when `fails`, and waits on its land's gate when one is set.
@Payload
struct CoreDiffJobAction: ActionPayload {
    typealias Response = CoreDiffAck
    let n: Int
    let fails: Bool
}

@PlainData
struct CoreDiffJobResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = CoreDiffOutput
    let n: Int
    let fails: Bool
    let landID: String
    func resolve(_ deps: NoServices) async throws -> CoreDiffOutput {
        await CoreDiffJobGates.gate(landID)?.enterAndWait()
        if fails { throw CoreDiffError(token: n) }
        return CoreDiffOutput(value: n)
    }
}

/// OnInitialize's resolver: it waits at its land's gate when one is set, then throws when the
/// land is marked failing (Review on #966, MF2: the core twins of the keeper's T-cases).
@PlainData
struct CoreDiffInitResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = CoreDiffOutput
    let landID: String
    func resolve(_ deps: NoServices) async throws -> CoreDiffOutput {
        if let gate = CoreDiffInitGates.gate(landID) {
            if CoreDiffInitGates.honoursCancellation(landID) {
                try await gate.holdHonouringCancellation { CoreDiffInitGates.noteCancelSeen(landID) }
            } else {
                await gate.holdIgnoringCancellation()
            }
        }
        if CoreDiffInitGates.fails(landID) { throw CoreDiffError(token: -1) }
        return CoreDiffOutput(value: 1)
    }
}

extension WatermarkGate {
    /// A resolver that ignores cancellation (#955): only `release()` ends the wait, so a
    /// cancelled task stays here. A task group waits for such a child, so only a race that
    /// doesn't wait for the group can return before the release.
    func holdIgnoringCancellation() async {
        await enterAndWait()
    }

    /// A resolver that honours cancellation (#955): a cancel ends the wait (it releases this
    /// gate), and the resolver throws `CancellationError`. `cancelSeen` runs in the cancel's
    /// handler, so a case can tell the cancel reached the resolver (Review r1 on #996).
    func holdHonouringCancellation(cancelSeen: @escaping @Sendable () -> Void) async throws {
        await withTaskCancellationHandler {
            await enterAndWait()
        } onCancel: {
            cancelSeen()
            release()
        }
        try Task.checkCancellation()
    }
}

/// OnInitialize's gate and failure mark, by land ID (the core and its twin's source share it).
enum CoreDiffInitGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: WatermarkGate] = [:]
    nonisolated(unsafe) private static var failing: Set<String> = []
    static func set(_ landID: String, _ gate: WatermarkGate?) { lock.withLock { gates[landID] = gate } }
    static func gate(_ landID: String) -> WatermarkGate? { lock.withLock { gates[landID] } }
    static func setFails(_ landID: String, _ fails: Bool) { lock.withLock { if fails { failing.insert(landID) } else { failing.remove(landID) } } }
    static func fails(_ landID: String) -> Bool { lock.withLock { failing.contains(landID) } }
    nonisolated(unsafe) private static var honouring: Set<String> = []
    /// The resolver's hold at the gate honours cancellation (`holdHonouringCancellation`);
    /// otherwise it ignores it (`holdIgnoringCancellation`).
    static func setHonoursCancellation(_ landID: String, _ honours: Bool) { lock.withLock { if honours { honouring.insert(landID) } else { honouring.remove(landID) } } }
    static func honoursCancellation(_ landID: String) -> Bool { lock.withLock { honouring.contains(landID) } }
    nonisolated(unsafe) private static var cancelsSeen: [String: Int] = [:]
    /// The cancels that reached a resolver holding at its land's gate (`holdHonouringCancellation`).
    static func noteCancelSeen(_ landID: String) { lock.withLock { cancelsSeen[landID, default: 0] += 1 } }
    static func cancelsSeen(_ landID: String) -> Int { lock.withLock { cancelsSeen[landID, default: 0] } }
    static func clearCancelsSeen(_ landID: String) { lock.withLock { cancelsSeen[landID] = nil } }
}

/// OnLeave's resolver gate, by land ID: taken by the next OnLeave resolver that runs, so a
/// case holds one leave on one path at a time.
enum CoreDiffLeaveGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: WatermarkGate] = [:]
    static func arm(_ landID: String, _ gate: WatermarkGate) { lock.withLock { gates[landID] = gate } }
    static func take(_ landID: String) -> WatermarkGate? { lock.withLock { gates.removeValue(forKey: landID) } }
}

/// A job's resolver gate, by land ID: a case that holds the job sets it on both lands.
enum CoreDiffJobGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: WatermarkGate] = [:]
    static func set(_ landID: String, _ gate: WatermarkGate?) { lock.withLock { gates[landID] = gate } }
    static func gate(_ landID: String) -> WatermarkGate? { lock.withLock { gates[landID] } }
}

/// A join resolver's gate, by land ID: taken by the next join resolver that runs (a case
/// holds one join's CanJoin resolvers).
enum CoreDiffJoinGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: WatermarkGate] = [:]
    static func arm(_ landID: String, _ gate: WatermarkGate) { lock.withLock { gates[landID] = gate } }
    static func take(_ landID: String) -> WatermarkGate? { lock.withLock { gates.removeValue(forKey: landID) } }
}

/// CanJoin handler calls, by land ID (Review r8 on #1004: a voided join's J2 never runs).
enum CoreDiffCanJoinCalls {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var calls: [String: Int] = [:]
    static func note(_ landID: String) { lock.withLock { calls[landID, default: 0] += 1 } }
    static func count(_ landID: String) -> Int { lock.withLock { calls[landID, default: 0] } }
}

/// Join resolver runs (CanJoin's and OnJoin's), by land ID (Review r9 on #1004: a join voided at
/// its `.join` step starts none).
enum CoreDiffJoinResolverRuns {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var runs: [String: Int] = [:]
    static func note(_ landID: String) { lock.withLock { runs[landID, default: 0] += 1 } }
    static func count(_ landID: String) -> Int { lock.withLock { runs[landID, default: 0] } }
}

/// Lands whose join resolver throws once its gate opens (Codex on #1004, C2).
enum CoreDiffJoinFailures {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failing: Set<String> = []
    static func set(_ landID: String, failing fails: Bool) {
        lock.withLock { if fails { failing.insert(landID) } else { failing.remove(landID) } }
    }
    static func fails(_ landID: String) -> Bool { lock.withLock { failing.contains(landID) } }
}

struct CoreDiffJoinResolver: ContextResolver {
    typealias Output = CoreDiffOutput
    static func resolve(ctx: ResolverContext) async throws -> CoreDiffOutput {
        CoreDiffJoinResolverRuns.note(ctx.landID)
        await CoreDiffJoinGates.take(ctx.landID)?.enterAndWait()
        if CoreDiffJoinFailures.fails(ctx.landID) { throw CoreDiffError(token: 78) }
        return CoreDiffOutput(value: 1)
    }
}

/// A task a probe cancels from inside a step (the cancel's flag is set synchronously there,
/// and its withdraw hop queues behind the step: `BarrierTests.flagSticksAcrossReleaseAndRewait`).
final class CoreDiffCancelOnProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var cancel: (@Sendable () -> Void)?
    private var name: String?
    private(set) var fired = false
    func arm<T: Sendable>(_ name: String, _ task: Task<T, any Error>) { lock.withLock { self.name = name; self.cancel = { task.cancel() } } }
    var probe: @Sendable (String) -> Void {
        { [self] event in
            let cancel: (@Sendable () -> Void)? = lock.withLock {
                guard event == name, let c = self.cancel else { return nil }
                self.cancel = nil
                fired = true
                return c
            }
            cancel?()
        }
    }
}

struct CoreDiffLeaveResolver: ContextResolver {
    typealias Output = CoreDiffOutput
    static func resolve(ctx: ResolverContext) async throws -> CoreDiffOutput {
        await CoreDiffLeaveGates.take(ctx.landID)?.enterAndWait()
        if CoreDiffLeaveFailures.fails(ctx.landID) { throw CoreDiffError(token: 77) }
        return CoreDiffOutput(value: 2)
    }
}

/// The shapes a case picks.
struct CoreDiffShape: Sendable, CustomStringConvertible {
    var tick: Bool
    /// CanJoin and OnJoin each with a resolver (else without).
    var joinResolvers: Bool
    /// OnLeave with a resolver; without one, the leave appends in L1.
    var leaveResolver: Bool
    /// No OnLeave at all: L1 ends the leave at once.
    var noOnLeave = false
    /// `DestroyWhenEmpty(after: 50 ms)`: an emptied land stages the timer's start, and a timer
    /// nobody cancels reaches `.destroyTimerFired` soon.
    var destroysWhenEmpty = false
    /// The destroy timer's delay: 50 ms where a case waits for it to fire, 1 h where it must not.
    var destroyDelay: Duration = .milliseconds(50)
    /// OnInitialize with a resolver (tickless, no destroy timer): it logs "init:<value>", then
    /// fires the land's `CoreDiffHandlerReentry` hook (the keeper's T11 shape, when registered).
    var onInitialize = false
    /// OnInitialize in two stages whose `validate` throws (Review on #966, MF2 (b)), after it
    /// fires the land's `CoreDiffHandlerReentry` hook (when registered).
    var initializeRefuses = false
    /// A sync handler (`StateSync`, with a tick when `tick`, no destroy timer) that fires the land's
    /// `CoreDiffHandlerReentry` hook (Review r1 on #997, MF1).
    var syncHandlerFires = false

    var description: String {
        "\(tick ? "tick" : "tickless"), join resolvers \(joinResolvers), leave resolver \(leaveResolver)\(noOnLeave ? ", no OnLeave" : "")\(destroysWhenEmpty ? ", destroys when empty" : "")"
    }
}

@Sendable private func coreDiffTick(_ state: inout CoreDiffState, _ ctx: LandContext) {
    state.log.append("tick")
    // The tokenless step's re-entry (a handler reaching a guarded entry, not through `callOut`).
    CoreDiffHandlerReentry.fire(ctx.landID)
    ctx.emitEvent(CoreDiffServerEvent(n: 1), to: .all)
    ctx.emitEvent(CoreDiffServerEvent(n: 2), to: .all)
}

func coreDiffDefinition(_ shape: CoreDiffShape) -> LandDefinition<CoreDiffState> {
    Land("core-diff", using: CoreDiffState.self) {
        AccessControl { MaxPlayers(4) }
        ClientEvents { Register(CoreDiffEvent.self) }
        ServerEvents { Register(CoreDiffServerEvent.self) }
        Rules {
            HandleServerInput(CoreDiffServerInput.self) { state, input, _ in state.log.append("input:\(input.n)") }
            if shape.joinResolvers {
                CanJoin(resolvers: CoreDiffJoinResolver.self) { _, session, _, ctx in
                    CoreDiffCanJoinCalls.note(ctx.landID)
                    return .allow
                }
                OnJoin(resolvers: CoreDiffJoinResolver.self) { state, _, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
            } else {
                CanJoin { _, session, _ in
                    session.playerID == "denied" ? .deny(reason: "denied") : .allow
                }
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue)")
                    // The freeze cases' land failure: a join isn't held by the freeze.
                    CoreDiffHandlerReentry.fire(ctx.landID)
                }
            }
            if !shape.noOnLeave {
                if shape.leaveResolver {
                    OnLeave(resolvers: CoreDiffLeaveResolver.self) { state, _, ctx in state.log.append("leave:\(ctx.playerID.rawValue)") }
                } else {
                    OnLeave { state, ctx in state.log.append("leave:\(ctx.playerID.rawValue)") }
                }
            }
            HandleAction(CoreDiffAction.self).validate { _, action, _ in
                Verdict {
                    if action.fails { throw CoreDiffError(token: action.n) }
                }
            } apply: { state, action, _ in
                state.log.append("action:\(action.n)")
                return CoreDiffAck(n: action.n)
            }
            HandleAction(CoreDiffJobAction.self).prepare { _, action, ctx in
                CoreDiffJobResolver(n: action.n, fails: action.fails, landID: ctx.landID)
            } validate: { _, _, _, _ in .accept } apply: { state, action, output, _ in
                state.log.append("job:\(action.n):\(output?.value ?? -1)")
                return CoreDiffAck(n: action.n)
            }
            HandleEvent(CoreDiffEvent.self).validate { _, event, _ in
                Verdict {
                    if event.fails { throw CoreDiffError(token: event.n) }
                }
            } apply: { state, event, _ in
                state.log.append("event:\(event.n)")
            }
        }
        // `Lifetime`'s builder takes no `if`: one block per combination. Two events per tick: the
        // eventful path (§16 item 11).
        if shape.initializeRefuses {
            Lifetime {
                // `validate` fires the land's re-entry hook first, when a case registered one.
                OnInitialize().validate { _, ctx in
                    Verdict {
                        CoreDiffHandlerReentry.fire(ctx.landID)
                        throw CoreDiffError(token: -2)
                    }
                } apply: { state, _ in state.log.append("init:applied") }
                // Destroy handlers a failed initialization's drain must skip (#104), so a case
                // can see that they didn't run (Review r2 on #969).
                DestroyWhenEmpty(after: .seconds(3600)) { state, _ in state.log.append("destroyWhenEmpty") }
                OnFinalize { state, _ in state.log.append("finalize") }
                AfterFinalize { _, _ in }
            }
        } else if shape.syncHandlerFires && shape.tick {
            Lifetime {
                Tick(every: .seconds(3600)) { state, ctx in coreDiffTick(&state, ctx) }
                StateSync(every: .seconds(3600)) { _, ctx in CoreDiffHandlerReentry.fire(ctx.landID) }
            }
        } else if shape.syncHandlerFires {
            Lifetime {
                StateSync(every: .seconds(3600)) { _, ctx in CoreDiffHandlerReentry.fire(ctx.landID) }
            }
        } else if shape.onInitialize {
            Lifetime {
                OnInitialize().prepare { _, ctx in CoreDiffInitResolver(landID: ctx.landID) } apply: { state, output, ctx in
                    state.log.append("init:\(output?.value ?? -1)")
                    CoreDiffHandlerReentry.fire(ctx.landID)
                }
            }
        } else if shape.tick && shape.destroysWhenEmpty {
            Lifetime {
                Tick(every: .seconds(3600)) { state, ctx in coreDiffTick(&state, ctx) }
                DestroyWhenEmpty(after: shape.destroyDelay)
            }
        } else if shape.tick {
            Lifetime {
                Tick(every: .seconds(3600)) { state, ctx in coreDiffTick(&state, ctx) }
            }
        } else if shape.destroysWhenEmpty {
            Lifetime {
                DestroyWhenEmpty(after: shape.destroyDelay)
            }
        }
    }
}

// MARK: - The harness

/// The core's test adopter (K2-2 commit 4c): the production `LiveLandTurns`, with the
/// differential's hooks (`CoreDiffHooks`) and the test API below.
typealias KeeperCoreHarness = LiveLandTurns

extension KeeperModel {
    /// The model's state as the differential's land state (#1097 step 4: the model holds it
    /// erased).
    var diffState: CoreDiffState { state as! CoreDiffState }
}

/// The differential's gates and logs, as `LiveLandTurns`' one optional hooks entry (plan §15).
final class CoreDiffHooks: LiveLandTurnsTestHooks, @unchecked Sendable {
    private let lock = NSLock()
    private var flushedStore: [KeeperOutput] = []
    private var inputsSeenStore: [String] = []
    private var armedFlushStore: (input: KeeperInput, query: KeeperQuery)?
    private var flushQueryAnswersStore: [(answer: KeeperAnswer, pendingAtQuery: [Int64], tickAtQuery: Int64)] = []
    /// Every output flushed, in order.
    var flushed: [KeeperOutput] { lock.withLock { flushedStore } }
    /// Every input sent and every effect result, by route name, so a case can check that no
    /// deferred input reached the machine.
    var inputsSeen: [String] { lock.withLock { inputsSeenStore } }
    /// §16 item 5: what the armed flush-time query saw.
    var flushQueryAnswers: [(answer: KeeperAnswer, pendingAtQuery: [Int64], tickAtQuery: Int64)] { lock.withLock { flushQueryAnswersStore } }
    /// When set, every record hand-off waits here before it runs (released: passes).
    let recordGate: WatermarkGate?
    /// The next record hand-off after `arm` waits here (the freeze cases' held work).
    let armedRecordGate = CoreDiffArmedGate()
    /// Holds the next `.afterTurn` follow-up's wake once armed (K2-2 commit 3c).
    let followUpHold = CoreDiffArmedGate()
    /// The owner's `.drainStart` hold (the keeper's `holds.at(.drainStart)`, M7).
    let armedDrainStartGate = CoreDiffArmedGate()
    /// The owner's `.landFailedTeardown` hold (the keeper's `runFailureTeardown`).
    let armedFailureTeardownGate = CoreDiffArmedGate()
    /// "drain finished" once per flushed `.detachTransport` (Review r1 on #969).
    let drainFinishes = EventLog()
    /// The last `.initializeResolvers` effect's request, kept as it starts.
    let initializeResolvingSeen = CoreDiffLatest<KeeperInitializeResolving>()
    /// Holds the `.initializeResolvers` perform before it starts the run through the box, so a
    /// case can apply a land failure between the `.initialize` step and the start (Review r3 on
    /// #996: the box's nil branch).
    let initializeStartGate = CoreDiffArmedGate()
    /// Holds the owner's `.initializeDone` (its answer to `.startLoops`) once armed, so a case can
    /// finish a drain while the initialization is in `.startingLoops` (Review r7 on #1004).
    let startLoopsGate = CoreDiffArmedGate()
    /// Holds the facade's `forceShutdown` before it returns (the keeper's `.forceShutdownReturn`).
    let forceShutdownReturnGate = CoreDiffArmedGate()
    /// Each `.initializeRecord` effect, as it starts its wait for the recorder.
    let recordHandOffs = EventLog()
    /// One "wake `id`" per sync follow-up's effect that returned (K2-2 commit 3c).
    let followUpWakes = EventLog()
    /// The names of the inputs whose step has ended (`onInputSteppedForTesting`).
    let steppedEvents = EventLog()

    init(recordGate: WatermarkGate?) { self.recordGate = recordGate }

    func hold(_ point: LiveLandTurnsHoldPoint) async {
        switch point {
        case .followUpWake:
            await followUpHold.take()?.enterAndWait()
        case .recordHandOff:
            await recordGate?.enterAndWait()
            await armedRecordGate.take()?.enterAndWait()
        case .initializeRecordHandOff:
            await armedRecordGate.take()?.enterAndWait()
        case .initializeStart:
            await initializeStartGate.take()?.enterAndWait()
        case .forceShutdownReturn:
            await forceShutdownReturnGate.take()?.enterAndWait()
        case .failureTeardown, .drainStart:
            break
        }
    }

    func takeFlushHold(_ point: LiveLandTurnsHoldPoint) -> (@Sendable () async -> Void)? {
        let gate: WatermarkGate?
        switch point {
        case .failureTeardown: gate = armedFailureTeardownGate.take()
        case .drainStart: gate = armedDrainStartGate.take()
        default: gate = nil
        }
        guard let gate else { return nil }
        return { await gate.enterAndWait() }
    }

    func noteInput(_ name: String) { lock.withLock { inputsSeenStore.append(name) } }
    func noteFlush(_ outputs: [KeeperOutput]) {
        lock.withLock { flushedStore.append(contentsOf: outputs) }
        for case .detachTransport in outputs { drainFinishes.append("drain finished") }
    }
    func noteInitializeResolving(_ resolving: KeeperInitializeResolving) { initializeResolvingSeen.set(resolving) }
    func noteInitializeRecord(hasSubmission: Bool) { recordHandOffs.append(hasSubmission ? "awaiting the hand-off" : "no submission") }
    func noteFollowUpWake(_ id: UInt64) { followUpWakes.append("wake \(id)") }

    func armFlush(send input: KeeperInput, thenAsk query: KeeperQuery) { lock.withLock { armedFlushStore = (input, query) } }
    func afterFlush(_ turns: isolated LiveLandTurns) {
        guard let (input, question) = lock.withLock({ () -> (input: KeeperInput, query: KeeperQuery)? in defer { armedFlushStore = nil }; return armedFlushStore }) else { return }
        // The core's flush: a send is queued behind this flush, and a query is answered in place,
        // as its own step (TurnActor.swift's flush rules).
        turns.sendNoted(input)
        let answer = turns.query(question)
        let model = turns.core.read { copy $0 }
        lock.withLock { flushQueryAnswersStore.append((answer, model.pendingItems.map(\.sequence), model.lastCommittedTickId)) }
    }
}

extension LiveLandTurns {
    /// A harness over a keeper's core twin. Its owner answers `.startLoops` at once: the twin
    /// has no loops to configure, so `.initializeDone` stands for loops configured (Review on
    /// #966, MF2 (c)), and a case drives `.tickDue` itself.
    init(_ twin: (model: KeeperModel, behavior: KeeperBehavior, store: KeeperSideStore, owner: any KeeperOwnerIdentity), recordGate: WatermarkGate? = nil,
         clock: CoreDiffClock? = nil) {
        self.init(
            model: twin.model, behavior: twin.behavior, store: twin.store, owner: twin.owner,
            clock: clock.map { $0 as any TurnClock } ?? SystemTurnClock(),
            startLoops: { turns, _ in
                if let gate = turns.startLoopsGate.take() {
                    Task {
                        await gate.enterAndWait()
                        await turns.sendNoted(.initializeDone(tickLoopConfigured: true, syncLoopConfigured: true))
                    }
                } else {
                    turns.sendNoted(.initializeDone(tickLoopConfigured: true, syncLoopConfigured: true))
                }
            },
            hooks: CoreDiffHooks(recordGate: recordGate)
        )
    }

    /// The owner keeper (the pair keeps its source alive), for the cases that name it.
    nonisolated var owner: any AnyObject & Sendable { ownerKeeper! }

    /// The differential's hooks (every harness has them).
    nonisolated var diff: CoreDiffHooks { hooks as! CoreDiffHooks }
    nonisolated var recordGate: WatermarkGate? { diff.recordGate }
    nonisolated var armedRecordGate: CoreDiffArmedGate { diff.armedRecordGate }
    nonisolated var followUpHold: CoreDiffArmedGate { diff.followUpHold }
    nonisolated var armedDrainStartGate: CoreDiffArmedGate { diff.armedDrainStartGate }
    nonisolated var armedFailureTeardownGate: CoreDiffArmedGate { diff.armedFailureTeardownGate }
    nonisolated var drainFinishes: EventLog { diff.drainFinishes }
    nonisolated var initializeResolvingSeen: CoreDiffLatest<KeeperInitializeResolving> { diff.initializeResolvingSeen }
    nonisolated var recordHandOffs: EventLog { diff.recordHandOffs }
    nonisolated var initializeStartGate: CoreDiffArmedGate { diff.initializeStartGate }
    nonisolated var startLoopsGate: CoreDiffArmedGate { diff.startLoopsGate }
    nonisolated var forceShutdownReturnGate: CoreDiffArmedGate { diff.forceShutdownReturnGate }
    /// OnInitialize's abandoned groups, as the keeper's `abandonmentCounter` counts them (the
    /// store's counter, which the effect's abandonment reports to), so a case can wait for an
    /// abandoned group's end on the core too (Review r1 on #996).
    nonisolated var initializeAbandonments: LandAbandonmentCounter { abandonmentCounter }
    nonisolated var followUpWakes: EventLog { diff.followUpWakes }
    var flushed: [KeeperOutput] { diff.flushed }
    var inputsSeen: [String] { diff.inputsSeen }
    var flushQueryAnswers: [(answer: KeeperAnswer, pendingAtQuery: [Int64], tickAtQuery: Int64)] { diff.flushQueryAnswers }

    /// §16 item 5: the next flush sends `input`, then asks `query`.
    func armFlush(send input: KeeperInput, thenAsk query: KeeperQuery) {
        diff.armFlush(send: input, thenAsk: query)
    }

    /// Binds the side store to this actor and starts `.land` (as the owner's initialization
    /// will, K2-2), unless `startsLand` is false.
    func start(startsLand: Bool = true) {
        store.bind(to: self)
        let stepped = diff.steppedEvents
        store.withSide { side in side.onInputSteppedForTesting = { stepped.append($0) } }
        guard startsLand else { return }
        sendNoted(.startLand)
    }

    var droppedOutputs: Int { core.stats.droppedOutputs }
    /// The attached gate's copy (plan §14.2): its type name, and whether it holds the attached
    /// transport itself.
    func attachedGate() -> (name: String, matches: Bool, id: ObjectIdentifier?) {
        store.withSide { side in
            (side.sharedAttachedGate.port.map { "\(type(of: $0))" } ?? "-", side.attachedGateMatches,
             side.sharedAttachedGate.port.map { ObjectIdentifier($0 as AnyObject) })
        }
    }
    /// The core's open requests and queued inputs, read between steps: a case checks a step's
    /// effect at once instead of waiting for an event that a broken step never sends.
    var openRequests: Int { core.stats.openRequests }
    var queuedInputs: Int { core.stats.queued }
    var syncFollowUpRecords: Int { store.withSide { side in side.coreInputReplies.syncFollowUps.count } }

    /// Closes the core's intake at the end of a `.requestJoinSyncTurn` step (a `.control` input
    /// that does nothing on a land without a port), and waits for that step.
    func closeIntake() async -> Bool {
        store.withSide { side in side.coreInputReplies.closesIntakeForTesting = true }
        let before = steppedCount("requestJoinSyncTurn")
        drive(.requestJoinSyncTurn)
        return await waitForInputs(named: "requestJoinSyncTurn", count: before + 1)
    }

    /// Yields once per input drain's end (the side's `input-drain-end` probe), and counts them.
    /// Install after `start` (the store must be bound) and before the drain.
    /// Installs the side's probe (the keeper's `setInTurnProbeForTesting`).
    func setProbe(_ probe: (@Sendable (String) -> Void)?) {
        store.withSide { side in side.probe = probe }
    }

    func drainEnds() -> (stream: AsyncStream<Void>, count: CoreDiffCounter) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let count = CoreDiffCounter()
        store.withSide { side in
            side.probe = { name in
                guard name == "input-drain-end" else { return }
                count.increment()
                continuation.yield()
            }
        }
        return (stream, count)
    }

    /// The folds the flush received, in order.
    var flushedFolds: [PendingFold] {
        diff.flushed.compactMap { if case let .fold(fold) = $0 { fold } else { nil } }
    }

    /// Sends an input that has no reply; its step and flush run before this returns.
    func drive(_ input: KeeperInput) {
        sendNoted(input)
    }

    func call(_ input: KeeperInput) async throws -> KeeperReply {
        diff.noteInput(input.routeName)
        return try await sendAndWait(input, cancellation: .ignoresCancel)
    }

    /// A call whose task's cancel withdraws it (`.cancelsCall`): the facade's joins from commit 4.
    /// A barrier wait it is in ends `.withdrawn` (#953), and the caller gets `CancellationError`.
    func callCancellable(_ input: KeeperInput) async throws -> KeeperReply {
        diff.noteInput(input.routeName)
        return try await sendAndWait(input, cancellation: .cancelsCall)
    }

    /// The box of the job `sequence` (the side's job table): a waiting caller cancels the job
    /// through it, as the keeper's `awaitActionResult` handler does.
    func jobBox(_ sequence: Int64) -> KeeperActionJobTask? {
        store.withSide { $0.actions.jobTask(sequence) }
    }

    // The sync entries (`syncTurnNow(via:reason:ticket:)`, `syncTurnTicket(via:)`) are the
    // facade's own since K2-2 commit 4d-1 (`KeeperOwner.swift`): the cases call them there.

    func ask(_ question: KeeperQuery) -> KeeperAnswer {
        query(question)
    }

    func differentialRead() -> KeeperDifferentialRead {
        let model = core.read { copy $0 }
        let keys = core.barrierKeysForTesting
        let barrier = (
            waiters: core.barrierWaitersForTesting,
            tests: keys.filter { if case .test = $0 { true } else { false } }.count,
            actionJobs: keys.filter { if case .actionJobs = $0 { true } else { false } }.count
        )
        return store.withSide { KeeperDifferentialRead(model: model, side: $0, barrier: barrier) }
    }

    /// Waits until `count` inputs named `name` have stepped. False, with an issue, at the hang
    /// bound: a case that needs the step guards on it and stops.
    func waitForInputs(named name: String, count: Int, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let reached = await diff.steppedEvents.waitFor { $0.filter { $0 == name }.count >= count }
        if !reached { Issue.record("\(count) × \(name) never stepped: seen \(diff.inputsSeen), stepped \(diff.steppedEvents.events)", sourceLocation: sourceLocation) }
        return reached
    }

    /// The twin's own recorder queue (tests that hold a submission ahead of the core's record).
    func recorderSubmissions() -> ReevaluationSubmissionTracker {
        store.withSide { side in side.submissionsForTesting }
    }

    /// Waits for the record submissions the core's flushes made (the twin's own tracker).
    func waitForSubmissions() async {
        let tracker = store.withSide { side in side.submissionsForTesting }
        await tracker.waitForAll()
    }

    /// Whether the twin's side holds a bound sync requester (`bindSyncRequester`, T8b's port).
    /// The turn core's barrier waiters and its cancellation flags now (Review on #983).
    func barrierTables() -> (waiters: Int, cancelled: Int) {
        (core.barrierWaitersForTesting, core.cancelledCallersForTesting)
    }

    /// Waits (bounded) until the core holds no caller-cancel flag. A `.cancelsCall` cancel sets
    /// one in its `onCancel`, and its hop's `defer` removes it, so this returns once every such
    /// hop has run. The facade's `.ignoresCancel` join sets none, so it returns at once (Review r11
    /// on #1004: m5e's `CancellationError` comes from that hop).
    func waitForNoCancelFlags(sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let end = ContinuousClock.now + .seconds(60)
        while core.cancelledCallersForTesting > 0 {
            guard ContinuousClock.now < end else { // wall-clock: no event marks a `.cancelsCall` hop's end; on the real join no flag is set, so the loop never runs
                Issue.record("a caller-cancel flag outlived the hang bound: \(core.cancelledCallersForTesting)", sourceLocation: sourceLocation)
                return false
            }
            await Task.yield() // wall-clock: as above; only a mutant (m5e) ever spins here
        }
        return true
    }

    /// "stale cancellation" once per cancel hop that found its call answered: the hop that
    /// removes the cancel's flag (`callerCancelled`).
    func staleCancellations() -> EventLog {
        let log = EventLog()
        core.onDiagnostic = { if case .staleCancellation = $0 { log.append("stale cancellation") } }
        return log
    }

    /// How many steps of `name` ran so far.
    func steppedCount(_ name: String) -> Int {
        diff.steppedEvents.events.filter { $0 == name }.count
    }

    func hasBoundRequester() -> Bool {
        store.withSide { side in side.sharedBoundRequester.port != nil }
    }

    /// The twin's own drop counter for the destroy handlers' outputs (`openStepScope`'s
    /// `droppingInto:`, #893), read from its side.
    func destroyHandlerOutputsDropped() -> Int {
        store.withSide { side in side.sharedDestroyHandlerOutputsDropped.count }
    }

    /// The core's armed deadlines (its one timer's live entries), so a case checks that a
    /// timer it expects gone is gone, not only that its waiter is.
    var liveDeadlines: Int { core.liveDeadlinesForTesting }

    /// The drain flag only, on the twin: unlike the keeper's `markDrainingForTesting`, it clears
    /// no players, services or reservations (its cases join no player) and starts no drain
    /// (Review on #966, MF2 (e); r2's nit).
    func markDraining(cause: LandDestructionCause) {
        store.withSide { side in side.sharedDrainFlag.set(cause: cause) }
    }

    func keepLastDestroyTicket() {
        store.withSide { side in side.keepsLastDestroyTicketForTesting = true }
    }

    /// Installs the side's flush trace.
    func setFlushTrace(_ trace: @escaping @Sendable (String) -> Void) {
        store.withSide { side in side.flushTraceForTesting = trace }
    }
}

/// A tick handler's re-entry, by land ID: the case registers what its land's handler calls
/// (parallel cases have their own land IDs).
enum CoreDiffHandlerReentry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hooks: [String: @Sendable () -> Void] = [:]
    static func register(_ landID: String, _ hook: @escaping @Sendable () -> Void) { lock.withLock { hooks[landID] = hook } }
    static func clear(_ landID: String) { _ = lock.withLock { hooks.removeValue(forKey: landID) } }
    /// Whether a registered hook is still unfired.
    static func isArmed(_ landID: String) -> Bool { lock.withLock { hooks[landID] != nil } }
    static func fire(_ landID: String) {
        // One-shot.
        let hook = lock.withLock { hooks.removeValue(forKey: landID) }
        hook?()
    }
}

/// One path's ordered trace (§6, MF3's fix): every port call with its contents, and every effect
/// a flush runs (the staged actions and the recorder hand-offs, by label), in the order they
/// happen. `runsSyncPhaseInTurn` is left out: the keeper's path asks the port, the core's step
/// carries its input's read (K2-1, until K2-2's binding token), a stated asymmetry. The same holds
/// for a requested sync-only turn (`.syncTurnNow`): its arm asks the witness once, and the body's
/// second ask inside `callOut` is short-circuited on the core (K2-2 plan §10).
final class CoreDiffTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    /// The same entries as events, so a case can wait for one (bounded, never by timing).
    private let events = EventLog()
    func append(_ entry: String) {
        lock.withLock { entries.append(entry) }
        events.append(entry)
    }
    func clear() { lock.withLock { entries.removeAll() } }
    var all: [String] { lock.withLock { entries } }
    /// Waits until `entry` was appended; false after `testHangBound`.
    func waitFor(_ entry: String) async -> Bool { await events.waitFor(entry) }
}

/// The port that writes the trace. When armed, its `runSyncPhaseInTurn` re-enters `keeper` once
/// with a guarded entry (`submitSyncStream`), which the sentinel refuses mid-step.
final class CoreDiffTraceTransport: LandKeeperSettlePort, @unchecked Sendable {
    /// Which sync follow-up a committed or deferred phase asks for (Review round 2 on #938).
    enum FollowUp: Sendable, CaseIterable { case none, joinsAwaiting, keptEvents, deferred }
    let trace: CoreDiffTrace
    var followUp: FollowUp = .none
    /// How many phases answer `followUp`, then none. Finite by default: a follow-up answered on
    /// every phase chains sync-only turns that never suspend (#1074).
    var followUpPhasesLeft = 1
    /// Drafts every sync phase returns, whatever its result: a phase that ran leaves them in the
    /// record, so a case can tell a phase that didn't run from one that recorded nothing.
    var phaseDrafts: [SyncStreamDraft] = []
    /// The writer-drain wait blocks until cancelled (K2-2 commit 3c), logging "drain entered"
    /// and "drain cancelled" in `drainEntered`.
    var drainBlocks = false
    let drainEntered = EventLog()
    private var drainWait: CoreDiffDrainWait?
    private let lock = NSLock()
    private weak var reentryKeeper: LandKeeper<CoreDiffState>?
    init(_ trace: CoreDiffTrace) { self.trace = trace }

    func armReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { reentryKeeper = keeper } }

    private weak var witnessReentryKeeper: LandKeeper<CoreDiffState>?
    private var witnessCalls = 0
    /// The next in-turn witness re-enters `keeper` (the settle's `.settleCheck`, #948 round 2).
    func armWitnessReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { witnessReentryKeeper = keeper } }
    private var witnessCallback: (@Sendable () -> Void)?
    /// The next in-turn witness calls `callback` first (K2-2 commit 4d-1: a callback into a
    /// facade entry, or into the keeper's twin, from inside the settle's step).
    func armWitnessCallback(_ callback: @escaping @Sendable () -> Void) { lock.withLock { witnessCallback = callback } }
    private weak var foldsReentryKeeper: LandKeeper<CoreDiffState>?
    /// The next `recordsInTurnSyncFolds` read re-enters `keeper` (Review r1 on #990).
    func armFoldsReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { foldsReentryKeeper = keeper } }
    private weak var joinsReentryKeeper: LandKeeper<CoreDiffState>?
    private var joinsReentryOnRead: Int?
    /// The `read`th `hasJoinsAwaitingSync` read from now re-enters `keeper` (Review r1 on #990).
    func armJoinsReentry(_ keeper: LandKeeper<CoreDiffState>, onRead read: Int) {
        lock.withLock { joinsReentryKeeper = keeper; joinsReentryOnRead = read }
    }
    /// How many times the in-turn witness was asked. Not traced: the ordered traces leave the
    /// witness out (#938 round 1).
    var witnessCount: Int { lock.withLock { witnessCalls } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async { trace.append("sendEvent \(event) to \(target)") }
    /// Holds the port's `onLandDestroyed` once armed (a case reads the land mid-notify).
    let destroyedHold = CoreDiffArmedGate()
    func onLandDestroyed() async {
        await destroyedHold.take()?.enterAndWait()
        trace.append("onLandDestroyed")
    }
    func landDidFail(_ failure: LandFailure) async { trace.append("landDidFail \(failure.kind) \(failure.detail)") }
    func closeOutputs(for failure: LandFailure) { trace.append("closeOutputs \(failure.kind) \(failure.detail)") }
    /// What the in-turn witness answers (a refusing port answers false for every owner).
    var witnessAnswer = true
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        if let callback = lock.withLock({ () -> (@Sendable () -> Void)? in defer { witnessCallback = nil }; return witnessCallback }) {
            callback()
        }
        if let reentry = lock.withLock({ () -> LandKeeper<CoreDiffState>? in
            witnessCalls += 1
            defer { witnessReentryKeeper = nil }
            return witnessReentryKeeper
        }) {
            trace.append("re-enter submitSyncStream from the witness")
            reentry.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the witness's re-entry the sentinel refuses
        }
        return lock.withLock { witnessAnswer }
    }
    func runSettlePhaseInTurn<S: StateNodeProtocol>(state: S, settle: InTurnSettle, recording: InTurnSyncRecording?) -> InTurnSyncOutput {
        trace.append("runSettlePhaseInTurn \(settle.generation)")
        return InTurnSyncOutput(.notRequested, syncStream: [], settle: .empty(membershipEpoch: 0))
    }
    /// What the admission answers (K2-2 commit 3b's cases admit).
    var admission: JoinAdmission = .notAdmitted
    private weak var admissionReentryKeeper: LandKeeper<CoreDiffState>?
    /// The next admission re-enters `keeper` (K2-2 commit 3b).
    func armAdmissionReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { admissionReentryKeeper = keeper } }
    /// The admission's answer, traced (`admitJoiningSessionInStep` asks it).
    private func admitJoiningSession(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch) -> JoinAdmission {
        trace.append("admitJoiningSession \(playerID) \(clientID) \(sessionID) \(joinSequence.map(String.init) ?? "-")")
        if let keeper = lock.withLock({ () -> LandKeeper<CoreDiffState>? in defer { admissionReentryKeeper = nil }; return admissionReentryKeeper }) {
            trace.append("re-enter submitSyncStream from the admission")
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the admission's re-entry the sentinel refuses
        }
        return lock.withLock { admission }
    }

    /// The clear the admission makes, as the adapter's supersede does (K2-2 commit 4, plan
    /// §14.1), returned from `admitJoiningSessionInStep`. Each numbering is logged in
    /// `clearsNumbered` with its stream index and position.
    var clearOnAdmission: PlayerID?
    let clearsNumbered = EventLog()
    /// The `recordsSyncStream` flag of each in-step admission.
    let inStepRecords = EventLog()
    private weak var clearFactoryReentryKeeper: LandKeeper<CoreDiffState>?
    /// The next in-step clear's factory re-enters `keeper` when the core numbers it.
    func armClearFactoryReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { clearFactoryReentryKeeper = keeper } }
    func clearDraft(_ player: PlayerID, reentering reentry: LandKeeper<CoreDiffState>? = nil) -> SyncStreamDraft {
        let log = clearsNumbered
        return SyncStreamDraft(.marker { [weak reentry] streamIndex, position in
            if let reentry {
                log.append("re-enter submitSyncStream from the clear's factory")
                reentry.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the factory's re-entry the sentinel refuses
            }
            log.append("clear \(player) at \(streamIndex) seq \(position.sequence) afterPass \(position.afterPass.map(String.init) ?? "-")")
            return ReevaluationRecordedSyncMarker(kind: .clear, playerID: player.rawValue, streamIndex: streamIndex, sequence: position.sequence, afterPass: position.afterPass)
        })
    }
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        inStepRecords.append("\(recordsSyncStream)")
        let admission = admitJoiningSession(playerID: playerID, clientID: clientID, sessionID: sessionID, joinSequence: joinSequence, entryGeneration: entryGeneration)
        guard recordsSyncStream, let player = lock.withLock({ clearOnAdmission }) else { return InStepJoinAdmission(admission) }
        let reentry = lock.withLock { () -> LandKeeper<CoreDiffState>? in defer { clearFactoryReentryKeeper = nil }; return clearFactoryReentryKeeper }
        return InStepJoinAdmission(admission, syncStreamDrafts: [clearDraft(player, reentering: reentry)])
    }
    func refusesStaleJoin(playerID: PlayerID, sessionID: SessionID) -> Bool { trace.append("refusesStaleJoin \(playerID) \(sessionID)"); return false }
    private weak var reportReentryKeeper: LandKeeper<CoreDiffState>?
    /// The next join report re-enters `keeper`: `reportJoinsInTurn`'s `callOut` refuses it and
    /// fails the land in the batch (Review r1 on #969, MF3).
    func armReportReentry(_ keeper: LandKeeper<CoreDiffState>) { lock.withLock { reportReentryKeeper = keeper } }
    func noteJoinInputsConsumed(_ results: [JoinInputResult]) {
        trace.append("noteJoinInputsConsumed \(results)")
        if let keeper = lock.withLock({ () -> LandKeeper<CoreDiffState>? in defer { reportReentryKeeper = nil }; return reportReentryKeeper }) {
            trace.append("re-enter submitSyncStream from the report")
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the report's re-entry the sentinel refuses
        }
    }
    /// Joins wait for a sync while set (K2-2 commit 3b's `requestJoinSyncTurn` cases); the next
    /// sync phase completes them and clears it.
    var joinsAwaiting = false
    /// How many reads of `hasJoinsAwaitingSync` answer `.joinsAwaiting`'s true. Finite by default:
    /// a fake that answers true forever chains join-sync turns that never suspend (#1074).
    var joinsAwaitingReadsLeft = 1
    var hasJoinsAwaitingSync: Bool {
        trace.append("hasJoinsAwaitingSync")
        if let keeper = lock.withLock({ () -> LandKeeper<CoreDiffState>? in
            guard let left = joinsReentryOnRead else { return nil }
            joinsReentryOnRead = left - 1
            guard left == 1 else { return nil }
            defer { joinsReentryKeeper = nil; joinsReentryOnRead = nil }
            return joinsReentryKeeper
        }) {
            trace.append("re-enter submitSyncStream from the joins read")
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the joins read's re-entry the sentinel refuses
        }
        if joinsAwaiting { return true }
        guard followUp == .joinsAwaiting else { return false }
        return lock.withLock {
            let left = joinsAwaitingReadsLeft
            joinsAwaitingReadsLeft = left - 1
            return left > 0
        }
    }
    func waitForWriterDrainForInTurnSync() async {
        trace.append("waitForWriterDrain")
        guard lock.withLock({ drainBlocks }) else { return }
        let log = drainEntered
        let box = CoreDiffDrainWait()
        lock.withLock { drainWait = box }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if box.park(continuation) { log.append("drain entered") }
            }
        } onCancel: {
            box.cancel()
        }
        log.append(Task.isCancelled ? "drain cancelled" : "drain released")
    }

    /// Ends the blocked writer-drain wait as a drained writer would (not a cancel).
    func releaseDrain() { lock.withLock { drainWait }?.cancel() }
    var recordsInTurnSyncFolds: Bool {
        if let keeper = lock.withLock({ () -> LandKeeper<CoreDiffState>? in defer { foldsReentryKeeper = nil }; return foldsReentryKeeper }) {
            trace.append("re-enter submitSyncStream from the fold read")
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the fold read's re-entry the sentinel refuses
        }
        return false
    }
    func noteInTurnSyncFold(_ fold: InTurnSyncFold) { trace.append("noteInTurnSyncFold \(fold)") }
    func noteInTurnJoinSyncTick() { trace.append("noteInTurnJoinSyncTick") }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?) -> InTurnSyncOutput {
        let described = events.map { "#\($0.sequence.map(String.init) ?? "-") \($0.event) to \($0.target)" }
        joinsAwaiting = false
        trace.append("runSyncPhaseInTurn includeSync=\(includeSync) recording=\(recording.map { "\($0)" } ?? "-") events=\(described)")
        if let keeper = lock.withLock({ () -> LandKeeper<CoreDiffState>? in defer { reentryKeeper = nil }; return reentryKeeper }) {
            trace.append("re-enter submitSyncStream")
            keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the synchronous callback the sentinel refuses
        }
        let drafts = lock.withLock { phaseDrafts }
        guard includeSync else { return InTurnSyncOutput(.notRequested, syncStream: drafts) }
        // The follow-up answers for `followUpPhasesLeft` phases, then none (a case that must
        // not chain follow-ups forever, K2-2 commit 3c).
        let followUp: FollowUp = lock.withLock {
            let left = followUpPhasesLeft
            guard left > 0 else { return .none }
            followUpPhasesLeft = left - 1
            return self.followUp
        }
        switch followUp {
        case .deferred: return InTurnSyncOutput(.deferredBackPressure, syncStream: drafts)
        case .keptEvents: return InTurnSyncOutput(.committed(clearDirtyFlags: true), syncStream: drafts, keepsEvents: true)
        case .none, .joinsAwaiting: return InTurnSyncOutput(.committed(clearDirtyFlags: true), syncStream: drafts)
        }
    }
}

/// A blocking writer-drain wait that only a cancel ends (K2-2 commit 3c).
final class CoreDiffDrainWait: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelled = false
    /// Parks `continuation`, or resumes it at once when the cancel came first; true when parked.
    func park(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        let resumeNow = lock.withLock { () -> Bool in
            if cancelled { return true }
            self.continuation = continuation
            return false
        }
        if resumeNow { continuation.resume() }
        return !resumeNow
    }
    func cancel() {
        let parked = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            cancelled = true
            defer { continuation = nil }
            return continuation
        }
        parked?.resume()
    }
}

final class CoreDiffCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

// MARK: - What the two paths are compared on

/// A value as text with every dictionary's and set's entries sorted, at any depth, so two equal
/// values render alike whatever their hash order (Review round 2 on #938).
func coreDiffCanonical(_ value: Any) -> String {
    // Strings quoted and escaped, so a value's text can't read as a separator or as `nil`.
    if let string = value as? String { return string.debugDescription }
    let mirror = Mirror(reflecting: value)
    switch mirror.displayStyle {
    case .dictionary:
        let entries = mirror.children.map { entry -> String in
            let pair = Mirror(reflecting: entry.value).children.map { coreDiffCanonical($0.value) }
            return pair.joined(separator: ": ")
        }
        return "[" + entries.sorted().joined(separator: ", ") + "]"
    case .set:
        return "{" + mirror.children.map { coreDiffCanonical($0.value) }.sorted().joined(separator: ", ") + "}"
    case .collection, .tuple:
        return "(" + mirror.children.map { ($0.label.map { "\($0): " } ?? "") + coreDiffCanonical($0.value) }.joined(separator: ", ") + ")"
    case .optional:
        return mirror.children.first.map { coreDiffCanonical($0.value) } ?? "nil"
    case .struct:
        let fields = mirror.children.map { ($0.label.map { "\($0): " } ?? "") + coreDiffCanonical($0.value) }
        return "\(mirror.subjectType)(" + fields.joined(separator: ", ") + ")"
    case .enum:
        // The case's name, then its payload rendered the same way.
        let name = String(describing: value).prefix { $0 != "(" }
        guard !mirror.children.isEmpty else { return String(name) }
        return name + "(" + mirror.children.map { coreDiffCanonical($0.value) }.joined(separator: ", ") + ")"
    default:
        // A class or a leaf: its own description (the model is plain; a class here is a box).
        return String(describing: value)
    }
}

/// The model's and the side's state the routed flows change, as plain values.
struct CoreDiffDigest: Equatable, Sendable, CustomStringConvertible {
    var log: [String]
    /// player → client, session, generation.
    var players: [String: [String]]
    var nextSequence: Int64
    var lastCommittedTick: Int64
    var reservations: [String: Int]
    var pendingSequences: [Int64]
    var heldResults: Int
    var inFlightWork: Int
    var inputDrainScheduled: Bool
    var actionJobs: Int
    var playerServices: [String: UInt64]
    var violations: [String]
    var holdsDestroyTicket: Bool
    var failure: LandFailure?
    /// Every other model field, by label, as text (Review round 1 on #938: the model as a whole
    /// value), less `statedAsymmetries`.
    var otherModelFields: [String: String]
    var collectedEventSequences: [Int64]
    var failureIDs: [String]
    var isDraining: Bool
    var mailboxFailure: LandFailure?
    var pendingSyncTurnAfterTurn: String

    /// The model fields the two paths set apart by construction, each with its reason; the
    /// fields named in the digest above are compared there.
    static let statedAsymmetries: [String: String] = [
        "hasHeldTransport": "the twin's copy sets it from the twin's own transport (`coreTwinForTesting`)",
        "transportRecordsFolds": "the same",
        // K22-Q6: the core's results ride the record effect, so none is held here between
        // steps (`expectClean` checks it).
        "inputTurnResults": "the core carries a batch's results on its record effect (K2-2 item 15)",
        // K2-2 commit 1b: the core's flows keep their phase in the model; the keeper's path keeps
        // its tasks and continuations instead and leaves these at their start values.
        "drainPhase": "the core's drain phase (plan §13.2); the keeper's drain is its `drainTask`",
        "stopPhase": "the core's stop phase (plan §13.3); the keeper's is `forceShutdownFlight`",
        "stopAwaitsInitialization": "the core's stop before the initialization's end; the keeper's awaits `ensureInitialized`",
        "loopEpoch": "the core's loop epoch (M5); the keeper's loops are its own Tasks",
        "drainRequested": "the core's drain request; the keeper's is its `drainTask`",
    ]
    /// Fields the projections above compare. `players`, `rejoinReservations` and `pendingItems`
    /// are compared whole too, in `otherModelFields` (metadata, guest and device identity,
    /// reservation epochs, the items' kinds and payloads: Review round 2 on #938).
    static let digestedFields: Set<String> = [
        "state", "sequence", "lastCommittedTickId", "debugInFlightWork", "inputDrainScheduled", "actionJobs",
    ]

    /// The fields that differ from `other`, by name, for the failure message.
    func differingFields(from other: CoreDiffDigest) -> [String] {
        var names: [String] = []
        for (mine, theirs) in zip(Mirror(reflecting: self).children, Mirror(reflecting: other).children) where mine.label != "otherModelFields" {
            if coreDiffCanonical(mine.value) != coreDiffCanonical(theirs.value) { names.append(mine.label ?? "?") }
        }
        for key in Set(otherModelFields.keys).union(other.otherModelFields.keys).sorted() where otherModelFields[key] != other.otherModelFields[key] {
            names.append("model.\(key)")
        }
        return names
    }

    var description: String {
        "other model fields \(otherModelFields.count), collected \(collectedEventSequences), failure IDs \(failureIDs), draining \(isDraining), mailbox \(mailboxFailure.map(\.description) ?? "-"), follow-up \(pendingSyncTurnAfterTurn), " +
        "log \(log), players \(players), next sequence \(nextSequence), tick \(lastCommittedTick), reservations \(reservations), pending \(pendingSequences), held \(heldResults), work \(inFlightWork), drain \(inputDrainScheduled), jobs \(actionJobs), services \(playerServices), violations \(violations), destroy ticket \(holdsDestroyTicket), failure \(failure.map(\.description) ?? "-")"
    }

    init(_ read: KeeperDifferentialRead) {
        let model = read.model
        var others: [String: String] = [:]
        for child in Mirror(reflecting: model).children {
            guard let label = child.label, !Self.digestedFields.contains(label), Self.statedAsymmetries[label] == nil else { continue }
            others[label] = coreDiffCanonical(child.value)
        }
        otherModelFields = others
        collectedEventSequences = read.collectedEventSequences
        failureIDs = read.failureIDs
        isDraining = read.isDraining
        mailboxFailure = read.mailboxFailure
        pendingSyncTurnAfterTurn = read.pendingSyncTurnAfterTurn
        log = (model.state as! CoreDiffState).log
        players = model.players.reduce(into: [:]) { out, entry in
            out[entry.key.rawValue] = [entry.value.clientID?.rawValue ?? "-", entry.value.lastSessionID?.rawValue ?? "-", "\(entry.value.generation.rawValue)"]
        }
        nextSequence = model.sequence.next
        lastCommittedTick = model.lastCommittedTickId
        reservations = model.rejoinReservations.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value.count }
        pendingSequences = model.pendingItems.map(\.sequence)
        heldResults = model.inputTurnResults.count
        inFlightWork = model.debugInFlightWork
        inputDrainScheduled = model.inputDrainScheduled
        actionJobs = model.actionJobs.count
        playerServices = read.serviceGenerations.reduce(into: [:]) { $0[$1.key.rawValue] = $1.value }
        violations = read.violations
        holdsDestroyTicket = read.holdsDestroyTicket
        failure = read.failure
    }
}

/// One case's core: a test core built from a keeper of the land (the twin's source), whose
/// sentinel and mailbox the core shares. Named a pair until K2-3, when the actor keeper beside it
/// went (decision B, #135).
struct CoreDiffPair {
    let harness: KeeperCoreHarness
    let landID: String
    /// The twin's source, whose sentinel and mailbox the core shares (nil for a core built by hand).
    var source: LandKeeper<CoreDiffState>? = nil
    /// The core has a transport (a core built by hand with a port): the held-transport check's
    /// fixture.
    var transports = false

    static func make(_ shape: CoreDiffShape, _ name: String, holds: (@Sendable (LandKeeperHoldPoint) async -> Void)? = nil,
                     clock: CoreDiffClock? = nil,
                     initializes: Bool = true, records: Bool = false, autoStartLoops: Bool = false,
                     before: (@Sendable (String) -> Void)? = nil, coreTransport: CoreDiffTraceTransport? = nil,
                     beforeTwin: (@Sendable (LandKeeper<CoreDiffState>) async -> Void)? = nil) async -> CoreDiffPair {
        let landID = "core-diff:\(name):\(UUID().uuidString)"
        // Set before the keeper exists: a gate or failure mark the initialization reads.
        before?(landID)
        let twinSource = LandKeeperTesting.$defersInitialization.withValue(!initializes) {
            LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(),
                                      enableLiveStateHashRecording: records, autoStartLoops: autoStartLoops, landID: landID)
        }
        if let holds {
            // Before the twin copies the source's side.
            await twinSource.installHolds(holds)
        }
        if initializes {
            await twinSource.awaitInitialization()
        }
        // The action tables' mid-step audit (the twin copies the source's flag).
        await twinSource.setActionTableAuditForTesting(true)
        // `initializes` false: the source hasn't initialized; the case runs the core's
        // `.initialize` itself (K2-2 commit 1a).
        // The twin's source, changed before the twin copies it (a case's pending item).
        await beforeTwin?(twinSource)
        let harness = KeeperCoreHarness(await twinSource.coreTwinForTesting(transport: coreTransport, initialized: initializes), clock: clock)
        await harness.start()
        // The destroy-timer cases read the last ticket after a cancel.
        await harness.keepLastDestroyTicket()
        return CoreDiffPair(harness: harness, landID: landID, source: twinSource)
    }

    func digest() async -> CoreDiffDigest {
        CoreDiffDigest(await harness.differentialRead())
    }

    /// The core's side is clean after `step`: it holds a transport exactly when it was given one,
    /// records no folds, holds no input result between steps (K22-Q6), and has no violations, no
    /// waits left, an empty barrier and no deferred input sent to the machine. These were the
    /// core's half of the comparison until K2-3 (`expectSame`).
    func expectClean(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        let read = await harness.differentialRead()
        let model = read.model
        #expect(model.hasHeldTransport == transports, "\(step): held transport", sourceLocation: sourceLocation)
        #expect(!model.transportRecordsFolds, "\(step): no fold recording", sourceLocation: sourceLocation)
        #expect(model.inputTurnResults.isEmpty, "\(step): results left: \(model.inputTurnResults.keys.sorted())", sourceLocation: sourceLocation)
        #expect(read.violations.isEmpty, "\(step): \(read.violations)", sourceLocation: sourceLocation)
        #expect(read.coreWaitsLeft == 0, "\(step): core waits left", sourceLocation: sourceLocation)
        let barrier = await harness.barrierTables()
        #expect(barrier.waiters == 0 && barrier.cancelled == 0, "\(step): the core's barrier holds \(barrier.waiters) waiters, \(barrier.cancelled) cancel flags", sourceLocation: sourceLocation)
        let counters = await harness.gateCounterMismatchForTesting()
        #expect(counters == nil, "\(step): \(counters ?? "")", sourceLocation: sourceLocation)
        let deferredNames = await harness.inputsSeen.filter { KeeperInputRoute(rawValue: $0).flatMap { KeeperInputRoutes.deferred[$0] } != nil }
        #expect(deferredNames.isEmpty, "\(step): deferred inputs sent: \(deferredNames)", sourceLocation: sourceLocation)
    }

    /// A kick happened: p1's entry is c2's, with a new generation.
    func expectKicked(sourceLocation: SourceLocation = #_sourceLocation) async {
        let core = await digest()
        #expect(core.players["p1"]?.first == "c2", "the second login holds the entry: \(core.players)", sourceLocation: sourceLocation)
        #expect(core.players["p1"]?.last != "1", "a new generation: \(core.players)", sourceLocation: sourceLocation)
    }
}

// MARK: - The calls

private func session(_ player: String) -> PlayerSession { PlayerSession(playerID: player, isVerified: true) }

/// Whether `task` ends within `seconds`, so a task that never ends fails an expectation instead
/// of hanging the suite.
/// Whether `signal` yields within `seconds`. Both children end on cancellation (a stream's
/// iteration and the sleep do), so the group never waits on uncancellable work. The sleep is
/// only the bound: it orders nothing, and on correct code the signal comes first however slow
/// the scheduler is. A false means the awaited event never happened, so the case's recovery
/// (advancing its clock) runs before it joins the work it was waiting on.
private func firstSignal(_ signal: AsyncStream<Void>, withinSeconds seconds: Int) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask { for await _ in signal { return true }; return false }
        group.addTask { try? await safeTaskSleep(for: .seconds(seconds)); return false }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}

private func boundedEnd(_ task: Task<Void, Never>, seconds: Int) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask { await task.value; return true }
        group.addTask { try? await safeTaskSleep(for: .seconds(seconds)); return false }
        let first = await group.next() ?? false
        // Cancelling the waiter doesn't cancel the unstructured task it waits on, so a timeout
        // cancels the task itself, or the group would wait for it (Review round 3 on #938).
        if !first { task.cancel() }
        group.cancelAll()
        return first
    }
}
private func caller(_ player: String, _ client: String) -> KeeperCaller {
    KeeperCaller(playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client), ticket: .unfenced)
}

/// A join's result on either path, as a comparable value: the decision and admission, or the
/// error's description.
private enum CoreDiffJoinResult: Equatable {
    case joined(allowed: Bool, admitted: Bool)
    case failed(String)
}

/// Runs `step`, a step that fails the land, with the teardown the failure starts held, then
/// `read` while it is held, then releases it. Unheld, the harness's `.failureTeardown` task
/// drives `.drainStart`, and `.drainFinished` can store the released stand-in (or the drain
/// change other state) before the read (Review r2 on #990, MF).
private func readHoldingFailureTeardown<R>(
    _ pair: CoreDiffPair,
    step: () async -> Void,
    read: () async throws -> R
) async rethrows -> R {
    let hold = WatermarkGate()
    pair.harness.armedFailureTeardownGate.arm(hold)
    defer { hold.release() }
    await step()
    // No wait for the teardown's entry: armed, the hold stops it whether or not it entered, and
    // a land that didn't fail (a mutant) then fails on the read's values, not at the hang bound.
    return try await read()
}

/// The core's join, through the facade's entry (K2-2 commit 4d-2).
private func coreJoin(_ pair: CoreDiffPair, _ player: String, _ client: String, admitThroughTransport: Bool = false) async -> CoreDiffJoinResult {
    do {
        let outcome = try await pair.harness.joinReportingAdmission(
            session: session(player), clientID: ClientID(client), sessionID: SessionID(client), services: LandServices(), admitThroughTransport: admitThroughTransport
        )
        if case .allow = outcome.decision { return .joined(allowed: true, admitted: outcome.admitted) }
        return .joined(allowed: false, admitted: outcome.admitted)
    } catch {
        return .failed(String(describing: error))
    }
}

/// The core's leave, through the facade's entry (K2-2 commit 4d-2).
private func coreLeave(_ pair: CoreDiffPair, _ player: String, _ client: String) async -> String {
    do {
        try await pair.harness.leave(playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client))
        return "done"
    } catch {
        return String(describing: error)
    }
}

/// A live keeper (#700 K2-2 4d-5 step 4), which runs on the core, on its own land ID, so the
/// gates armed for it don't reach the test core's land. Its own entries answer through its core.
struct LiveCoreKeeper {
    let keeper: LandKeeper<CoreDiffState>
    let landID: String

    static func make(_ shape: CoreDiffShape, _ name: String) async -> LiveCoreKeeper {
        let landID = "core-diff:\(name):live-core:\(UUID().uuidString)"
        let keeper = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await keeper.awaitInitialization()
        return LiveCoreKeeper(keeper: keeper, landID: landID)
    }

    /// The core's model and side, read through the keeper's core.
    func read() async -> KeeperDifferentialRead {
        guard let core = keeper.liveTurns else { preconditionFailure("LiveCoreKeeper: built on the core") }
        return await core.differentialRead()
    }

    /// A join through the keeper's own entry, under a resolver deadline (production's default)
    /// and its own metrics, as `keeperJoinTask`.
    func joinTask(_ player: String, _ client: String) -> Task<KeeperJoinOutcome, any Error> {
        let keeper = keeper
        return ResolverDeadline.$metricsForTesting.withValue(ResolverDeadlineMetrics()) {
            ResolverDeadline.$overrideForTesting.withValue(.seconds(120)) {
                Task { try await keeper.joinReportingAdmission(session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID(client), sessionID: SessionID(client), services: LandServices(), admitThroughTransport: false) }
            }
        }
    }
}

private func envelope(_ action: CoreDiffAction) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: CoreDiffAction.self), payload: AnyCodable(action))
}

/// An action's result on either path: the response's value, `.pending`, or the error's value.
private enum CoreDiffActionResult: Equatable {
    case completed(Int?)
    case pending
    case failed(CoreDiffError?, String)

    init(_ result: Result<ActionSubmission, any Error>) {
        switch result {
        case let .success(.completed(outcome)):
            if case let .response(response) = outcome { self = .completed((response as? CoreDiffAck)?.n) } else { self = .completed(nil) }
        case .success(.pending):
            self = .pending
        case let .failure(error):
            self = .failed(error as? CoreDiffError, String(describing: type(of: error)))
        }
    }
}

/// The core's action, through the facade's entry (K2-2 commit 4d-3): a tickless land's call,
/// or a tick land's query, as the facade routes it.
private func coreAction(_ pair: CoreDiffPair, _ action: CoreDiffAction, _ player: String, _ client: String) async -> CoreDiffActionResult {
    let result = await Result { try await pair.harness.submitAction(envelope(action), playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client), ticket: .unfenced) }
    return CoreDiffActionResult(result)
}

private func coreTicklessAction(_ pair: CoreDiffPair, _ action: CoreDiffAction, _ player: String, _ client: String) async -> CoreDiffActionResult {
    await coreAction(pair, action, player, client)
}

private func coreTickAction(_ pair: CoreDiffPair, _ action: CoreDiffAction, _ player: String, _ client: String) async -> CoreDiffActionResult {
    await coreAction(pair, action, player, client)
}

// MARK: - Action jobs (K2-2 plan, commit 0)

private func jobEnvelope(_ action: CoreDiffJobAction) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: CoreDiffJobAction.self), payload: AnyCodable(action))
}

/// A job's outcome on either path, as text both can match.
/// An intake's answer, exactly: `.pending` keeps its sequence (Review on #966).
private func describeSubmission(_ result: Result<ActionSubmission, any Error>) -> String {
    switch result {
    case let .success(.pending(sequence)): "pending \(sequence)"
    case let .success(.completed(outcome)): "completed \(describeJob(.success(outcome)))"
    case let .failure(error): describeJob(.failure(error))
    }
}

private func describeJob(_ result: Result<InputOutcome, any Error>) -> String {
    switch result {
    case let .success(.response(response)): "ack \((response as? CoreDiffAck)?.n ?? -1)"
    case .success(.none): "none"
    case let .failure(error as CoreDiffError): "error \(error.token)"
    case .failure(is CancellationError): "cancelled"
    case let .failure(error): "\(type(of: error)): \(String(describing: error))"
    }
}

/// Through the facade's entry (4d-3), which routes a tick land's intake to the query.
private func coreJobIntake(_ pair: CoreDiffPair, _ action: CoreDiffJobAction, tick: Bool) async -> Int64? {
    let submission = await Result { try await pair.harness.submitAction(jobEnvelope(action), playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), ticket: .unfenced) }
    guard case let .pending(sequence)? = try? submission.get() else { Issue.record("core: not pending: \(submission)"); return nil }
    return sequence
}

/// Through the facade's entry (4d-3): the job's own failure reads as on the keeper.
private func coreJobResult(_ pair: CoreDiffPair, _ sequence: Int64) async -> String {
    describeJob(await Result { try await pair.harness.awaitActionResult(sequence: sequence) })
}

private func coreEvent(_ pair: CoreDiffPair, _ event: CoreDiffEvent, _ player: String, _ client: String) async -> String {
    do {
        try await pair.harness.handleClientEvent(AnyClientEvent(event), playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(client), ticket: .unfenced)
        return "done"
    } catch let error as CoreDiffError {
        return "error \(error.token)"
    } catch {
        return String(describing: error)
    }
}

// MARK: - The cases

private let shapes: [CoreDiffShape] = [
    CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false),
    CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: true),
    CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false),
    CoreDiffShape(tick: true, joinResolvers: true, leaveResolver: true),
]

@Suite("The keeper's routed flows on a test core (#700 K2-1)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCoreDifferentialTests {
    @Test("A join and a leave", arguments: shapes)
    func joinThenLeave(shape: CoreDiffShape) async {
        let pair = await CoreDiffPair.make(shape, "join-leave")
        let joined = await coreJoin(pair, "p1", "c1")
        #expect(joined == .joined(allowed: true, admitted: false), "\(joined)")
        await pair.expectClean("after the join")
        let left = await coreLeave(pair, "p1", "c1")
        #expect(left == "done", "\(left)")
        await pair.expectClean("after the leave")
    }

    @Test("A duplicate login kicks the old session, then joins", arguments: shapes)
    func kickThenJoin(shape: CoreDiffShape) async {
        let pair = await CoreDiffPair.make(shape, "kick")
        _ = await coreJoin(pair, "p1", "c1")
        let again: CoreDiffJoinResult
        if shape.tick {
            // The kicking join waits for the kick's OnLeave to apply (#1097 step 6): it parks
            // behind the leave once that input is appended, and the tick that applies it lets
            // the join go on.
            let (waits, probe) = probeEvents("join-awaits-leave")
            await pair.harness.setProbe(probe)
            let joining = Task { await coreJoin(pair, "p1", "c2") }
            guard await firstWithinHangBound(waits) else { Issue.record("the kicking join never waited for the kick's leave"); return }
            await pair.harness.setProbe(nil)
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
            guard let joined = await valueWithinHangBound(joining) else { Issue.record("the kicking join never returned"); return }
            again = joined
        } else {
            again = await coreJoin(pair, "p1", "c2")
        }
        #expect(again == .joined(allowed: true, admitted: false), "\(again)")
        await pair.expectClean("after the kick and the join")
        await pair.expectKicked()
    }

    @Test("A rejoin while the player's leave is in its OnLeave resolvers waits in the barrier for the leave's end, then joins (#943; #953, the barrier's first adopter)", arguments: [false, true])
    func rejoinWaitsForTheLeaveInFlight(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: true), "rejoin-waits")
        _ = await coreJoin(pair, "p1", "c1")
        // The leave held in its resolver, the rejoin parked behind it.
        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffLeaveGates.arm(pair.landID, coreGate)
        let coreLeft = Task { await coreLeave(pair, "p1", "c1") }
        guard await coreGate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let coreJoined = Task { await coreJoin(pair, "p1", "c2") }
        guard await firstWithinHangBound(waits) else { Issue.record("the core's rejoin never waited in the barrier"); return }
        await pair.harness.setProbe(nil)
        let held = await pair.harness.differentialRead().model
        #expect(held.leavesInFlight[PlayerID("p1")] != nil && held.players[PlayerID("p1")] == nil, "the leave is in flight, the rejoin not inserted")

        coreGate.release()
        guard await pair.harness.waitForInputs(named: "leaveStepped", count: 1) else { return }
        // The leave's end is its input's apply (#1097 step 6): on a tick land, the tick's step.
        if tick { await pair.harness.drive(.tickDue(fold: nil, foldStart: nil)) }
        // The leave's end releases the rejoin in that step (b1, b8 fail here, not at the bound).
        #expect(await pair.harness.barrierTables().waiters == 0, "the leave's end released no waiting rejoin")
        guard let cl = await valueWithinHangBound(coreLeft), let cj = await valueWithinHangBound(coreJoined) else {
            Issue.record("the leave or the rejoin never returned"); return
        }
        #expect(cl == "done", "core \(cl)")
        #expect(cj == .joined(allowed: true, admitted: false), "core \(cj)")
        await pair.expectClean("after the leave and the rejoin")
    }

    @Test("The join's cancel contract (MF2 on #1004), before the insert: a join cancelled while its CanJoin resolver runs is void. The caller gets CancellationError, no player is inserted, no OnJoin is appended or applied, and its arrival token ends")
    func joinCancelledDuringCanJoinIsVoid() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-canjoin")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffJoinGates.arm(pair.landID, gate)
        let steps = await pair.harness.steppedCount("joinStepped")
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        }
        guard await gate.waitUntilEntered("the core's CanJoin resolver") else { return }
        let canJoinCalls = CoreDiffCanJoinCalls.count(pair.landID)
        joined.cancel()
        gate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled join never ended"); return }
        #expect({ if case let .failure(error) = answer { return error is CancellationError } else { return false } }(), "the cancelled join: \(answer)")
        // The CanJoin resolver's completion step decides: void, or the insert in that same step.
        guard await pair.harness.waitForInputs(named: "joinStepped", count: steps + 1) else { return }
        let after = await pair.harness.differentialRead().model
        #expect(after.players[PlayerID("p1")] == nil, "a join cancelled before the insert inserted its player: \(after.players.keys)")
        #expect(after.pendingItems.isEmpty && !after.diffState.log.contains("join:p1"), "a voided join left an OnJoin: pending \(after.pendingItems.count), log \(after.diffState.log)")
        #expect(after.latestJoinArrivals.isEmpty, "the voided join's token outlived it: \(after.latestJoinArrivals)")
        // Voided before J2: CanJoin's handler never ran (Review r8 on #1004, m5a).
        #expect(CoreDiffCanJoinCalls.count(pair.landID) == canJoinCalls, "J2 ran for a cancelled caller: CanJoin called \(CoreDiffCanJoinCalls.count(pair.landID) - canJoinCalls) time(s)")
    }

    @Test("The join's cancel contract (MF2 on #1004), before the insert: a rejoin cancelled while it waits in the barrier for its player's leave is void. The caller gets CancellationError, and once the leave ends no player is inserted and no OnJoin is applied")
    func rejoinCancelledInTheBarrierIsVoid() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "mf2-barrier")
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        }
        guard await firstWithinHangBound(waits) else { Issue.record("the rejoin never waited in the barrier"); return }
        await pair.harness.setProbe(nil)
        joined.cancel()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled rejoin never ended"); return }
        #expect({ if case let .failure(error) = answer { return error is CancellationError } else { return false } }(), "the cancelled rejoin: \(answer)")
        gate.release()
        guard await valueWithinHangBound(left) != nil else { Issue.record("the leave never returned"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.players[PlayerID("p1")] == nil, "a rejoin cancelled before the insert inserted its player: \(after.players.keys)")
        #expect(after.diffState.log.filter { $0 == "join:p1" }.count == 1, "a voided rejoin applied an OnJoin: \(after.diffState.log)")
    }

    @Test("The join's cancel contract (MF2 on #1004), after the insert: a join cancelled while its OnJoin resolver runs completes. The caller gets the real result, the player stays, and OnJoin is applied")
    func joinCancelledDuringOnJoinCompletes() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-onjoin")
        let canJoinGate = WatermarkGate(), onJoinGate = WatermarkGate()
        defer { canJoinGate.release(); onJoinGate.release() }
        CoreDiffJoinGates.arm(pair.landID, canJoinGate)
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        }
        guard await canJoinGate.waitUntilEntered("the core's CanJoin resolver") else { return }
        // Armed before the release, so OnJoin's resolver (the next join resolver) takes it.
        CoreDiffJoinGates.arm(pair.landID, onJoinGate)
        canJoinGate.release()
        guard await onJoinGate.waitUntilEntered("the core's OnJoin resolver") else { return }
        let inserted = await pair.harness.differentialRead().model.players[PlayerID("p1")] != nil
        #expect(inserted, "the OnJoin resolver runs after the insert")
        let wakes = await pair.harness.steppedCount("joinCallerCancelled")
        joined.cancel()
        // The cancel is taken (its wake stepped, and any core cancel hop ran) before OnJoin's
        // resolver ends (Codex on #1004 and Review r11: m5e).
        guard await pair.harness.waitForInputs(named: "joinCallerCancelled", count: wakes + 1) else { return }
        guard await pair.harness.waitForNoCancelFlags() else { return }
        onJoinGate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the join never ended"); return }
        guard case let .success(outcome) = answer, case .allow = outcome.decision else { Issue.record("a join cancelled after the insert didn't complete: \(answer)"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.players[PlayerID("p1")] != nil, "the completed join's player is gone: \(after.players.keys)")
        #expect(after.diffState.log.contains("join:p1"), "the completed join's OnJoin wasn't applied: \(after.diffState.log)")
    }

    private func coreJoinTask(_ pair: CoreDiffPair, _ player: String, _ client: String) -> Task<KeeperJoinOutcome, any Error> {
        Task { try await pair.harness.joinReportingAdmission(session: session(player), clientID: ClientID(client), sessionID: SessionID(client), services: LandServices(), admitThroughTransport: false) }
    }

    private func isCancellation(_ answer: Result<KeeperJoinOutcome, any Error>) -> Bool {
        if case let .failure(error) = answer { return error is CancellationError }
        return false
    }

    @Test("MF2 (b): a join cancelled after CanJoin's resolvers, before J2b inserts, is void: J2 and J2b run in the CanJoin resolvers' completion step, whose flag check voids it, on the test core and on a live keeper (4d-5)")
    func joinCancelledBeforeJ2bIsVoid() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-div-b")
        // The point after J2, before J2b, is the CanJoin resolvers' completion step, which reads
        // the flag.
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffJoinGates.arm(pair.landID, gate)
        let coreJoin = coreJoinTask(pair, "p1", "c1")
        guard await gate.waitUntilEntered("the core's CanJoin resolver") else { return }
        coreJoin.cancel()
        gate.release()
        guard let coreAnswer = await resultWithinHangBound(coreJoin) else { Issue.record("the core's join never ended"); return }
        let coreModel = await pair.harness.differentialRead().model
        #expect(isCancellation(coreAnswer) && coreModel.players[PlayerID("p1")] == nil, "the core voids it: \(coreAnswer), players \(coreModel.players.keys)")
        // A live keeper, which runs on the core (4d-5), answers as the test core.
        let live = await LiveCoreKeeper.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-div-b")
        let liveGate = WatermarkGate()
        defer { liveGate.release() }
        CoreDiffJoinGates.arm(live.landID, liveGate)
        let liveJoin = live.joinTask("p1", "c1")
        guard await liveGate.waitUntilEntered("the live keeper's CanJoin resolver") else { return }
        liveJoin.cancel()
        liveGate.release()
        guard let liveAnswer = await resultWithinHangBound(liveJoin) else { Issue.record("the live keeper's join never ended"); return }
        let liveModel = await live.read().model
        #expect(isCancellation(liveAnswer) && liveModel.players[PlayerID("p1")] == nil, "the live keeper on the core voids it: \(liveAnswer), players \(liveModel.players.keys)")
    }

    @Test("MF2 (c): a join cancelled while its kick's OnLeave resolver runs is void, and the kicked entry's OnLeave is applied, on the test core and on a live keeper (4d-5)")
    func joinCancelledDuringTheKickAppliesItsLeave() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "mf2-div-c")
        let coreJoined = await coreJoin(pair, "p1", "c1")
        guard coreJoined == .joined(allowed: true, admitted: false) else { Issue.record("set-up join: \(coreJoined)"); return }
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let joined = coreJoinTask(pair, "p1", "c2")
        guard await gate.waitUntilEntered("the core's kick OnLeave resolver") else { return }
        joined.cancel()
        gate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the core's join never ended"); return }
        let core = await pair.harness.differentialRead().model
        #expect(isCancellation(answer), "void: \(answer)")
        #expect(core.players[PlayerID("p1")] == nil, "no insert: core \(core.players.keys)")
        #expect(core.diffState.log.contains("leave:p1"), "the core applies the kick's OnLeave: \(core.diffState.log)")
        // A live keeper, which runs on the core (4d-5), answers as the test core.
        let live = await LiveCoreKeeper.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "mf2-div-c")
        guard (try? await live.joinTask("p1", "c1").value) != nil, await live.read().model.players[PlayerID("p1")] != nil else { Issue.record("the live keeper's set-up join"); return }
        let liveGate = WatermarkGate()
        defer { liveGate.release() }
        CoreDiffLeaveGates.arm(live.landID, liveGate)
        let liveJoin = live.joinTask("p1", "c2")
        guard await liveGate.waitUntilEntered("the live keeper's kick OnLeave resolver") else { return }
        liveJoin.cancel()
        if KeeperJoinPath.current == .flow {
            // The join flow answers a cancel during its takeover wait at once (#954 5c): the
            // kick's leave goes on without it. Held here, its OnLeave hasn't applied yet; the
            // release lets it apply, and the read waits for the keeper's work to end.
            guard let liveAnswer = await resultWithinHangBound(liveJoin) else { Issue.record("the live keeper's join never ended"); return }
            let during = await live.read().model
            #expect(isCancellation(liveAnswer) && during.players[PlayerID("p1")] == nil, "the live keeper voids it: \(liveAnswer), players \(during.players.keys)")
            #expect(!during.diffState.log.contains("leave:p1"), "control: the kick's OnLeave resolver is still held: \(during.diffState.log)")
            liveGate.release()
            // Settled, not only idle of effects: on a tickless land the resolver's end appends
            // the OnLeave input, and a drain in a later step applies it (the in-flight-work wait
            // alone returned between the two under load).
            let arrived = await live.keeper.testPort.standing().joinsArrived
            #expect(await live.keeper.testPort.settle(joinsBegun: arrived, within: testHangBound) == .settled, "the kick's leave never ended")
            let after = await live.read().model
            #expect(after.diffState.log.contains("leave:p1"), "the live keeper on the core applies the kick's OnLeave: \(after.diffState.log)")
            #expect(after.players[PlayerID("p1")] == nil)
            return
        }
        liveGate.release()
        guard let liveAnswer = await resultWithinHangBound(liveJoin) else { Issue.record("the live keeper's join never ended"); return }
        let liveModel = await live.read().model
        #expect(isCancellation(liveAnswer) && liveModel.players[PlayerID("p1")] == nil, "the live keeper voids it: \(liveAnswer), players \(liveModel.players.keys)")
        #expect(liveModel.diffState.log.contains("leave:p1"), "the live keeper on the core applies the kick's OnLeave: \(liveModel.diffState.log)")
    }

    @Test("MF2 (e): a join cancelled while its OnJoin resolver runs (after the insert) completes with the real result, on the test core and on a live keeper (4d-5) under a resolver deadline, as by default")
    func joinCancelledDuringOnJoinCompletesOnALiveKeeper() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-div-e")
        let canJoinGate = WatermarkGate(), onJoinGate = WatermarkGate()
        defer { canJoinGate.release(); onJoinGate.release() }
        CoreDiffJoinGates.arm(pair.landID, canJoinGate)
        let joined = coreJoinTask(pair, "p1", "c1")
        guard await canJoinGate.waitUntilEntered("the core's CanJoin resolver") else { return }
        CoreDiffJoinGates.arm(pair.landID, onJoinGate)
        canJoinGate.release()
        guard await onJoinGate.waitUntilEntered("the core's OnJoin resolver") else { return }
        let wakes = await pair.harness.steppedCount("joinCallerCancelled")
        joined.cancel()
        // The core's cancel is taken (its wake stepped) before OnJoin's resolver ends (m5e).
        guard await pair.harness.waitForInputs(named: "joinCallerCancelled", count: wakes + 1) else { return }
        guard await pair.harness.waitForNoCancelFlags() else { return }
        onJoinGate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the core's join never ended"); return }
        let core = await pair.harness.differentialRead().model
        #expect((try? answer.get()) != nil && core.players[PlayerID("p1")] != nil && core.diffState.log.contains("join:p1"),
                "the core completes: \(answer), players \(core.players.keys), log \(core.diffState.log)")
        // A live keeper, which runs on the core (4d-5), answers as the test core. Its core has no
        // test hooks, so the case can't wait for the cancel's wake to step; the join completes
        // whether the wake steps before OnJoin's resolver ends or after.
        // Drive path only, until F2 deletes it: on the join flow (#954 5c) CanJoin's and OnJoin's
        // resolvers run as one merged run before the commit, so a cancel during OnJoin's resolver
        // is a cancel before the commit and answers CancellationError; nothing waits after the
        // commit point. KeeperJoinFlowTests' "A join cancelled while its resolvers run:
        // CancellationError, nobody inserted, no row left" covers the flow's side.
        guard KeeperJoinPath.current == .drive else { return }
        let live = await LiveCoreKeeper.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-div-e")
        let liveCanJoinGate = WatermarkGate(), liveOnJoinGate = WatermarkGate()
        defer { liveCanJoinGate.release(); liveOnJoinGate.release() }
        CoreDiffJoinGates.arm(live.landID, liveCanJoinGate)
        let liveJoin = live.joinTask("p1", "c1")
        guard await liveCanJoinGate.waitUntilEntered("the live keeper's CanJoin resolver") else { return }
        CoreDiffJoinGates.arm(live.landID, liveOnJoinGate)
        liveCanJoinGate.release()
        guard await liveOnJoinGate.waitUntilEntered("the live keeper's OnJoin resolver") else { return }
        liveJoin.cancel()
        liveOnJoinGate.release()
        guard let liveAnswer = await resultWithinHangBound(liveJoin) else { Issue.record("the live keeper's join never ended"); return }
        let liveModel = await live.read().model
        #expect((try? liveAnswer.get()) != nil && liveModel.players[PlayerID("p1")] != nil && liveModel.diffState.log.contains("join:p1"),
                "the live keeper on the core completes: \(liveAnswer), players \(liveModel.players.keys), log \(liveModel.diffState.log)")
    }

    @Test("The join's cancel contract, before the insert: a cancel wins over a CanJoin resolver's error. A join cancelled while its CanJoin resolver runs, whose resolver then throws, answers CancellationError (Codex on #1004, C2)")
    func joinCancelledThenCanJoinResolverThrowsIsCancelled() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "c2-canjoin-throws")
        defer { CoreDiffJoinFailures.set(pair.landID, failing: false) }
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffJoinGates.arm(pair.landID, gate)
        let joined = coreJoinTask(pair, "p1", "c1")
        guard await gate.waitUntilEntered("the core's CanJoin resolver") else { return }
        let wakes = await pair.harness.steppedCount("joinCallerCancelled")
        joined.cancel()
        guard await pair.harness.waitForInputs(named: "joinCallerCancelled", count: wakes + 1) else { return }
        CoreDiffJoinFailures.set(pair.landID, failing: true)
        gate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled join never ended"); return }
        #expect(isCancellation(answer), "a cancelled join whose CanJoin resolver threw: \(answer)")
        let after = await pair.harness.differentialRead().model
        #expect(after.players.isEmpty && after.latestJoinArrivals.isEmpty, "players \(after.players.keys), tokens \(after.latestJoinArrivals)")
    }

    @Test("The join's cancel contract, before the insert: a cancel wins over the kick's error. A join cancelled while its kick's OnLeave resolver runs, whose resolver then throws, answers CancellationError (Codex on #1004, C2)")
    func joinCancelledThenKickResolverThrowsIsCancelled() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "c2-kick-throws")
        defer { CoreDiffLeaveFailures.set(pair.landID, failing: false) }
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let joined = coreJoinTask(pair, "p1", "c2")
        guard await gate.waitUntilEntered("the core's kick OnLeave resolver") else { return }
        let wakes = await pair.harness.steppedCount("joinCallerCancelled")
        joined.cancel()
        guard await pair.harness.waitForInputs(named: "joinCallerCancelled", count: wakes + 1) else { return }
        CoreDiffLeaveFailures.set(pair.landID, failing: true)
        gate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled join never ended"); return }
        #expect(isCancellation(answer), "a cancelled join whose kick's OnLeave resolver threw: \(answer)")
        let after = await pair.harness.differentialRead().model
        #expect(after.players[PlayerID("p1")] == nil && after.latestJoinArrivals.isEmpty, "players \(after.players.keys), tokens \(after.latestJoinArrivals)")
    }

    @Test("The join's cancel contract, the barrier's release: a facade rejoin whose caller is cancelled inside the step that ends the player's leave is released with only its flag set (the core ignores the caller's cancel, and the wake hasn't stepped), so the release voids it (Codex on #1004: the release's flag read, m6d)")
    func facadeRejoinCancelledAsTheLeaveEndsIsVoid() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "release-flag")
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let joined = coreJoinTask(pair, "p1", "c2")
        guard await firstWithinHangBound(waits) else { Issue.record("the rejoin never waited in the barrier"); return }
        let cancel = CoreDiffCancelOnProbe()
        cancel.arm("leave-ended", joined)
        await pair.harness.setProbe(cancel.probe)
        let wakes = await pair.harness.steppedCount("joinCallerCancelled")
        gate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the rejoin never ended"); return }
        await pair.harness.setProbe(nil)
        #expect(cancel.fired, "the leave's end never fired its probe")
        #expect(isCancellation(answer), "a facade rejoin cancelled as the leave ends: \(answer)")
        guard await valueWithinHangBound(left) != nil else { Issue.record("the leave never returned"); return }
        // The release, not the wake, voided it: the wake steps after and finds nothing parked.
        guard await pair.harness.waitForInputs(named: "joinCallerCancelled", count: wakes + 1) else { return }
        let after = await pair.harness.differentialRead().model
        #expect(after.players.isEmpty && after.latestJoinArrivals.isEmpty, "players \(after.players.keys), tokens \(after.latestJoinArrivals)")
        #expect(after.diffState.log.filter { $0 == "join:p1" }.count == 1, "the voided rejoin applied an OnJoin: \(after.diffState.log)")
    }

    @Test("The join's cancel contract (MF2 on #1004), before the insert: a join cancelled while it waits for the initialization is void at its .join step (its flag set before the call steps): CancellationError, no CanJoin resolver or handler, no insert (Review r8, should 3; r9)")
    func joinCancelledBeforeItStepsIsVoid() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: false), "mf2-queued", initializes: false)
        let joined = coreJoinTask(pair, "p1", "c1")
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        joined.cancel()
        await pair.harness.drive(.initialize)
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled join never ended"); return }
        #expect(isCancellation(answer), "the join cancelled before it stepped: \(answer)")
        let after = await pair.harness.differentialRead().model
        #expect(after.players.isEmpty && after.latestJoinArrivals.isEmpty, "players \(after.players.keys), tokens \(after.latestJoinArrivals)")
        #expect(CoreDiffCanJoinCalls.count(pair.landID) == 0, "CanJoin ran for a join cancelled before its step")
        // Voided at the `.join` step, before J1: no CanJoin resolver started. Without that check
        // the resolver's completion step would void it with the same answer (Review r9, m6b).
        #expect(CoreDiffJoinResolverRuns.count(pair.landID) == 0, "a CanJoin resolver ran for a join cancelled before its step: \(CoreDiffJoinResolverRuns.count(pair.landID))")
    }

    @Test("The join's cancel contract (MF2 on #1004): .joinCallerCancelled voids only the cancelled caller's parked join; another join parked on another player's leave waits again and completes once that leave ends (Review r8, should 3: the re-park arm)")
    func joinCallerCancelledReparksTheOthers() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "mf2-repark")
        _ = await coreJoin(pair, "p1", "c1")
        _ = await coreJoin(pair, "p2", "c2")
        let gate1 = WatermarkGate(), gate2 = WatermarkGate()
        defer { gate1.release(); gate2.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate1)
        let left1 = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate1.waitUntilEntered("p1's OnLeave resolver") else { return }
        CoreDiffLeaveGates.arm(pair.landID, gate2)
        let left2 = Task { await coreLeave(pair, "p2", "c2") }
        guard await gate2.waitUntilEntered("p2's OnLeave resolver") else { return }
        let (waits1, probe1) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe1)
        let rejoin1 = coreJoinTask(pair, "p1", "c3")
        guard await firstWithinHangBound(waits1) else { Issue.record("p1's rejoin never parked"); return }
        let (waits2, probe2) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe2)
        let rejoin2 = coreJoinTask(pair, "p2", "c4")
        guard await firstWithinHangBound(waits2) else { Issue.record("p2's rejoin never parked"); return }
        await pair.harness.setProbe(nil)
        rejoin1.cancel()
        guard let answer1 = await resultWithinHangBound(rejoin1) else { Issue.record("the cancelled rejoin never ended"); return }
        #expect(isCancellation(answer1), "the cancelled rejoin: \(answer1)")
        let parked = await pair.harness.barrierTables()
        #expect(parked.waiters == 1, "the other rejoin isn't parked again: \(parked)")
        gate1.release(); gate2.release()
        guard await valueWithinHangBound(left1) != nil, await valueWithinHangBound(left2) != nil else { Issue.record("a leave never returned"); return }
        guard let answer2 = await resultWithinHangBound(rejoin2) else { Issue.record("the re-parked rejoin never ended"); return }
        guard case let .success(outcome) = answer2, case .allow = outcome.decision else { Issue.record("the re-parked rejoin: \(answer2)"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.players[PlayerID("p1")] == nil && after.players[PlayerID("p2")] != nil, "players \(after.players.keys)")
    }

    @Test("W6 on the core: a rejoin cancelled while it waits in the barrier for the player's leave is withdrawn with CancellationError, and its reservation and arrival token end; the leave then ends and resumes nobody (#943, #953)")
    func rejoinCancelledWhileItWaits() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "rejoin-cancel")
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        // Through the facade's join (K2-2 commit 4d-2): its caller's cancel withdraws the call.
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        }
        guard await firstWithinHangBound(waits) else { Issue.record("the core's rejoin never waited in the barrier"); return }
        await pair.harness.setProbe(nil)
        #expect(await pair.harness.differentialRead().model.rejoinReservations[PlayerID("p1")]?.isEmpty == false, "the waiting rejoin holds its reservation")

        joined.cancel()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled rejoin never ended"); return }
        guard case let .failure(error) = answer, error is CancellationError else { Issue.record("the cancelled rejoin: \(answer)"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.latestJoinArrivals.isEmpty, "the rejoin's token outlived its join: \(after.latestJoinArrivals)")
        #expect(after.rejoinReservations[PlayerID("p1")]?.isEmpty ?? true, "the rejoin's reservation outlived its join: \(after.rejoinReservations)")

        gate.release()
        guard let leave = await valueWithinHangBound(left) else { Issue.record("the leave never returned"); return }
        #expect(leave == "done")
        let done = await pair.harness.differentialRead().model
        #expect(done.players.isEmpty && done.leavesInFlight.isEmpty, "the leave resumed nobody: players \(done.players.keys), in flight \(done.leavesInFlight)")
    }

    @Test("A stop while a rejoin waits for the player's leave in flight: the drain's start ends the leave's window and the rejoin gets landShuttingDown (#943, W6d)")
    func stopWhileTheRejoinWaits() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "rejoin-stop")
        _ = await coreJoin(pair, "p1", "c1")
        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffLeaveGates.arm(pair.landID, coreGate)
        let coreLeft = Task { await coreLeave(pair, "p1", "c1") }
        guard await coreGate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let coreJoined = Task { await coreJoin(pair, "p1", "c2") }
        guard await firstWithinHangBound(waits) else { Issue.record("the core's rejoin never waited in the barrier"); return }
        await pair.harness.setProbe(nil)
        let drainSteps = await pair.harness.steppedCount("inputDrainDue")
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        // The shutdown turn and the drain's start run in `.inputDrainDue`'s step, which releases
        // the rejoin (b1, b8 fail here, not at the bound).
        guard await pair.harness.waitForInputs(named: "inputDrainDue", count: drainSteps + 1) else { return }
        #expect(await pair.harness.barrierTables().waiters == 0, "the drain's start released no waiting rejoin")
        guard let cj = await valueWithinHangBound(coreJoined) else { Issue.record("the core's rejoin never returned"); return }
        #expect(cj == .failed(String(describing: JoinError.landShuttingDown)), "core \(cj)")

        coreGate.release()
        guard await valueWithinHangBound(coreLeft) != nil else { Issue.record("the leave never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    /// The core's W6c/W6d set-up: a tickless land whose p1 leave is held in OnLeave, and a
    /// cancellable rejoin waiting in the barrier behind it, with `cancel` armed to cancel it from
    /// inside the step that fires `probeName`.
    private func cancellableRejoinBehindALeave(_ name: String, cancelAt probeName: String) async -> (pair: CoreDiffPair, gate: WatermarkGate, left: Task<String, Never>, joined: Task<KeeperReply, any Error>, cancel: CoreDiffCancelOnProbe, stale: EventLog)? {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), name)
        guard await valueWithinHangBound(Task { await coreJoin(pair, "p1", "c1") }) != nil else { Issue.record("the set-up join never returned"); return nil }
        let gate = WatermarkGate()
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate.waitUntilEntered("the core's OnLeave resolver") else { gate.release(); return nil }
        let stale = await pair.harness.staleCancellations()
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let call = KeeperJoinCall(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        let joined = Task { try await pair.harness.callCancellable(.join(call)) }
        guard await firstWithinHangBound(waits) else { Issue.record("the core's rejoin never waited in the barrier"); gate.release(); return nil }
        let cancel = CoreDiffCancelOnProbe()
        cancel.arm(probeName, joined)
        await pair.harness.setProbe(cancel.probe)
        return (pair, gate, left, joined, cancel, stale)
    }

    /// One reply, then the cancel's hop (stale: the call was answered first), then no barrier
    /// entry, flag, reservation or arrival token left.
    private func expectRejoinCleanedUp(_ pair: CoreDiffPair, _ stale: EventLog, sourceLocation: SourceLocation = #_sourceLocation) async {
        guard await stale.waitFor({ $0.count >= 1 }) else { Issue.record("the cancel's hop never ran", sourceLocation: sourceLocation); return }
        let barrier = await pair.harness.barrierTables()
        #expect(barrier.waiters == 0 && barrier.cancelled == 0, "barrier \(barrier)", sourceLocation: sourceLocation)
        let model = await pair.harness.differentialRead().model
        #expect(model.latestJoinArrivals.isEmpty, "the rejoin's token outlived its join: \(model.latestJoinArrivals)", sourceLocation: sourceLocation)
        #expect(model.rejoinReservations.values.allSatisfy { $0.isEmpty }, "the rejoin's reservation outlived its join: \(model.rejoinReservations)", sourceLocation: sourceLocation)
    }

    @Test("W6c on the core: a rejoin cancelled inside the step that ends the player's leave is released with its cancel flag set, so J2c answers CancellationError and inserts nobody (#943, #953; b5)")
    func rejoinCancelledAsTheLeaveEnds() async throws {
        guard let s = await cancellableRejoinBehindALeave("rejoin-cancel-at-release", cancelAt: "leave-ended") else { return }
        defer { s.gate.release() }
        s.gate.release()
        guard let answer = await resultWithinHangBound(s.joined) else { Issue.record("the rejoin never ended"); return }
        #expect(s.cancel.fired, "the leave's end never fired its probe")
        guard case let .success(.join(.failure(error))) = answer, error is CancellationError else { Issue.record("the rejoin cancelled at its release: \(answer)"); return }
        guard let leave = await valueWithinHangBound(s.left) else { Issue.record("the leave never returned"); return }
        #expect(leave == "done")
        await expectRejoinCleanedUp(s.pair, s.stale)
        #expect(await s.pair.harness.differentialRead().model.players.isEmpty, "the cancelled rejoin inserted its player")
    }

    @Test("W6d on the core: a rejoin cancelled inside the step whose drain start ends the player's leave answers landShuttingDown, since the drain is checked before the cancel (#943, #953; b4)")
    func rejoinCancelledAsTheDrainStarts() async throws {
        guard let s = await cancellableRejoinBehindALeave("rejoin-cancel-at-drain", cancelAt: "leaves-ended-for-drain") else { return }
        defer { s.gate.release() }
        let stop = Task { try await s.pair.harness.call(.shutdown) }
        guard let answer = await resultWithinHangBound(s.joined) else { Issue.record("the rejoin never ended"); return }
        #expect(s.cancel.fired, "the drain's start never fired its probe")
        guard case let .success(.join(.failure(error))) = answer, String(describing: error) == String(describing: JoinError.landShuttingDown) else {
            Issue.record("the rejoin cancelled at the drain's start: \(answer)"); return
        }
        await expectRejoinCleanedUp(s.pair, s.stale)
        s.gate.release()
        guard await valueWithinHangBound(s.left) != nil else { Issue.record("the leave never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered .done"); return }
    }

    @Test("b6: a rejoin parked on its player's leave when the core ends is answered landShuttingDown (handleWaitEnded(.ended)), and its reservation and arrival token end. A drain can't reach it (its start ends the leave's window first, stopWhileTheRejoinWaits), so the test-only .endCoreForTesting ends the core (barrier plan §4.1)")
    func rejoinParkedWhenTheCoreEnds() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "rejoin-ended")
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        defer { gate.release() }
        CoreDiffLeaveGates.arm(pair.landID, gate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await gate.waitUntilEntered("the core's OnLeave resolver") else { return }
        let (waits, probe) = probeEvents("join-awaits-leave")
        await pair.harness.setProbe(probe)
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        }
        guard await firstWithinHangBound(waits) else { Issue.record("the core's rejoin never waited in the barrier"); return }
        await pair.harness.setProbe(nil)

        await pair.harness.drive(.endCoreForTesting)
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the parked rejoin never ended"); return }
        guard case let .failure(error) = answer, "\(error)" == "\(JoinError.landShuttingDown)" else { Issue.record("the parked rejoin: \(answer)"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.latestJoinArrivals.isEmpty, "the rejoin's token outlived its join: \(after.latestJoinArrivals)")
        #expect(after.rejoinReservations[PlayerID("p1")]?.isEmpty ?? true, "the rejoin's reservation outlived its join: \(after.rejoinReservations)")
        // The leave's resolver still runs. Its caller isn't answered on this core: the test ended
        // it with no drain, and the leave's input turn can't run on an ended core. Through a
        // drain that can't happen (the drain's start answers the input-turn waits first), so the
        // case doesn't wait for it.
        _ = left
    }

    @Test("b7: a join whose CanJoin resolvers end after the core ended, while its player's leave is in flight, reaches the leave wait, which is refused .ended: it gets landShuttingDown with no wait registered. Unreachable through a drain for the same reason as b6 (.endCoreForTesting)")
    func joinReachingTheLeaveWaitAfterTheCoreEnded() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: true), "rejoin-refused-ended")
        guard await valueWithinHangBound(Task { await coreJoin(pair, "p1", "c1") }) != nil else { Issue.record("the set-up join never returned"); return }
        let leaveGate = WatermarkGate(), joinGate = WatermarkGate()
        defer { leaveGate.release(); joinGate.release() }
        CoreDiffLeaveGates.arm(pair.landID, leaveGate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await leaveGate.waitUntilEntered("the core's OnLeave resolver") else { return }
        CoreDiffJoinGates.arm(pair.landID, joinGate)
        let joined = Task {
            try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        }
        guard await joinGate.waitUntilEntered("the rejoin's CanJoin resolver") else { return }
        await pair.harness.drive(.endCoreForTesting)
        #expect(await pair.harness.differentialRead().model.leavesInFlight[PlayerID("p1")] != nil, "the leave is still in flight, so the join reaches the wait")
        joinGate.release()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the rejoin never ended"); return }
        guard case let .failure(error) = answer, "\(error)" == "\(JoinError.landShuttingDown)" else { Issue.record("the rejoin: \(answer)"); return }
        let barrier = await pair.harness.barrierTables()
        #expect(barrier.waiters == 0, "a wait was registered: \(barrier)")
        let model = await pair.harness.differentialRead().model
        #expect(model.latestJoinArrivals.isEmpty && model.rejoinReservations.values.allSatisfy { $0.isEmpty }, "the join's token or reservation outlived it")
        // The leave's caller isn't answered on this undrained, ended core (as b6's).
        _ = left
    }

    @Test("A rejoin cancelled while its CanJoin resolvers run, whose resolvers then end while its player's leave is in flight, finds no waiter at the barrier: no reply, and its reservation and arrival token end (.noWaiter)")
    func rejoinCancelledBeforeItWaits() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: true, leaveResolver: true), "rejoin-no-waiter")
        guard await valueWithinHangBound(Task { await coreJoin(pair, "p1", "c1") }) != nil else { Issue.record("the set-up join never returned"); return }
        let leaveGate = WatermarkGate(), joinGate = WatermarkGate()
        defer { leaveGate.release(); joinGate.release() }
        CoreDiffLeaveGates.arm(pair.landID, leaveGate)
        let left = Task { await coreLeave(pair, "p1", "c1") }
        guard await leaveGate.waitUntilEntered("the core's OnLeave resolver") else { return }
        CoreDiffJoinGates.arm(pair.landID, joinGate)
        let call = KeeperJoinCall(session: session("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false)
        let joined = Task { try await pair.harness.callCancellable(.join(call)) }
        guard await joinGate.waitUntilEntered("the rejoin's CanJoin resolver") else { return }
        joined.cancel()
        guard let answer = await resultWithinHangBound(joined) else { Issue.record("the cancelled rejoin never ended"); return }
        guard case let .failure(error) = answer, error is CancellationError else { Issue.record("the cancelled rejoin: \(answer)"); return }
        let steps = await pair.harness.steppedCount("joinStepped")
        joinGate.release()
        guard await pair.harness.waitForInputs(named: "joinStepped", count: steps + 1) else { return }
        let barrier = await pair.harness.barrierTables()
        #expect(barrier.waiters == 0 && barrier.cancelled == 0, "barrier \(barrier)")
        let model = await pair.harness.differentialRead().model
        #expect(model.latestJoinArrivals.isEmpty, "the rejoin's token outlived its join: \(model.latestJoinArrivals)")
        #expect(model.rejoinReservations.values.allSatisfy { $0.isEmpty }, "the rejoin's reservation outlived its join: \(model.rejoinReservations)")
        #expect(model.leavesInFlight[PlayerID("p1")] != nil, "the leave is still in flight, so the join reached the barrier")
        leaveGate.release()
        guard await valueWithinHangBound(left) == "done" else { Issue.record("the leave never returned done"); return }
        #expect(await pair.harness.differentialRead().model.players.isEmpty)
    }

    @Test("A kick whose OnLeave resolver throws fails the join with the leave's error, and ends the reservation", arguments: [false, true])
    func kickWithFailingLeave(tick: Bool) async {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: true), "kick-fails")
        _ = await coreJoin(pair, "p1", "c1")
        CoreDiffLeaveFailures.set(pair.landID, failing: true)
        defer { CoreDiffLeaveFailures.set(pair.landID, failing: false) }
        let again = await coreJoin(pair, "p1", "c2")
        // The leave's own error, as the resolver executor wraps it.
        #expect(again == .failed("Resolver 'CoreDiffLeaveResolver' failed: \(CoreDiffError(token: 77))"), "the leave's own error: \(again)")
        await pair.expectClean("after the failed kick")
        let reservations = await pair.digest().reservations
        #expect(reservations.values.allSatisfy { $0 == 0 }, "the reservation ended: \(reservations)")
    }

    @Test("A kick whose leave ends in L1 (no OnLeave) joins in the same step", arguments: [false, true])
    func kickWithImmediateLeave(tick: Bool) async {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false, noOnLeave: true), "kick-at-once")
        _ = await coreJoin(pair, "p1", "c1")
        let again = await coreJoin(pair, "p1", "c2")
        #expect(again == .joined(allowed: true, admitted: false), "\(again)")
        await pair.expectClean("after the kick")
        await pair.expectKicked()
    }

    @Test("A kick on a one-player land: L1 installs the destroy timer and J3 cancels it, and the timer never fires (§16 item 10)", arguments: [false, true])
    func kickInstallsThenCancelsTheDestroyTimer(tick: Bool) async throws {
        // Each step flushes at its end: L1's staged start installs the timer before J3's
        // `joinInsert` cancels it. So this pins install-then-cancel, not D14's cancel before
        // install (a stage and a cancel in one frame), which #860's D2 shape or K1b-5's own test
        // covers. The order is the core's probes; the timer is 1 h, so no window lets it fire.
        let fires = CoreDiffCounter()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false, noOnLeave: true, destroysWhenEmpty: true, destroyDelay: .seconds(3600)), "kick-destroy",
                                           holds: { point in if point == .destroyTimerFired { fires.increment() } })
        _ = await coreJoin(pair, "p1", "c1")
        let coreOrder = CoreDiffTrace()
        await pair.harness.setProbe { if $0.hasPrefix("destroy-timer-") { coreOrder.append($0) } }
        let again = await coreJoin(pair, "p1", "c2")
        #expect(coreOrder.all == ["destroy-timer-installed", "destroy-timer-cancelled"], "core: \(coreOrder.all)")
        #expect(again == .joined(allowed: true, admitted: false), "\(again)")
        await pair.expectClean("after the kick and the join")
        let coreRead = await pair.harness.differentialRead()
        #expect(!coreRead.holdsDestroyTicket, "core: the join cleared the slot")
        let ticket = try #require(coreRead.lastDestroyTicket, "core: L1 staged the timer")
        let task = try #require(ticket.installedTask, "core: the staged start installed its task")
        #expect(task.isCancelled, "core: J3 cancelled it")
        // A cancelled 1 h timer ends at once; a live one wouldn't end within the bound.
        let ended = await boundedEnd(task, seconds: 5)
        #expect(ended, "core: the timer's task ended")
        #expect(fires.value == 0, "a cancelled timer reached .destroyTimerFired \(fires.value) time(s)")
    }

    @Test("The control: the last player's leave installs the destroy timer, and with no rejoin it fires", arguments: [false, true])
    func uncancelledDestroyTimerFires(tick: Bool) async throws {
        // The fire is observed by the hold, not by time (Review round 2).
        let coreFires = CoreDiffCounter()
        let (fired, firedContinuation) = AsyncStream<Void>.makeStream()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false, noOnLeave: true, destroysWhenEmpty: true), "destroy-fires",
                                           holds: { point in
                                               guard point == .destroyTimerFired else { return }
                                               coreFires.increment()
                                               firedContinuation.yield()
                                           })
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreLeave(pair, "p1", "c1") == "done")
        let read = await pair.harness.differentialRead()
        let ticket = try #require(read.lastDestroyTicket, "core: the leave staged the timer")
        #expect(ticket.installedTask != nil, "core: installed")
        // One fire: the core's, whose staged hop finds no keeper (K2-1).
        var fireEvents = fired.makeAsyncIterator()
        _ = await fireEvents.next()
        #expect(coreFires.value == 1, "fires: core \(coreFires.value)")
    }

    @Test("A failure item in a tickless input turn fails the land, up to the drain's start (§16 item 13's K2-1 part)")
    func failureItemFailsTheLand() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:failure:\(UUID().uuidString)"
        let failure = LandFailure(kind: .syncPlan, detail: "the differential's failure", position: LandFailurePosition(stage: .syncPhase))
        let twinSource = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await twinSource.awaitInitialization()
        _ = try await twinSource.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        // The join's drain has ended: a drain still running would apply the failure item.
        await twinSource.waitForInFlightWorkForTesting()
        await twinSource.waitForInputDrainIdleForTesting()

        // The failure item is queued for the twin only, so the copy carries it pending and the
        // core's drain applies it.
        let coreTeardownHold = WatermarkGate()
        // Released on every exit, a failed expectation's early return included.
        defer { coreTeardownHold.release() }
        await twinSource.queueLandFailureForTwinForTesting(failure)
        let harness = KeeperCoreHarness(await twinSource.coreTwinForTesting())
        await harness.start()
        // The core's teardown is held before the port hears of the failure and the drain starts
        // (K2-2 commit 1b runs it on the core).
        harness.armedFailureTeardownGate.arm(coreTeardownHold)
        await harness.drive(.inputDrainDue)
        guard await coreTeardownHold.waitUntilEntered("the core's failure teardown") else { return }

        let coreDigest = CoreDiffDigest(await harness.differentialRead())
        #expect(coreDigest.failure?.kind == failure.kind && coreDigest.players.isEmpty && coreDigest.pendingSequences.isEmpty, "\(coreDigest)")
        #expect(coreDigest.violations.isEmpty, "\(coreDigest.violations)")
        #expect(await harness.differentialRead().coreWaitsLeft == 0)
        // The core's teardown is held before its `.drainStart`.
        #expect(await harness.inputsSeen == ["startLand", "inputDrainDue"])
    }

    @Test("A tick that emits two events: the events reach the port with their emit-time numbers, and nothing is unlent (§16 item 11)")
    func eventfulTick() async throws {
        let shape = CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:tick:\(UUID().uuidString)"
        // An in-turn port, which hears each event with its output sequence.
        let coreTransport = FoldRecordingTransport(records: false)
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await source.awaitInitialization()
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: coreTransport))
        await harness.start()
        let pair = CoreDiffPair(harness: harness, landID: landID, transports: true)
        let first = await pair.digest().nextSequence

        await harness.drive(.tickDue(fold: nil, foldStart: nil))

        await pair.expectClean("after the tick")
        let after = await pair.digest()
        #expect(after.log.last == "tick", "\(after)")
        #expect(coreTransport.receivedEventSequences == [first, first + 1], "numbered from the lent counter in emit order: \(coreTransport.receivedEventSequences)")
        let coreRead = await harness.differentialRead()
        #expect(coreRead.unlentCount == 0, "unlent: core \(coreRead.unlentCount)")
    }

    @Test("A sync folded into the next tick, round trip: the fold comes out of .syncDue's flush, goes back in .tickDue, and the transport reports one late fold (§16 item 12)")
    func foldRoundTrip() async throws {
        // A loop-less twin with its own transport attached: a sync 1 ms before the tick deadline,
        // the tick 20 ms after it (late).
        let source = LandKeeper<FoldReportState>(definition: foldReportLandEmitting(), initialState: FoldReportState(), autoStartLoops: false, enableLoopPhaseOffset: false)
        try await joinSteppingTicksOnTickLand(source) { try await source.join(playerID: PlayerID("fold-player"), clientID: ClientID("fold-client"), sessionID: SessionID("fold-session")) }
        let coreTransport = FoldRecordingTransport(records: true)
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: coreTransport))
        await harness.start()
        let coreDeadline = ContinuousClock.now
        await harness.drive(.syncDue(now: coreDeadline - .milliseconds(1), tickDeadline: coreDeadline, foldPending: false))
        let folds = await harness.flushedFolds
        try #require(folds.count == 1, "the fold left the sync's step for .land")
        await harness.drive(.tickDue(fold: folds[0], foldStart: coreDeadline + .milliseconds(20)))

        #expect(coreTransport.folds.count == 1, "core \(coreTransport.folds)")
        #expect(coreTransport.folds.first?.isLate == true)
        #expect(await harness.droppedOutputs == 0)
    }

    @Test("A fold emitted before the owner started .land is dropped and counted by the core; the debug assert is on by default")
    func foldBeforeLandStarted() async throws {
        let source = LandKeeper<FoldReportState>(definition: foldReportLandEmitting(), initialState: FoldReportState(), autoStartLoops: false, enableLoopPhaseOffset: false)
        await source.awaitInitialization()
        let twin = await source.coreTwinForTesting(transport: FoldRecordingTransport(records: true))
        #expect(twin.store.assertsOnUnstartedLandKey, "on by default")
        twin.store.assertsOnUnstartedLandKey = false
        let harness = KeeperCoreHarness(twin)
        await harness.start(startsLand: false)
        let deadline = ContinuousClock.now
        await harness.drive(.syncDue(now: deadline - .milliseconds(1), tickDeadline: deadline, foldPending: false))
        #expect(await harness.flushedFolds.isEmpty)
        #expect(await harness.droppedOutputs == 1)
    }

    @Test("An action that arrives while the drain waits on its record joins the same drain: one drain end, two records, both actions applied in order")
    func actionJoinsTheRunningDrain() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:mid-drain:\(UUID().uuidString)"
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await source.awaitInitialization()
        _ = try await source.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        // The join's work ends when its turn answers it; its drain ends after.
        await source.waitForInFlightWorkForTesting()
        await source.waitForInputDrainIdleForTesting()
        let gate = WatermarkGate()
        defer { gate.release() }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(), recordGate: gate)
        // After `start`, which binds the store (the probe is installed through it).
        await harness.start()
        let (drainEnds, drainEndCount) = await harness.drainEnds()
        let pair = CoreDiffPair(harness: harness, landID: landID)

        // A's drain waits on its record; B's intake runs meanwhile and finds the drain scheduled.
        let a = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await gate.waitUntilEntered("A's record") else { return }
        // B is a call too, so its reply is checked: its intake steps before the gate opens.
        let b = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        guard await harness.waitForInputs(named: "action", count: 2) else { return }
        gate.release()
        #expect(await a.value == .completed(1))
        #expect(await b.value == .completed(2))
        var ends = drainEnds.makeAsyncIterator()
        _ = await ends.next()

        await pair.expectClean("after both actions")
        let seen = await harness.inputsSeen
        #expect(drainEndCount.value == 1, "one drain took both actions: \(drainEndCount.value) drain ends")
        #expect(seen.filter { $0 == "recordTaken" }.count == 2, "\(seen)")
        #expect((await harness.differentialRead().model.state as! CoreDiffState).log.suffix(2) == ["action:1", "action:2"])
    }

    @Test("A tickless action's failure rides the record effect: while its record is in flight the model's in-flight table owns it, with no violation, and the caller gets the error after the record (K2-2 plan, item 15, K22-Q5)")
    func failedResultOwnedInFlight() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:in-flight:\(UUID().uuidString)"
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await source.awaitInitialization()
        _ = try await source.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        await source.waitForInFlightWorkForTesting()
        await source.waitForInputDrainIdleForTesting()
        let gate = WatermarkGate()
        defer { gate.release() }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(), recordGate: gate)
        await harness.start()
        let pair = CoreDiffPair(harness: harness, landID: landID)
        let call = Task { await coreTicklessAction(pair, CoreDiffAction(n: 7, fails: true), "p1", "c1") }
        guard await gate.waitUntilEntered("the failing action's record") else { return }
        let held = await harness.differentialRead()
        #expect(held.model.inFlightRecordResults.count == 1, "the in-flight table owns the failure: \(held.model.inFlightRecordResults)")
        #expect(held.model.inputTurnResults.isEmpty, "the result left the table with the effect")
        #expect(held.violations.isEmpty, "no owner violation while in flight: \(held.violations)")
        gate.release()
        let answer = await call.value
        // The exact error: a lost failure (`FailureTableMiss`) must not pass.
        #expect(answer == .failed(CoreDiffError(token: 7), "CoreDiffError"), "the caller got the handler's error: \(answer)")
        let after = await harness.differentialRead()
        #expect(after.model.inFlightRecordResults.isEmpty && after.model.inputTurnResults.isEmpty)
        #expect(after.violations.isEmpty, "\(after.violations)")
    }

    @Test("A tickless action answers with its response or its handler's error", arguments: [false, true])
    func ticklessAction(fails: Bool) async {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "action")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffAction(n: 5, fails: fails)
        let coreResult = await coreTicklessAction(pair, action, "p1", "c1")
        #expect(coreResult == (fails ? .failed(CoreDiffError(token: 5), "CoreDiffError") : .completed(5)), "\(coreResult)")
        await pair.expectClean("after the action")
        // With no recorder the submission is nil, and the drain still takes the record's run and
        // its `.recordTaken` (the empty-record stand-in): other calls can join the same drain,
        // and the core takes the next step meanwhile.
        let seen = await pair.harness.inputsSeen
        #expect(seen.contains("recordTaken"), "\(seen)")
        // The work count ended.
        #expect(await pair.digest().inFlightWork == 0)
    }

    @Test("A tick land's action is appended and acknowledged at intake")
    func tickAction() async {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "tick-action")
        _ = await coreJoin(pair, "p1", "c1")
        let pendingBefore = await pair.digest().pendingSequences.count
        let action = CoreDiffAction(n: 6, fails: false)
        let coreResult = await coreTickAction(pair, action, "p1", "c1")
        // Acknowledged, not failed, and appended.
        if case .failed = coreResult { Issue.record("the tick land's action failed: \(coreResult)") }
        await pair.expectClean("after the tick land's action")
        #expect(await pair.digest().pendingSequences.count == pendingBefore + 1, "appended for the next tick")
    }

    @Test("A tickless client event answers done or its handler's error", arguments: [false, true])
    func ticklessClientEvent(fails: Bool) async {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "event")
        _ = await coreJoin(pair, "p1", "c1")
        let event = CoreDiffEvent(n: 8, fails: fails)
        let coreResult = await coreEvent(pair, event, "p1", "c1")
        #expect(coreResult == (fails ? "error 8" : "done"), "core \(coreResult)")
        await pair.expectClean("after the event")
        #expect(await pair.digest().inFlightWork == 0)
    }

    // MARK: Review round 1 on #938

    @Test("An action job: the intake answers pending, the resolvers run as the core's effect, and the result comes back through the slot (K2-2 plan, commit 0)",
          arguments: [(false, false), (false, true), (true, false), (true, true)])
    func actionJob(tick: Bool, fails: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "job")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 9, fails: fails)
        let coreSequence = try #require(await coreJobIntake(pair, action, tick: tick))
        let coreResult = await coreJobResult(pair, coreSequence)
        // A tick land acknowledges at delivery; a tickless one answers with the handler's response;
        // a failing resolver's error comes back wrapped by the executor.
        if fails {
            #expect(coreResult != "none" && coreResult != "ack 9", "\(coreResult)")
        } else {
            #expect(coreResult == (tick ? "none" : "ack 9"), "\(coreResult)")
        }
        await pair.expectClean("after the job")
        let seen = await pair.harness.inputsSeen
        #expect(seen.contains("actionResolved"), "\(seen)")
    }

    @Test("An action job whose caller cancels while its resolver runs is not applied, and its caller gets CancellationError (K2-2 plan, commit 0: the box rides the effect)",
          arguments: [false, true])
    func actionJobCallerCancel(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "job-cancel")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 4, fails: false)
        defer { CoreDiffJobGates.set(pair.landID, nil) }

        // The facade's `awaitActionResult`, called bare, cancels the box itself (#1004 r1, MF1:
        // no handler in the case may stand in for the facade's).
        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffJobGates.set(pair.landID, coreGate)
        let coreSequence = try #require(await coreJobIntake(pair, action, tick: tick))
        let coreBox = await pair.harness.jobBox(coreSequence)
        #expect(coreBox != nil, "the core's side holds the job's box")
        let coreWait = Task { await coreJobResult(pair, coreSequence) }
        guard await pair.harness.waitForInputs(named: "awaitActionResult", count: 1) else { return }
        // The resolver runs (it waits at the gate) before the cancel, so the cancel meets a job
        // in flight (Review r4 on #948).
        guard await coreGate.waitUntilEntered("the core's resolver") else { return }
        coreWait.cancel()
        // The facade's `onCancel` cancelled the job's task through its box, not only marked it.
        // The box's decision: the start may install its task after the resolver entered the gate,
        // so a cancel before the install is the pending mark (Review r3 on #1004).
        #expect(coreBox?.isCancelledForTesting == true && coreBox?.callerCancelled.isSet == true, "the box: cancelled \(String(describing: coreBox?.isCancelledForTesting)), marked \(String(describing: coreBox?.callerCancelled.isSet))")
        coreGate.release()
        let coreResult = await coreWait.value

        #expect(coreResult == "cancelled", "core \(coreResult)")
        await pair.expectClean("after the cancelled job")
        #expect(!(await pair.digest().log.contains { $0.hasPrefix("job:") }), "not applied")
    }

    @Test("An action job whose caller is cancelled before it waits for the result is not applied, and its caller gets CancellationError: the facade's awaitActionResult cancels the job's box itself (#1004 r1, MF1)", arguments: [false, true])
    func actionJobCallerCancelledBeforeTheWait(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "job-precancel")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 5, fails: false)
        let gate = WatermarkGate()
        defer { gate.release(); CoreDiffJobGates.set(pair.landID, nil) }
        CoreDiffJobGates.set(pair.landID, gate)
        let coreSequence = try #require(await coreJobIntake(pair, action, tick: tick))
        // The resolver is held; the caller is cancelled before its wait begins. The resolver
        // ignores the cancel, so the wait ends once it is released.
        let coreWait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await coreJobResult(pair, coreSequence)
        }
        // The wait began before the release: the core's call has stepped (#1004 r2, MF2: a late
        // waiter would read the outcome).
        guard await pair.harness.waitForInputs(named: "awaitActionResult", count: 1) else { return }
        gate.release()
        guard let coreResult = await valueWithinHangBound(coreWait) else {
            Issue.record("the cancelled wait never returned"); return
        }
        #expect(coreResult == "cancelled", "core \(coreResult)")
        await pair.expectClean("after the cancelled job")
        #expect(!(await pair.digest().log.contains { $0.hasPrefix("job:") }), "not applied")
    }

    @Test("A freeze with no work in flight answers true at once, and its resume thaws the land (K2-2 plan, commit 2)", arguments: [false])
    func freezeAndResume(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "freeze")
        _ = await coreJoin(pair, "p1", "c1")
        // Through the facade's entries (Review r4 on #1004): the exact outcome, the resume and
        // the frozen read.
        let coreOutcome = await pair.harness.debugDrain(generation: 1, timeout: .seconds(5))
        #expect(coreOutcome == .drained, "core \(coreOutcome)")
        await pair.expectClean("frozen")
        #expect(await pair.digest().otherModelFields["debugFrozen"] == "true")
        #expect(await pair.harness.isDebugFrozen(), "the frozen read")
        await pair.harness.debugResume(generation: 1)
        await pair.expectClean("resumed")
        #expect(await pair.digest().otherModelFields["debugFrozen"] == "false")
        #expect(!(await pair.harness.isDebugFrozen()), "the resumed read")
        #expect(await pair.harness.flushed.contains { if case .dropFold = $0 { true } else { false } }, "the freeze dropped the driver's fold")
    }

    @Test("A released generation doesn't freeze again: a late freeze answers false and changes nothing (K2-2 plan, commit 2)")
    func releasedGenerationDoesNotFreeze() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-late")
        await pair.harness.drive(.resume(generation: 2))
        let coreOutcome = await pair.harness.debugDrain(generation: 2, timeout: .seconds(5))
        #expect(coreOutcome == .released, "core \(coreOutcome)")
        await pair.expectClean("after the late freeze")
    }

    @Test("A tick land's client event is queued for its next tick, with no value (K2-2 plan, commit 2: .admitClientEvent)")
    func tickLandClientEvent() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "tick-event")
        _ = await coreJoin(pair, "p1", "c1")
        let event = CoreDiffEvent(n: 3, fails: false)
        let coreResult = await coreEvent(pair, event, "p1", "c1")
        #expect(coreResult == "done", "core \(coreResult)")
        await pair.expectClean("after the queued event")
    }

    @Test("Each core has its own side box: two twins of one source share no store, and a step on one leaves the other's side unchanged")
    func eachCoreHasItsOwnBox() async {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: "core-diff:box:\(UUID().uuidString)")
        await source.awaitInitialization()
        let a = await source.coreTwinForTesting()
        let b = await source.coreTwinForTesting()
        #expect(a.store !== b.store)
        let first = KeeperCoreHarness(a), second = KeeperCoreHarness(b)
        await first.start()
        await second.start()
        let before = CoreDiffDigest(await second.differentialRead())
        let pair = CoreDiffPair(harness: first, landID: "box")
        #expect(await coreJoin(pair, "p1", "c1") == .joined(allowed: true, admitted: false))
        let stepped = CoreDiffDigest(await first.differentialRead())
        let after = CoreDiffDigest(await second.differentialRead())
        #expect(stepped.players.keys.sorted() == ["p1"], "\(stepped)")
        #expect(after == before, "the other core's side moved:\n before \(before)\n after  \(after)")
    }

    @Test("The core's refusals are named: one reason per refused shape, each with its own message and the K2-2 commit that lifts it (commit 4 requires none left)")
    func refusalReasonsAreNamed() {
        let reasons = KeeperCoreRefusalReason.allCases
        #expect(reasons.isEmpty, "a refusal was added or lifted: update this list and the K2-2 plan's §3.2 table")
        #expect(Set(reasons.map(\.message)).count == reasons.count, "two refusals share a message")
        for reason in reasons {
            #expect(reason.liftedIn.hasPrefix("K2-2 commit "), "\(reason) names no lifting commit")
        }
    }

    // MARK: The ordered trace and the tokenless step (§6, §4.2 point 3, §16 items 5 and 12)

    /// A recording core with a tracing port, for the trace cases: the core twin of a keeper that
    /// records. Until K2-3 a second keeper ran beside it on the actor, and the cases compared the
    /// two traces and records entry by entry (decision B, #135).
    private struct TracePair {
        let source: LandKeeper<CoreDiffState>
        let harness: KeeperCoreHarness
        let coreLandID: String
        let coreTrace: CoreDiffTrace
        let coreTransport: CoreDiffTraceTransport

        static func make(_ name: String) async throws -> TracePair {
            let shape = CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)
            let coreTrace = CoreDiffTrace()
            let coreTransport = CoreDiffTraceTransport(coreTrace)
            let coreLandID = "core-diff:\(name):core:\(UUID().uuidString)"
            let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), enableLiveStateHashRecording: true,
                                                   autoStartLoops: false, landID: coreLandID, transport: nil)
            await source.awaitInitialization()
            let recorder = try #require(await source.getReevaluationRecorder())
            await recorder.setMetadata(ReevaluationRecordMetadata(landID: "core-diff", landType: "core-diff", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                                                                  metadata: [:], landDefinitionID: "core-diff", rngSeed: 1, version: ReevaluationRecordVersion.current))
            let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: coreTransport))
            await harness.start()
            await harness.setFlushTrace { coreTrace.append("flush: \($0)") }
            coreTrace.clear()
            return TracePair(source: source, harness: harness, coreLandID: coreLandID, coreTrace: coreTrace, coreTransport: coreTransport)
        }

        /// A tick, with its record handed to the recorder and taken.
        func tick() async {
            await harness.drive(.tickDue(fold: nil, foldStart: nil))
            await harness.waitForSubmissions()
        }

        /// The recorder's frames, as JSON, entry by entry.
        func frames() async throws -> [String] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let recorder = try #require(await source.getReevaluationRecorder())
            return try await recorder.getAllFrames().map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        }

        /// The core's trace after `step`. `failed`: the land failed in the step, and the core's
        /// teardown runs from its `.failureTeardown` output (K2-2 commit 1b): `landDidFail`, then the
        /// drain's `onLandDestroyed`, last. Returns the trace, for the case's own checks.
        @discardableResult
        func expectTrace(_ step: String, failed: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) async -> [String] {
            if failed {
                guard await coreTrace.waitFor("onLandDestroyed") else {
                    Issue.record("\(step): the core's teardown never told the port the land was destroyed: \(coreTrace.all)", sourceLocation: sourceLocation)
                    return coreTrace.all
                }
                let entries = coreTrace.all
                let teardown = entries.filter { $0.hasPrefix("landDidFail") || $0 == "onLandDestroyed" }
                #expect(teardown.count == 2 && teardown.last == "onLandDestroyed", "\(step): the core's teardown \(teardown)", sourceLocation: sourceLocation)
                #expect(Array(entries.suffix(2)) == teardown, "\(step): the core's teardown comes last \(entries)", sourceLocation: sourceLocation)
            }
            return coreTrace.all
        }
    }

    @Test("The sync entries on the core: a ticket, a requested sync-only turn with and without it, and a port that isn't the attached transport, skipped (K2-2 plan, commit 3, §9)")
    func syncEntries() async throws {
        let pair = try await TracePair.make("sync-entries")
        let coreTicket = await pair.harness.syncTurnTicket(via: pair.coreTransport)
        #expect(coreTicket != nil, "the attached port gets a ticket")
        _ = await pair.harness.syncTurnNow(via: pair.coreTransport, reason: .syncNow)
        _ = await pair.harness.syncTurnNow(via: pair.coreTransport, reason: .syncNow, ticket: coreTicket)
        // A port that isn't the attached transport: refused, nothing bound, no phase.
        let stranger = CoreDiffTraceTransport(CoreDiffTrace())
        let coreStranger = await pair.harness.syncTurnNow(via: stranger, reason: .syncNow)
        #expect("\(coreStranger)" == "\(InTurnSyncResult.skipped)", "core \(coreStranger)")
        await pair.harness.waitForSubmissions()
        await pair.expectTrace("after the sync entries")
        #expect(await pair.harness.differentialRead().violations.isEmpty)
    }

    @Test("A ticket made stale by a rebind, and a port whose witness refuses the owner, are skipped and bind nothing (Review r2 on #948)")
    func syncStaleTicketAndRefusingWitness() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "sync-stale")
        _ = await coreJoin(pair, "p1", "c1")
        // A refusing witness first: skipped, and nothing bound, so a later port still binds.
        let coreRefusing = CoreDiffTraceTransport(CoreDiffTrace())
        coreRefusing.witnessAnswer = false
        let coreRefused = await pair.harness.syncTurnNow(via: coreRefusing, reason: .syncNow)
        #expect("\(coreRefused)" == "\(InTurnSyncResult.skipped)", "core \(coreRefused)")
        let coreRefusedTicket = await pair.harness.syncTurnTicket(via: coreRefusing)
        #expect(coreRefusedTicket == nil)

        // Port A binds and gets a ticket; it goes away (the binding is weak), port B binds, and
        // the binding's generation moves: A's ticket is stale.
        var coreA: CoreDiffTraceTransport? = CoreDiffTraceTransport(CoreDiffTrace())
        let coreTicket = try #require(await pair.harness.syncTurnTicket(via: coreA!))
        coreA = nil
        let coreB = CoreDiffTraceTransport(CoreDiffTrace())
        let coreStale = await pair.harness.syncTurnNow(via: coreB, reason: .syncNow, ticket: coreTicket)
        #expect("\(coreStale)" == "\(InTurnSyncResult.skipped)", "core \(coreStale)")
        // B is now bound: its current ticket runs a turn.
        let coreCurrent = await pair.harness.syncTurnTicket(via: coreB)
        #expect(coreCurrent != nil && coreCurrent != coreTicket)
        await pair.expectClean("after the stale ticket")
    }

    @Test("The ordered trace on an eventful tick: the port's sync phase hears the tick's events, the flush hands off the record, and the recorder holds its frame (§6)")
    func orderedTraceOnAnEventfulTick() async throws {
        let pair = try await TracePair.make("trace")
        await pair.tick()
        await pair.expectTrace("after the tick")
        #expect(pair.coreTrace.all.contains { $0.hasPrefix("runSyncPhaseInTurn") && $0.contains("CoreDiffServerEvent") }, "\(pair.coreTrace.all)")
        #expect(pair.coreTrace.all.contains { $0.hasPrefix("flush: submission") }, "the record's hand-off is traced: \(pair.coreTrace.all)")
        let frames = try await pair.frames()
        #expect(frames.count >= 1)
    }

    @Test("The ordered trace on a refusal path: a port callback re-enters mid-step, is refused, and the land ends in that step (§6)")
    func orderedTraceOnARefusedCallback() async throws {
        let pair = try await TracePair.make("trace-refusal")
        pair.coreTransport.armReentry(pair.source)
        // The refused answer is not used (Review round 2): the failure applies in the call (one
        // refusal, no late application), not after the frame read the answer.
        let coreViolationsBefore = await pair.source.reentryViolationsForTesting
        let coreLateBefore = await pair.source.lateReentriesAppliedForTesting
        await pair.tick()
        await pair.expectTrace("after the refused callback", failed: true)
        #expect(pair.coreTrace.all.contains("re-enter submitSyncStream"))
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
        #expect(await pair.source.reentryViolationsForTesting - coreViolationsBefore == 1)
        #expect(await pair.source.lateReentriesAppliedForTesting == coreLateBefore)
    }

    @Test("The tokenless step: a .tickDue carries no binding token, its handler reaches a guarded entry outside callOut, the refusal closes the gate, and the land ends in that same step before its output step: no event and no sync phase (§4.2 point 3, plan §14.2; #1089 r1 MF-1)")
    func tokenlessStepBackstop() async throws {
        let pair = try await TracePair.make("tokenless")
        // Control (Review on #1089, S-B): a tick whose phase runs records the phase's draft, so
        // the refused tick's empty sync output below can fail.
        pair.coreTransport.phaseDrafts = [outputDraft(1)]
        await pair.tick()
        let recorder = try #require(await pair.source.getReevaluationRecorder())
        let controlFrames = await recorder.getAllFrames()
        #expect(controlFrames.flatMap(\.syncOutputs).contains { $0.broadcastHash == 0xbeef_0001 }, "control: the phase's draft was recorded")
        let tickIDsBefore = Set(controlFrames.map(\.tickId))
        pair.coreTransport.phaseDrafts = [outputDraft(2)]
        CoreDiffHandlerReentry.register(pair.coreLandID) { [source = pair.source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the handler's re-entry the sentinel refuses
        }
        let violationsBefore = await pair.source.reentryViolationsForTesting
        let lateBefore = await pair.source.lateReentriesAppliedForTesting
        await pair.tick()
        await pair.expectTrace("after the handler's re-entry", failed: true)
        // The land failed in the tick's own step: one tick stepped, and its record is the failure's.
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
        #expect(await pair.harness.steppedCount("tickDue") == 2, "the control tick, then the refused one")
        // One refusal, applied by the output step's check, not by the frame's backstop.
        #expect(await pair.source.reentryViolationsForTesting - violationsBefore == 1)
        #expect(await pair.source.lateReentriesAppliedForTesting == lateBefore)
        let trace = pair.coreTrace.all
        // The facade's refusal closes the gate at once; the output step then ends the land before
        // the tick's events and its sync phase, as the removed actor keeper's mailbox did.
        let close = try #require(trace.firstIndex { $0.hasPrefix("closeOutputs keeperReentry") }, "the refusal closed the gate: \(trace)")
        let after = trace[close...].filter { $0.hasPrefix("runSyncPhaseInTurn") }
        #expect(after.isEmpty, "the phase ran after the close: \(after)")
        // The record (Review r2 on #1089, S-B): the refused tick's frame, selected by its tick ID,
        // holds the terminal entry, with no `endsInputs` (the handler ran), and the tick's own
        // record: its hash and the handler's two events. No sync output and no seed or phase
        // marker, because no phase ran.
        let frames = await recorder.getAllFrames()
        let newFrames = frames.filter { !tickIDsBefore.contains($0.tickId) }
        try #require(newFrames.count == 1, "one new frame, the refused tick's: \(newFrames.map(\.tickId))")
        let refusedTick = newFrames[0]
        #expect(refusedTick.landFailure?.kind == .keeperReentry, "\(String(describing: refusedTick.landFailure))")
        #expect(refusedTick.landFailure?.position.endsInputs == nil, "the handler ran: the failure doesn't end the tick's inputs")
        #expect(refusedTick.stateHash != nil, "the tick's own record kept its hash")
        let events = refusedTick.serverEvents
        #expect(events.count == 2, "the handler's two events: \(events.map(\.sequence))")
        #expect(events.allSatisfy { $0.tickId == refusedTick.tickId && $0.target.kind == "all" && $0.target.ids.isEmpty },
                "\(events.map { ($0.tickId, $0.target.kind, $0.target.ids) })")
        if events.count == 2, let before = refusedTick.sequenceBeforeTickHandler {
            #expect(events[0].sequence >= before && events[0].sequence < events[1].sequence, "in emit order, after the handler began: \(before) \(events.map(\.sequence))")
        }
        #expect(refusedTick.syncMarkers.isEmpty, "no seed or phase marker: \(refusedTick.syncMarkers.map(\.kind))")
        #expect(refusedTick.syncOutputs.isEmpty, "no sync output for the refused tick: \(refusedTick.syncOutputs.count)")
        #expect(!frames.flatMap(\.syncOutputs).contains { $0.broadcastHash == 0xbeef_0002 }, "the refused tick's phase draft was recorded")
    }

    /// The core's tick through a due sync. A sync due before the tick folds into it (as the fold round trip drives it), so the
    /// tick's phase includes the sync and reaches `applyInTurnSyncResult`'s branches.
    private func harnessTick(_ pair: TracePair) async {
        let deadline = ContinuousClock.now
        await pair.harness.drive(.syncDue(now: deadline - .milliseconds(1), tickDeadline: deadline, foldPending: false))
        let fold = await pair.harness.flushedFolds.last
        await pair.harness.drive(.tickDue(fold: fold, foldStart: fold.map { _ in deadline + .milliseconds(20) }))
        await pair.harness.waitForSubmissions()
    }

    @Test("The late re-entry backstop: with no transport, a handler's re-entry is applied by the frame's backstop after the body, once (Review round 2 on #938)")
    func lateReentryBackstop() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "backstop")
        let source = try #require(pair.source)
        let coreLateBefore = await source.lateReentriesAppliedForTesting
        CoreDiffHandlerReentry.register(pair.landID) { [source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the handler's re-entry the sentinel refuses
        }
        defer { CoreDiffHandlerReentry.clear(pair.landID) }
        // The failure's teardown is held through the second half, so the core is still live and
        // its second tick reaches the keeper's tick admission, not the closed intake of a core
        // that has ended (Review r2 on #1092).
        try await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        }, read: {
            let coreLate = await source.lateReentriesAppliedForTesting - coreLateBefore
            #expect(coreLate == 1, "backstop: core \(coreLate)")
            let coreFailure = await pair.harness.differentialRead().failure
            #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
            // The actor's second half (#1090), as far as the core reaches it: a failed land steps
            // no further handler. The hook is one-shot, so it is registered again: a second tick
            // that ran its handler would fire it and refuse again.
            let violationsAfter = await source.reentryViolationsForTesting
            let lateAfter = await source.lateReentriesAppliedForTesting
            let modelAfter = await pair.harness.differentialRead().model
            let ticksStepped = await pair.harness.steppedCount("tickDue")
            CoreDiffHandlerReentry.register(pair.landID) { [source] in
                source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the handler's re-entry the sentinel refuses
            }
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
            #expect(await pair.harness.steppedCount("tickDue") == ticksStepped + 1, "the second tick didn't reach the core's step")
            #expect(CoreDiffHandlerReentry.isArmed(pair.landID), "the failed land ran the tick handler")
            let modelLater = await pair.harness.differentialRead().model
            #expect(modelLater.lastCommittedTickId == modelAfter.lastCommittedTickId, "the failed land committed a tick")
            #expect((modelLater.state as! CoreDiffState).log == (modelAfter.state as! CoreDiffState).log, "the failed land's state changed: \((modelLater.state as! CoreDiffState).log)")
            #expect(await source.reentryViolationsForTesting == violationsAfter)
            #expect(await source.lateReentriesAppliedForTesting == lateAfter)
            #expect(await pair.harness.differentialRead().failure == coreFailure, "the first failure stays")
        })
    }

    @Test("The core's flush sends an input and then asks a query: the query is answered in place, before the queued input steps (§16 item 5)")
    func flushSendsThenQueries() async throws {
        let shape = CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: "core-diff:flush-query:\(UUID().uuidString)")
        await source.awaitInitialization()
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: FoldRecordingTransport(records: true)))
        await harness.start()
        let before = await harness.differentialRead().model
        // The only K2-1 output is a fold, so the armed flush is `.syncDue`'s: it sends a tick and
        // asks for a tick land's action intake.
        await harness.armFlush(send: .tickDue(fold: nil, foldStart: nil),
                               thenAsk: .admitAction(envelope(CoreDiffAction(n: 3, fails: false)), caller("p1", "c1"), enforcingLimits: true))
        let deadline = ContinuousClock.now
        await harness.drive(.syncDue(now: deadline - .milliseconds(1), tickDeadline: deadline, foldPending: false))
        let answers = await harness.flushQueryAnswers
        try #require(answers.count == 1, "the fold's flush ran the armed calls")
        guard case let .actionSubmission(submission) = answers[0].answer, (try? submission.get()) != nil else {
            Issue.record("the query's answer: \(answers[0].answer)")
            return
        }
        #expect(answers[0].pendingAtQuery.count == 1, "the intake appended at the query: \(answers[0].pendingAtQuery)")
        // Answered in place, as its own step: the sent tick hadn't stepped yet.
        #expect(answers[0].tickAtQuery == before.lastCommittedTickId, "\(answers[0].tickAtQuery)")
        let after = await harness.differentialRead().model
        #expect(after.lastCommittedTickId == before.lastCommittedTickId + 1, "the sent tick stepped after the flush")
        #expect(after.diffState.log.contains("action:3"), "the queued tick applied the query's action: \(after.diffState.log)")
        #expect(await harness.inputsSeen.suffix(2) == ["syncDue", "tickDue"])
    }

}

// MARK: - K2-2a round 2: the freeze, the barrier, the sync draft, the caller's cancellation

/// The core's `.freeze` reply as the drain's outcome (#730).
/// Through the facade's entry: a refused `.freeze` (the core ended) is `.closed`.
private func coreDrain(_ pair: CoreDiffPair, _ generation: UInt64, _ timeout: Duration) async -> DebugDrainOutcome? {
    await pair.harness.debugDrain(generation: generation, timeout: timeout)
}

/// Through the facade's entry (4d-4).
private func coreFreeze(_ pair: CoreDiffPair, _ generation: UInt64, _ timeout: Duration) async -> Bool? {
    await pair.harness.debugFreeze(generation: generation, timeout: timeout)
}

/// A probe's name as an event: yields once each time the probe opens it.
private func probeEvents(_ name: String) -> (stream: AsyncStream<Void>, probe: @Sendable (String) -> Void) {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    return (stream, { if $0 == name { continuation.yield() } })
}

/// A task's result, or nil after `testHangBound` (Review r2 on #966): the harness calls with
/// `.ignoresCancel`, so a lost reply can't be freed by a cancel; the bound is an event the
/// task's end appends, and the caller fails the case instead of hanging it.
func resultWithinHangBound<T: Sendable>(_ task: Task<T, any Error>) async -> Result<T, any Error>? {
    let ended = EventLog()
    Task {
        _ = await task.result
        ended.append("ended")
    }
    guard await ended.waitFor("ended") else { return nil }
    return await task.result
}

/// `task.value`, bounded as `resultWithinHangBound` is; nil when it doesn't end.
private func valueWithinHangBound<T: Sendable>(_ task: Task<T, Never>) async -> T? {
    let ended = EventLog()
    Task {
        _ = await task.value
        ended.append("ended")
    }
    guard await ended.waitFor("ended") else { return nil }
    return await task.value
}

/// A harness call's reply, bounded as `resultWithinHangBound` is.
private func replyWithinHangBound(_ pair: CoreDiffPair, _ input: KeeperInput) async -> Result<KeeperReply, any Error>? {
    await resultWithinHangBound(Task { try await pair.harness.call(input) })
}

/// Whether `stream` yields within `testHangBound`. It consumes the stream: one read per stream.
private func firstWithinHangBound(_ stream: AsyncStream<Void>) async -> Bool {
    let seen = EventLog()
    Task {
        for await _ in stream {
            seen.append("next")
            return
        }
    }
    return await seen.waitFor("next")
}

/// The cause inside an initialization's failure: the resolver
/// group's error unwrapped from `resolverFailed`, a refusal's own error, or the land's closing
/// rejection.
private func initializationCause(_ error: any Error) -> String {
    guard let failure = error as? LandInitializationError else { return "not a LandInitializationError: \(error)" }
    var cause = failure.underlying
    if case let ResolverExecutionError.resolverFailed(_, underlying) = cause { cause = underlying }
    return String(describing: cause)
}

/// Every caller's cause is `expected`: the core's early and late `.awaitInitialized` (Review r2
/// on #966: the wrapper type alone lets another failure pass).
private func expectInitializationCauses(
    _ pair: CoreDiffPair,
    early: Result<KeeperReply, any Error>?,
    _ expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let late = await replyWithinHangBound(pair, .awaitInitialized)
    for (name, answer) in [("early", early), ("late", late)] {
        guard case let .failure(error)? = answer else {
            Issue.record("the core's \(name) waiter: \(String(describing: answer))", sourceLocation: sourceLocation)
            continue
        }
        #expect(initializationCause(error) == expected, "the core's \(name) waiter: \(error)", sourceLocation: sourceLocation)
    }
}

private func outputDraft(_ tag: UInt64, reentering keeper: LandKeeper<CoreDiffState>? = nil) -> SyncStreamDraft {
    SyncStreamDraft(.output(observedTickId: 0, make: { streamIndex, index in
        keeper?.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: a draft factory that calls back into its keeper
        return ReevaluationRecordedSyncOutput(index: index, turnKind: .syncOnly, observedTickId: 0,
                                              streamIndex: streamIndex, sequence: Int64(streamIndex), broadcastHash: 0xbeef_0000 + tag)
    }))
}

private func markerDraft() -> SyncStreamDraft {
    SyncStreamDraft(.marker(make: { streamIndex, position in
        ReevaluationRecordedSyncMarker(kind: .clear, playerID: "p1", streamIndex: streamIndex, sequence: position.sequence)
    }))
}

extension KeeperCoreDifferentialTests {
    @Test("Each freeze caller has its own deadline: with work in flight, the first caller's short budget ends timed out while the second's long one answers drained at the work's end (Review on #948, MF1; #730: the outcome, not a Bool)")
    func freezeDeadlinePerCaller() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-per-caller",
                                           clock: clock)
        _ = await coreJoin(pair, "p1", "c1")

        let cg = WatermarkGate()
        defer { cg.release() }
        pair.harness.armedRecordGate.arm(cg)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await cg.waitUntilEntered("the core's record") else { return }
        // The clock is manual: the short budget passes only when the case advances it, with both
        // callers registered.
        let coreShort = Task { await coreDrain(pair, 1, .seconds(1)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let coreLong = Task { await coreDrain(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }
        clock.advance(by: .seconds(2))
        let coreShortFroze = await valueWithinHangBound(coreShort) ?? nil
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 1, "the long caller still waits")
        // The timeout is a step of its own, with `handle`'s epilogue (#953 W7, §2.1): the
        // stepped-input hook sees it under its old route name. Read once, not waited for: the
        // epilogue runs in the step that answered the short caller, before the read above
        // (Review on #1100), so a skipped epilogue fails here, not at the hang bound.
        #expect(await pair.harness.steppedCount("freezeTimedOut") == 1, "the timeout didn't run the step's epilogue")
        cg.release()
        let coreLongFroze = await valueWithinHangBound(coreLong) ?? nil
        await pair.harness.drive(.resume(generation: 1))
        _ = await valueWithinHangBound(coreAct)

        // The short caller's own deadline answers timed out, not released or drained (#730).
        #expect(coreShortFroze == .timedOut && coreLongFroze == .drained, "core \(String(describing: coreShortFroze)), \(String(describing: coreLongFroze))")
        await pair.expectClean("after both freezes")
    }

    @Test("#953 W7: a positive freeze budget under 1 ns parks (floored to 1 ns on the barrier): the work's end, stepping before its wake, answers .drained")
    func subNanosecondFreezeBudgetParks() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-sub-ns", clock: clock)
        _ = await coreJoin(pair, "p1", "c1")
        let recordGate = WatermarkGate()
        defer { recordGate.release() }
        pair.harness.armedRecordGate.arm(recordGate)
        let action = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await recordGate.waitUntilEntered("the core's record") else { return }
        let freeze = Task { await coreDrain(pair, 1, Duration(secondsComponent: 0, attosecondsComponent: 500_000_000)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 1, "the sub-nanosecond budget didn't park")
        // The manual clock stays at its start, so the floored deadline (start + 1 ns) can't pass.
        recordGate.release()
        let outcome = await valueWithinHangBound(freeze) ?? nil
        #expect(outcome == .drained, "\(String(describing: outcome))")
        await pair.harness.drive(.resume(generation: 1))
        _ = await valueWithinHangBound(action)
        await pair.expectClean("after the sub-nanosecond freeze")
    }

    /// The floor's behavior change itself (#953 §2.1 MF-1, Review on #1100): only the 1 ns floor
    /// passes. Without it, the 0.5 ns budget expires at once; with the deadline at `now + 0.5 ns`
    /// truncated, it is due at T with the first freeze and times out at the same wake.
    @Test("#953 W7, MF-1: a 0.5 ns freeze sent at T, while a 1 ns freeze armed at T − 1 ns is due at T, is still parked after the wake at T and times out at T + 1 ns")
    func subNanosecondFreezeIsDueOneNanosecondLater() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-floor", clock: clock)
        _ = await coreJoin(pair, "p1", "c1")
        // 1. Work held in flight, so both freezes park instead of answering `.drained` at once.
        let recordGate = WatermarkGate()
        defer { recordGate.release() }
        pair.harness.armedRecordGate.arm(recordGate)
        let action = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await recordGate.waitUntilEntered("the core's record") else { return }
        // 3. A wake at T has to happen, or "still parked" passes vacuously: the first freeze is
        // armed at T − 1 ns with a 1 ns budget, so it is due at T.
        let t = TurnInstant(nanoseconds: 10)
        clock.setNowHoldingWakes(TurnInstant(nanoseconds: 9))
        // 2. One generation: both freezes use generation 1, so the first one's timeout answers
        // `.timedOut`, not `.released`.
        let first = Task { await coreDrain(pair, 1, .nanoseconds(1)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        // 4. The clock's order: the second freeze reads `now == T` before the wake at T runs.
        clock.setNowHoldingWakes(t)
        let second = Task { await coreDrain(pair, 1, Duration(secondsComponent: 0, attosecondsComponent: 500_000_000)) }
        // The differential's harness is bound its own way, so the step's count is read here,
        // after the second freeze's step, not through `.awaitTest(.waitCount)`.
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }
        #expect(await pair.harness.waitArrivalsForTesting().freezes == 2, "the second freeze never parked")
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 2, "both freezes park before the wake")
        clock.releaseWakes()
        // 5. After the wake at T: the first freeze timed out, and the second is still parked,
        // read on the core through a query.
        let firstOutcome = await valueWithinHangBound(first) ?? nil
        #expect(firstOutcome == .timedOut, "the first freeze: \(String(describing: firstOutcome))")
        #expect(await pair.harness.steppedCount("freezeTimedOut") == 1, "the first freeze's timeout never stepped")
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 1, "the 0.5 ns freeze was due at T, not at T + 1 ns")
        // Then T + 1 ns: the second freeze times out.
        clock.advance(by: .nanoseconds(1))
        let secondOutcome = await valueWithinHangBound(second) ?? nil
        #expect(secondOutcome == .timedOut, "the second freeze: \(String(describing: secondOutcome))")
        recordGate.release()
        await pair.harness.drive(.resume(generation: 1))
        _ = await valueWithinHangBound(action)
        await pair.expectClean("after the floor's case")
    }

    @Test("#953 S-2: the freeze callers are answered by generation, then arrival: an older generation whose caller arrived later is answered first")
    func freezeAnswersByGenerationThenArrival() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-order", clock: clock)
        _ = await coreJoin(pair, "p1", "c1")
        let recordGate = WatermarkGate()
        defer { recordGate.release() }
        pair.harness.armedRecordGate.arm(recordGate)
        let action = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await recordGate.waitUntilEntered("the core's record") else { return }
        // The history is a test's opt-in: production keeps none (Review on #1100).
        await pair.harness.recordFreezeReleasesForTesting()
        // Generation 2 parks first (the earlier `InputID`), then generation 1, which becomes the
        // active one.
        let newer = Task { await coreDrain(pair, 2, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let older = Task { await coreDrain(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }
        #expect(await pair.harness.freezeReleaseGenerationsForTesting().isEmpty)
        recordGate.release()
        let answers = (await valueWithinHangBound(older) ?? nil, await valueWithinHangBound(newer) ?? nil)
        #expect(answers == (.drained, .released), "\(String(describing: answers))")
        #expect(await pair.harness.freezeReleaseGenerationsForTesting() == [1, 2], "answered out of generation order")
        await pair.harness.drive(.resume(generation: 1))
        _ = await valueWithinHangBound(action)
    }

    @Test("A superseded generation's caller is answered false when the work ends, not at its timeout (Review on #948, MF1)")
    func supersededGenerationAnsweredAtWorkEnd() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-superseded",
                                           clock: clock)
        _ = await coreJoin(pair, "p1", "c1")

        let cg = WatermarkGate()
        defer { cg.release() }
        pair.harness.armedRecordGate.arm(cg)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await cg.waitUntilEntered("the core's record") else { return }
        let coreFirst = Task { await coreFreeze(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let coreSecond = Task { await coreFreeze(pair, 2, .seconds(3600)) }
        // Both callers wait before the work ends (Review r2 on #948, MF3).
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }
        cg.release()
        // The answers are the events (Review r2 on #948, MF3): the clock is manual and isn't
        // advanced, so a caller answered only at its timeout never returns, and the hang bound
        // fails the case. A count of results noted in `perform` would run before their steps.
        // The bound waits on a signal, never on the calls themselves (`.ignoresCancel`, so a
        // cancelled wait wouldn't end them; #940's R13): on a timeout the clock is advanced
        // first, which answers both, and only then are they joined (Review r3 on #948).
        let (answered, signal) = AsyncStream<Void>.makeStream()
        let watcher = Task { _ = await coreFirst.value; _ = await coreSecond.value; signal.yield() }
        let answeredAtWorkEnd = await firstSignal(answered, withinSeconds: 30)
        #expect(answeredAtWorkEnd, "every generation's callers answered at the work's end")
        if !answeredAtWorkEnd { clock.advance(by: .seconds(3601)) }
        await watcher.value
        #expect(await pair.harness.barrierWaitersForTesting(on: .freeze) == 0)
        let coreAnswers = (await coreFirst.value, await coreSecond.value)
        await pair.harness.drive(.resume(generation: 2))
        _ = await coreAct.value

        #expect(coreAnswers == (false, true), "core \(coreAnswers)")
        await pair.expectClean("after the superseded freeze")
    }

    @Test("An expired budget with work in flight answers false at once, with no wait armed (Review on #948, MF1)")
    func expiredFreezeBudget() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "freeze-expired",
                                           clock: CoreDiffClock())
        _ = await coreJoin(pair, "p1", "c1")

        let cg = WatermarkGate()
        defer { cg.release() }
        pair.harness.armedRecordGate.arm(cg)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await cg.waitUntilEntered("the core's record") else { return }
        let coreFroze = await coreFreeze(pair, 1, .zero)
        #expect(await pair.harness.barrierWaitersForTesting(on: .freeze) == 0, "no wait armed")
        cg.release()
        await pair.harness.drive(.resume(generation: 1))
        _ = await coreAct.value

        #expect(coreFroze == false, "core \(String(describing: coreFroze))")
        await pair.expectClean("after the expired freeze")
    }

    // The freeze's deadline saturation moved with its timer onto the barrier (#953 W7):
    // `BarrierTests.saturatingDeadlineArithmetic` (SwiftStateTurnsTests) pins it.

    @Test("A stop on an idle land, tick and tickless: one detach, the drain finished, and the caller answered after it (K2-2 commit 1b)", arguments: [true, false])
    func stopOnIdleLand(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "stop-idle-\(tick)")
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.shutdown) }) else {
            Issue.record("the core's stop wasn't answered .done"); return
        }
        // One detach at `.drainFinished`, before the stop's reply (the owner's M10 calls).
        let detaches = await pair.harness.flushed.filter { if case .detachTransport = $0 { true } else { false } }.count
        #expect(detaches == 1, "detaches: \(detaches)")
        let core = await pair.harness.differentialRead().model
        #expect(core.drainPhase == .finished)
        #expect(core.stopPhase == .ended, "the stop's flight returned")
        #expect(core.destructionFinished)
        await pair.expectClean("after the stop")
    }

    @Test("A freeze and a drain both waiting on one held tick record: the tick's end answers the freeze at the work count's zero (closed: the land is draining, #730), then the drain goes on and finishes, in that one step (plan §13.1; Review r1 on #969). The order inside the step can't be seen from outside on the core: the reply goes out after the step")
    func freezeAndDrainWaitOnOneTick() async throws {
        let pair = try await TracePair.make("freeze-drain-tick")
        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        guard await coreHold.waitUntilEntered("the core's tick record") else { return }
        let freeze = Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(3600))) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        await pair.harness.markDraining(cause: .forceShutdown)
        await pair.harness.drive(.drainStart)
        let waiting = await pair.harness.differentialRead().model
        let waitingFreezes = await pair.harness.freezeWaitsForTesting(generation: 1)
        #expect(waiting.drainPhase == .waitingForTick && waitingFreezes == 1, "\(waiting.drainPhase), \(waitingFreezes)")
        coreHold.release()
        // Answered at the work count's zero; the land is draining, so closed comes first (#730).
        guard case .success(.frozen(.closed(nil)))? = await resultWithinHangBound(freeze) else { Issue.record("the freeze wasn't answered closed"); return }
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished"); return }
        let after = await pair.harness.differentialRead().model
        #expect(await pair.harness.barrierWaitersForTesting(on: .freeze) == 0)
        #expect(after.ticksInFlight == 0 && after.drainPhase == .finished)
    }

    @Test("A tick or sync from before the drain's epoch bump is a no-op on the core, delivered mid-drain (the drain waits for a tick held at its record, the port still attached): no step, no call to the port, the model unchanged (M5, plan §13.1)")
    func staleTickDueAfterDrainStart() async throws {
        let pair = try await TracePair.make("stale-epoch")
        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        guard await coreHold.waitUntilEntered("the core's tick record") else { return }
        let epochBefore = await pair.harness.differentialRead().model.loopEpoch
        // A drain that starts with a tick in flight: the flag first, then the owner's
        // `.drainStart`, as a land failure's teardown sends it (the failure itself would also
        // mute the sync, so only the flag is set here; no player is joined).
        await pair.harness.markDraining(cause: .forceShutdown)
        await pair.harness.drive(.drainStart)
        let draining = await pair.harness.differentialRead().model
        #expect(draining.loopEpoch == epochBefore &+ 1, "the drain start bumps the epoch")
        #expect(draining.drainPhase == .waitingForTick, "the drain waits for the held tick: \(draining.drainPhase)")
        let before = CoreDiffDigest(await pair.harness.differentialRead())
        pair.coreTrace.clear()

        // A sync and a tick that the replaced loops sent before the bump. A sync step doesn't
        // read the drain flag, so only the epoch keeps this one from reaching the port; the
        // tick's step would also stop at `tickStart`'s drain check.
        await pair.harness.drive(.syncDue(now: ContinuousClock.now, tickDeadline: nil, foldPending: false, epoch: epochBefore))
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil, epoch: epochBefore))
        #expect(pair.coreTrace.all.isEmpty, "a stale loop input reached the port: \(pair.coreTrace.all)")
        let after = CoreDiffDigest(await pair.harness.differentialRead())
        #expect(after == before, "differ in \(after.differingFields(from: before))")

        coreHold.release()
        // `.drainFinished`'s step itself, not the port's call before it (Review r1 on #969).
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the core's drain never ended: \(pair.coreTrace.all)"); return }
        #expect(await pair.harness.differentialRead().model.drainPhase == .finished)
    }

    /// A tickless core with a recorder, `p1` joined, and an action whose batch is
    /// held at its record: work in flight, and the input drain busy, so a `.shutdown` queues its
    /// item behind it.
    private func heldTicklessBatch(_ name: String, coreTransport: CoreDiffTraceTransport? = nil) async -> (CoreDiffPair, WatermarkGate, Task<CoreDiffActionResult, Never>)? {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), name, records: true, coreTransport: coreTransport)
        guard let first = await valueWithinHangBound(Task { await coreJoin(pair, "p1", "c1") }) else { Issue.record("the core's join never returned"); return nil }
        guard case .joined(allowed: true, _) = first else { Issue.record("the core's join: \(first)"); return nil }
        let hold = WatermarkGate()
        pair.harness.armedRecordGate.arm(hold)
        let action = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        guard await hold.waitUntilEntered("the action's batch record") else { hold.release(); return nil }
        return (pair, hold, action)
    }

    @Test("A land failure in a query step tears the land down on the core (Review r1 on #969, MF2): a .syncTurnNow whose sync phase re-enters fails the land, the port hears landDidFail, then onLandDestroyed, and the drain finishes; a first stop after it is answered at once (MF1 (b))")
    func queryStepFailureTearsDown() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "query-fail")
        let source = try #require(pair.source)
        let coreTrace = CoreDiffTrace()
        let corePort = CoreDiffTraceTransport(coreTrace)
        corePort.armReentry(source)
        _ = await pair.harness.syncTurnNow(via: corePort, reason: .syncNow)
        guard await coreTrace.waitFor("onLandDestroyed") else { Issue.record("the core's teardown never reached the port: \(coreTrace.all)"); return }
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the core's drain never finished"); return }
        let teardown: (String) -> Bool = { $0.hasPrefix("landDidFail") || $0 == "onLandDestroyed" }
        #expect(coreTrace.all.filter(teardown).count == 2, "\(coreTrace.all)")

        // MF1 (b): the failure's drain has finished; a first stop joins it and returns at once.
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.shutdown) }) else {
            Issue.record("the stop after the failure's drain wasn't answered"); return
        }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drained) == 0)
    }

    @Test("A tickless [join, shutdown] batch whose join report is refused emits the failure's teardown, not an ordinary drain start (Review r1 on #969, MF3): the teardown runs before the stop goes on, which then joins it")
    func shutdownBatchThatFailsTheLand() async throws {
        let trace = CoreDiffTrace()
        let port = CoreDiffTraceTransport(trace)
        guard let (pair, hold, action) = await heldTicklessBatch("batch-fails", coreTransport: port) else { return }
        defer { hold.release() }
        let source = try #require(pair.source)
        // The batch's join report re-enters: `failLand` runs in the batch, before its
        // `completeShutdownTurn`.
        port.armReportReentry(source)
        let joined = Task { await coreJoin(pair, "p2", "c2") }
        guard await pair.harness.waitForInputs(named: "join", count: 2) else { return }
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.pendingItems.count == 2, "the join and the shutdown wait for one batch")
        hold.release()
        guard await valueWithinHangBound(action) != nil, await valueWithinHangBound(joined) != nil else { Issue.record("the action or the join never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered .done"); return }
        #expect(trace.all.contains("re-enter submitSyncStream from the report"), "\(trace.all)")
        let flushed = await pair.harness.flushed
        let teardowns = flushed.filter { if case .failureTeardown = $0 { true } else { false } }.count
        let starts = flushed.filter { if case .drainStarting = $0 { true } else { false } }.count
        #expect(teardowns == 1 && starts == 0, "the failure's teardown, not a stop's drain start: teardowns \(teardowns), starts \(starts)")
        // The port hears of the failure, then of the end, once.
        let teardown = trace.all.filter { $0.hasPrefix("landDidFail") || $0 == "onLandDestroyed" }
        #expect(teardown.count == 2 && teardown.first?.hasPrefix("landDidFail") == true && teardown.last == "onLandDestroyed", "\(trace.all)")
        // The report's refusal comes first, then the teardown (Review on #1089): `landDidFail`
        // follows the batch's report, not a step that ran before it.
        let report = trace.all.firstIndex { $0.hasPrefix("noteJoinInputsConsumed") }
        let failed = trace.all.firstIndex { $0.hasPrefix("landDidFail") }
        #expect(report != nil && failed != nil && report! < failed!, "the report, then landDidFail: \(trace.all)")
        #expect(await pair.harness.differentialRead().failure?.kind == .keeperReentry)
    }

    @Test("A drain that overtakes a queued tickless shutdown moves the stop on (Review r1 on #969, MF5, m8): the shutdown item is dropped, never applied, and the stop drains with the failure's drain and returns")
    func drainOvertakesQueuedShutdown() async throws {
        guard let (pair, hold, action) = await heldTicklessBatch("overtake") else { return }
        defer { hold.release() }
        let source = try #require(pair.source)
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        let queued = await pair.harness.differentialRead().model
        #expect(queued.stopPhase == .awaitingShutdownTurn && queued.pendingItems.count == 1, "\(queued.stopPhase), \(queued.pendingItems.count)")
        // A failure outside the batch: a sync-only turn whose sync phase re-enters. Its port is
        // the bound requester, so the drain's notify (T8b) reaches it and is held there.
        let trace = CoreDiffTrace()
        let port = CoreDiffTraceTransport(trace)
        let notifyHold = WatermarkGate()
        defer { notifyHold.release() }
        port.destroyedHold.arm(notifyHold)
        port.armReentry(source)
        _ = await pair.harness.syncTurnNow(via: port, reason: .syncNow)
        guard await notifyHold.waitUntilEntered("the drain's onLandDestroyed") else { return }
        let mid = await pair.harness.differentialRead().model
        #expect(!mid.shutdownTurnApplied, "the drain dropped the shutdown item before its turn")
        #expect(mid.stopPhase == .draining, "the stop moved on with the drain before its end: \(mid.stopPhase)")
        let midStops = await pair.harness.barrierWaitersForTesting(on: .drained)
        #expect(mid.pendingItems.isEmpty && midStops == 1, "\(mid.pendingItems.count), \(midStops)")
        notifyHold.release()
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered .done"); return }
        let after = await pair.harness.differentialRead().model
        #expect(after.stopPhase == .ended && after.drainPhase == .finished && !after.shutdownTurnApplied, "\(after.stopPhase), \(after.drainPhase)")
        // The earlier batch's caller gets its result once its record is released.
        hold.release()
        guard let result = await valueWithinHangBound(action) else { Issue.record("the held batch's action wasn't answered"); return }
        // Applied before its record was held: the failure came after, so it keeps its result.
        #expect(result == .completed(2), "\(result)")
    }

    @Test("A freeze still waiting for held work when the stop arrives is answered closed by the stop's end of the freeze, and its table and timer are emptied (Review r1 on #969: endDebugFreezeForShutdown's waiters)")
    func stopAnswersAWaitingFreeze() async throws {
        guard let (pair, hold, action) = await heldTicklessBatch("stop-freeze") else { return }
        defer { hold.release() }
        let freeze = Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(3600))) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 1, "the freeze waits for the held batch")
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard case .success(.frozen(.closed(nil)))? = await resultWithinHangBound(freeze) else { Issue.record("the waiting freeze wasn't answered closed"); return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .freeze) == 0)
        hold.release()
        guard await valueWithinHangBound(action) != nil else { Issue.record("the action never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered .done"); return }
        #expect(await pair.harness.differentialRead().coreWaitsLeft == 0, "no core wait is left")
        #expect(await pair.harness.liveDeadlines == 0, "the freeze's timer was ended with its wait")
    }

    /// A tickless core with `p1` joined and an action held at its record, so the freeze's work
    /// stays in flight.
    private func heldAction(_ name: String, records: Bool = false) async -> (CoreDiffPair, WatermarkGate, Task<CoreDiffActionResult, Never>)? {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), name, records: records)
        _ = await coreJoin(pair, "p1", "c1")
        let cg = WatermarkGate()
        pair.harness.armedRecordGate.arm(cg)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await cg.waitUntilEntered("the core's record") else { cg.release(); return nil }
        return (pair, cg, coreAct)
    }

    /// A drain refused at admission changed nothing: the land isn't frozen, no generation is in
    /// effect, and no caller waits.
    private func expectNotFrozenAgain(_ pair: CoreDiffPair, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let core = await pair.harness.differentialRead().model
        let freezes = await pair.harness.barrierWaitersForTesting(on: .freeze)
        #expect(!core.debugFrozen && core.debugActiveGeneration == nil && freezes == 0,
                "core: frozen \(core.debugFrozen), generation \(String(describing: core.debugActiveGeneration)), waits \(freezes)", sourceLocation: sourceLocation)
    }

    @Test("A drain resolved by the resume keeps its released answer when the stop commits before the woken caller returns: decided in the resume's step (Review r1 and r2 on #987, should)")
    func resumeDecidesBeforeTheStop() async throws {
        guard let (pair, cg, coreAct) = await heldAction("resume-then-stop") else { return }
        defer { cg.release() }
        // The resume answers in its step; the stop, queued behind the held action, then steps
        // before the answer is read.
        let coreDrainTask = Task { await coreDrain(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        await pair.harness.drive(.resume(generation: 1))
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.shutdownRequested, "the core's stop hasn't committed")
        guard let coreOutcome = await valueWithinHangBound(coreDrainTask) ?? nil else { Issue.record("the core's drain wasn't answered"); return }
        #expect(coreOutcome == .released, "core \(coreOutcome)")

        cg.release()
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    @Test("A drain still waiting for held work when the stop ends its freeze answers closed, not timed out or released (#730 gap 1)")
    func stopEndsAWaitingDrainAsClosed() async throws {
        guard let (pair, cg, coreAct) = await heldAction("stop-drain-closed") else { return }
        defer { cg.release() }
        let coreDrain = Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(3600))) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }

        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard case .success(.frozen(let coreOutcome))? = await resultWithinHangBound(coreDrain) else { Issue.record("the core's drain wasn't answered"); return }
        #expect(coreOutcome == .closed(nil), "core \(coreOutcome)")
        #expect(await pair.harness.differentialRead().model.shutdownRequested)

        cg.release()
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    @Test("A drain whose generation a newer freeze replaced answers released once the work ends, and the newer one drained (#730 gap 1)")
    func newerFreezeReleasesAWaitingDrain() async throws {
        guard let (pair, cg, coreAct) = await heldAction("drain-replaced") else { return }
        defer { cg.release() }
        let coreOld = Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(3600))) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let coreNew = Task { try await pair.harness.call(.freeze(generation: 2, timeout: .seconds(3600))) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }

        cg.release()
        guard case .success(.frozen(let coreOldOutcome))? = await resultWithinHangBound(coreOld),
              case .success(.frozen(let coreNewOutcome))? = await resultWithinHangBound(coreNew) else {
            Issue.record("a core drain wasn't answered"); return
        }
        #expect(coreOldOutcome == .released, "core \(coreOldOutcome)")
        #expect(coreNewOutcome == .drained, "core \(coreNewOutcome)")
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
        await pair.harness.drive(.resume(generation: 2))
        await pair.expectClean("after the resume")
    }

    @Test("A superseded generation's deadline answers released, not timed out: generation 1's short budget passes while generation 2 waits (Review on #987, MF1)")
    func supersededDeadlineAnswersReleased() async throws {
        let clock = CoreDiffClock()
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "superseded-deadline",
                                           clock: clock)
        _ = await coreJoin(pair, "p1", "c1")
        let cg = WatermarkGate()
        defer { cg.release() }

        // Generation 1's budget passes on the manual clock once generation 2 waits too.
        pair.harness.armedRecordGate.arm(cg)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 1, fails: false), "p1", "c1") }
        guard await cg.waitUntilEntered("the core's record") else { return }
        let coreOld = Task { await coreDrain(pair, 1, .seconds(1)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let coreNew = Task { await coreDrain(pair, 2, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }
        clock.advance(by: .seconds(2))
        guard let coreOldOutcome = await valueWithinHangBound(coreOld) ?? nil else { Issue.record("generation 1's core drain wasn't answered"); return }
        cg.release()
        guard let coreNewOutcome = await valueWithinHangBound(coreNew) ?? nil else { Issue.record("generation 2's core drain wasn't answered"); return }
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the core's action never returned"); return }
        await pair.harness.drive(.resume(generation: 2))

        #expect(coreOldOutcome == .released, "generation 1: core \(coreOldOutcome)")
        #expect(coreNewOutcome == .drained, "generation 2: core \(coreNewOutcome)")
        await pair.expectClean("after the resume")
    }

    @Test("A drain that arrives while the stop waits for the tick in flight is refused closed at admission, with the tick still held: no freeze, no generation, no wait (Review on #987, MF2 (a); r1 MF)")
    func drainInTheStopsTickWindowAnswersClosed() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "stop-window-tick", records: true)
        _ = await coreJoin(pair, "p1", "c1")
        let coreHold = WatermarkGate()
        defer { coreHold.release() }

        // A tick held at its record, the stop waiting for it, then the drain.
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        guard await coreHold.waitUntilEntered("the core's tick record") else { return }
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.stopPhase == .waitingForTick)
        // Answered at once, the tick still held. A zero budget: a drain admitted past the refusal
        // answers timed out at once, frozen, so a mutant fails on the value, not at the hang
        // bound (Review r2 on #987).
        guard let coreOutcome = await valueWithinHangBound(Task { await coreDrain(pair, 1, .zero) }) ?? nil else {
            Issue.record("the core's drain wasn't answered at admission"); return
        }
        #expect(coreOutcome == .closed(nil), "core \(coreOutcome)")
        try await expectNotFrozenAgain(pair)

        coreHold.release()
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    @Test("A drain that arrives after a tickless stop queued its shutdown is refused closed at admission, with the work still held: no freeze, no generation, no wait (Review on #987, MF2 (a); r1 MF)")
    func drainAfterTheTicklessStopAnswersClosed() async throws {
        guard let (pair, cg, coreAct) = await heldAction("stop-window-tickless") else { return }
        defer { cg.release() }
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        // A zero budget, as in the tick window case: an admitted drain answers at once, frozen.
        guard let coreOutcome = await valueWithinHangBound(Task { await coreDrain(pair, 1, .zero) }) ?? nil else {
            Issue.record("the core's drain wasn't answered at admission"); return
        }
        #expect(coreOutcome == .closed(nil), "core \(coreOutcome)")
        try await expectNotFrozenAgain(pair)

        cg.release()
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    @Test("A superseded generation still parked when the stop ends the active one answers closed, as the active one does (Review on #987, MF2 (b))")
    func stopEndsASupersededDrainAsClosed() async throws {
        guard let (pair, cg, coreAct) = await heldAction("stop-superseded") else { return }
        defer { cg.release() }
        let coreOld = Task { await coreDrain(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let coreNew = Task { await coreDrain(pair, 2, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 2) else { return }

        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard let coreOldOutcome = await valueWithinHangBound(coreOld) ?? nil, let coreNewOutcome = await valueWithinHangBound(coreNew) ?? nil else {
            Issue.record("a core drain wasn't answered"); return
        }
        #expect(coreOldOutcome == .closed(nil), "generation 1: core \(coreOldOutcome)")
        #expect(coreNewOutcome == .closed(nil), "generation 2: core \(coreNewOutcome)")

        cg.release()
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        await pair.expectClean("after the stop")
    }

    @Test("A land failure while a drain waits for held work: the drain answers closed with that failure once the work ends (Review on #987: a failure doesn't wake a parked drain)")
    func failureWhileTheDrainWaitsAnswersClosedWithIt() async throws {
        guard let (pair, cg, coreAct) = await heldAction("drain-failure", records: true) else { return }
        defer { cg.release() }
        let coreDrainTask = Task { await coreDrain(pair, 1, .seconds(3600)) }
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }

        // A sync stream's re-entering draft factory fails the land when its record is built (the
        // land records); its step isn't held behind the action's record.
        let source = try #require(pair.source)
        await pair.harness.drive(.syncStreamDraft([outputDraft(7, reentering: source)], outsideTurn: false))
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure != nil, "core \(String(describing: coreFailure))")
        // Kept as is: the failure wakes no parked drain; the work's end answers it.
        #expect(await pair.harness.freezeWaitsForTesting(generation: 1) == 1, "the core's drain still waits")

        cg.release()
        guard let coreOutcome = await valueWithinHangBound(coreDrainTask) ?? nil else { Issue.record("the core's drain wasn't answered"); return }
        #expect(coreOutcome == .closed(coreFailure), "core \(coreOutcome)")
        guard await valueWithinHangBound(coreAct) != nil else { Issue.record("the held action never returned"); return }
    }

    /// `doneStartingLoops`: `.done` through the owner's `.initializeDone` (autoStartLoops), the
    /// other call site of `beginStopAfterInitialization` (Review r2 on #969).
    enum InitializationEnd: String, CaseIterable, Sendable { case done, doneStartingLoops, failed, abandonedByDrain }

    @Test("A stop that arrives during the initialization waits for its end, however it ends (Review r1 on #969, MF4, m11): parked apart from the drain's callers, so a drain that finishes first doesn't answer it, and answered once the initialization ended", arguments: InitializationEnd.allCases)
    func stopDuringTheInitializationWaitsForIt(_ end: InitializationEnd) async throws {
        let shape = end == .failed
            ? CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, initializeRefuses: true)
            : CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "stop-init-\(end.rawValue)", initializes: false, autoStartLoops: end == .doneStartingLoops)
        let gate = WatermarkGate()
        defer { gate.release() }
        defer { CoreDiffInitGates.set(pair.landID, nil) }
        // A failing initialization has no resolver to hold: the stop comes before `.initialize`.
        if end != .failed {
            CoreDiffInitGates.set(pair.landID, gate)
            await pair.harness.drive(.initialize)
            guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }
        }
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        let parked = await pair.harness.differentialRead().model
        let parkedWaits = (await pair.harness.barrierWaitersForTesting(on: .stopAfterInitialization), await pair.harness.barrierWaitersForTesting(on: .drained))
        #expect(parkedWaits == (1, 0), "\(parkedWaits)")
        switch end {
        case .done, .doneStartingLoops:
            gate.release()
        case .failed:
            await pair.harness.drive(.initialize)
        case .abandonedByDrain:
            // A drain started and finished during the resolvers, as a land failure's teardown
            // sends it; the initializer is still held after it.
            await pair.harness.markDraining(cause: .forceShutdown)
            await pair.harness.drive(.drainStart)
            guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished"); return }
            let held = await pair.harness.differentialRead().model
            let heldWaits = (await pair.harness.barrierWaitersForTesting(on: .stopAfterInitialization), await pair.harness.barrierWaitersForTesting(on: .drained))
            #expect(heldWaits == (1, 0), "the stop waits for the initialization, not the drain: \(heldWaits)")
            #expect(!held.didInitialize, "the initializer is still held")
            gate.release()
        }
        // The initialization's last step begins the parked stop: read right after it, so a stop
        // left parked fails here, not at the hang bound (m11's never-begins reading).
        let lastStep = switch end {
        case .failed: "initialize"
        case .doneStartingLoops: "initializeDone"
        case .done, .abandonedByDrain: "initializeResolved"
        }
        guard await pair.harness.waitForInputs(named: lastStep, count: 1) else { return }
        let begun = await pair.harness.differentialRead().model
        // Every end begins the stop (`admitStop`); after a finished drain its arm 1 joins that
        // drain and is answered in the same step.
        #expect(await pair.harness.barrierWaitersForTesting(on: .stopAfterInitialization) == 0, "the stop is still parked")
        #expect(begun.stopPhase != .notStarted, "the stop wasn't begun: \(begun.stopPhase)")
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered after the initialization"); return }
        let after = await pair.harness.differentialRead().model
        let expectedPhase: InitializationPhase = switch end {
        case .done, .doneStartingLoops: .done
        case .failed: .failed
        case .abandonedByDrain: .abandonedByDrain
        }
        #expect(after.initializationPhase == expectedPhase, "\(after.initializationPhase)")
        let waitsLeft = await pair.harness.barrierWaitersForTesting()
        #expect(waitsLeft == 0 && after.drainPhase == .finished, "\(waitsLeft), \(after.drainPhase)")
    }

    @Test("A failed initialization's drain runs to its end on the core: no destroy handler, the drain finished, and a stop after it answered at once (Review r1 on #969)")
    func failedInitializationDrainFinishes() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, initializeRefuses: true)
        let pair = await CoreDiffPair.make(shape, "init-fail-drain", initializes: false)
        await pair.harness.drive(.initialize)
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the failed initialization's drain never finished"); return }
        let model = await pair.harness.differentialRead().model
        #expect(model.drainPhase == .finished && model.destructionFinished, "\(model.drainPhase)")
        // `drainAfterTicks` skips the handlers on a failed initialization (#104): no destroy
        // resolver or AfterFinalize effect came back.
        let seen = await pair.harness.inputsSeen
        #expect(!seen.contains("destroyHandlerResolved") && !seen.contains("afterFinalizeReturned"), "\(seen)")
        #expect(!(model.state as! CoreDiffState).log.contains("destroyWhenEmpty") && !(model.state as! CoreDiffState).log.contains("finalize"), "a destroy handler ran: \((model.state as! CoreDiffState).log)")
        #expect(await pair.harness.destroyHandlerOutputsDropped() == 0)
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.shutdown) }) else {
            Issue.record("the stop after the drain wasn't answered"); return
        }
    }

    @Test("A failed initialization that also failed the land (OnInitialize's validate re-enters, then throws) tears down by the failure: one .failureTeardown, no ordinary drain start, no destroy handler, and the land's failure a keeper re-entry (Review r3 on #969, MF)")
    func failedInitializationThatFailedTheLand() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, initializeRefuses: true)
        let pair = await CoreDiffPair.make(shape, "init-fail-reentry", initializes: false)
        let source = try #require(pair.source)
        defer { CoreDiffHandlerReentry.clear(pair.landID) }
        // The hook is one-shot, keyed by the land ID.
        CoreDiffHandlerReentry.register(pair.landID) { [source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: validate's re-entry the sentinel refuses
        }
        await pair.harness.drive(.initialize)
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the core's drain never finished"); return }
        let flushed = await pair.harness.flushed
        let teardowns = flushed.filter { if case .failureTeardown = $0 { true } else { false } }.count
        let starts = flushed.filter { if case .drainStarting = $0 { true } else { false } }.count
        #expect(teardowns == 1 && starts == 0, "the failed initialization claimed an ordinary drain: teardowns \(teardowns), starts \(starts)")
        let model = await pair.harness.differentialRead().model
        #expect(model.initializationPhase == .failed && model.drainPhase == .finished, "\(model.initializationPhase), \(model.drainPhase)")
        #expect(!(model.state as! CoreDiffState).log.contains("destroyWhenEmpty") && !(model.state as! CoreDiffState).log.contains("finalize"), "a destroy handler ran: \((model.state as! CoreDiffState).log)")
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
    }

    @Test("T8b on the core: a land with no transport tells its bound requester that it was destroyed, and the requester is cleared after (Review r1 on #969)")
    func boundRequesterHearsTheDestruction() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "t8b")
        let trace = CoreDiffTrace()
        let port = CoreDiffTraceTransport(trace)
        _ = await pair.harness.syncTurnNow(via: port, reason: .syncNow)
        #expect(await pair.harness.hasBoundRequester(), "the sync-only turn bound its port")
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.shutdown) }) else {
            Issue.record("the stop wasn't answered"); return
        }
        #expect(trace.all.filter { $0 == "onLandDestroyed" }.count == 1, "\(trace.all)")
        #expect(await !pair.harness.hasBoundRequester(), "cleared at the drain's end")
    }

    @Test("A stale-epoch .tickDue on an open tick land after the initialization's .startLoops is a no-op; the current epoch's runs (Review r1 on #969, m2)")
    func staleTickDueOnAnOpenLand() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "stale-open", initializes: false, autoStartLoops: true)
        await pair.harness.drive(.initialize)
        guard await pair.harness.waitForInputs(named: "initializeDone", count: 1) else { return }
        let current = await pair.harness.differentialRead().model.loopEpoch
        #expect(current > 0, "the initialization's finish bumped the epoch")
        let before = (await pair.harness.differentialRead().model.state as! CoreDiffState).log
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil, epoch: current &- 1))
        #expect((await pair.harness.differentialRead().model.state as! CoreDiffState).log == before, "a stale tick ran")
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil, epoch: current))
        #expect((await pair.harness.differentialRead().model.state as! CoreDiffState).log == before + ["tick"])
    }

    @Test("A second stop joins the first and is answered with it, and a third after the drain finished is answered at once, on the core (K2-2 commit 1b; Review r1 on #969, MF1 (a))")
    func secondStopJoins() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "stop-twice")
        let hold = WatermarkGate()
        defer { hold.release() }
        pair.harness.armedDrainStartGate.arm(hold)
        let drainSteps = await pair.harness.steppedCount("inputDrainDue")
        let first = Task { try await pair.harness.call(.shutdown) }
        // The stop's own step only queues `.inputDrainDue` (`stopBegin`'s tickless arm); that
        // step applies the shutdown turn, and its end resumes the stop into its drain. Read right
        // after it, so a stop left waiting for its turn fails here, not at the hang bound
        // (Review r3 on #969, m8's narrowed reading; the step named, Review on #983).
        guard await pair.harness.waitForInputs(named: "inputDrainDue", count: drainSteps + 1) else { return }
        let resumed = await pair.harness.differentialRead().model
        #expect(resumed.shutdownTurnApplied && resumed.stopPhase == .draining, "the stop didn't move on after its shutdown turn: applied \(resumed.shutdownTurnApplied), \(resumed.stopPhase)")
        guard await hold.waitUntilEntered("the drain's start") else { return }
        let second = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 2) else { return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drained) == 2, "both stops wait for the one drain")
        hold.release()
        // `.drainFinished`'s step answers both: read right after it, so a lost answer fails
        // here, not at the hang bound (mutant m6 at db097c23).
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished"); return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drained) == 0, "the drain's end left its callers waiting")
        for (name, stop) in [("first", first), ("second", second)] {
            guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the \(name) stop wasn't answered .done"); return }
        }
        #expect(await pair.harness.differentialRead().model.drainPhase == .finished)
        // A late stop: the flight has returned, so it is answered at once, not parked. Read
        // right after its step, so a parked stop fails here, not at the hang bound.
        let third = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 3) else { return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drained) == 0, "the late stop was parked")
        guard case .success(.done)? = await resultWithinHangBound(third) else {
            Issue.record("the stop after the drain wasn't answered"); return
        }
        let after = await pair.harness.differentialRead().model
        let afterStops = await pair.harness.barrierWaitersForTesting(on: .drained)
        #expect(afterStops == 0 && after.stopPhase == .ended, "\(afterStops), \(after.stopPhase)")
        #expect(await pair.harness.flushed.filter { if case .drainStarting = $0 { true } else { false } }.count == 1, "one drain")
    }

    @Test("The shutdown turn, held before the drain starts (the drain-start gate): the players cleared, nothing queued, the drain flag set and no destroy handler run; then the drain ends (K2-2 commit 1b)")
    func shutdownTurnHeldBeforeTheDrain() async throws {
        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "stop-turn-held")
        _ = await coreJoin(pair, "p1", "c1")
        await pair.expectClean("after the join")

        // The core's stop runs the shutdown turn and asks the owner for the drain's start in one
        // step: the owner's start, held, holds the land after the turn and before the drain.
        pair.harness.armedDrainStartGate.arm(coreHold)
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await coreHold.waitUntilEntered("the core's drain start") else { return }
        let coreHeld = await pair.digest()
        // The stop's caller waits on the barrier's `.drained`, answered by `.drainFinished`.
        #expect(await pair.harness.barrierWaitersForTesting(on: .drained) == 1, "the core's stop caller waits for the drain")
        #expect(coreHeld.players.isEmpty && coreHeld.pendingSequences.isEmpty && coreHeld.isDraining, "\(coreHeld)")
        let heldLog = coreHeld.log
        #expect(!(await pair.harness.differentialRead().model.destroyHandlersStarted), "the destroy runs after the turn")

        coreHold.release()
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        let coreDone = await pair.digest()
        #expect(coreDone.log.count >= heldLog.count, "\(heldLog) → \(coreDone.log)")
        #expect(await pair.harness.differentialRead().model.drainPhase == .finished)
        #expect(await pair.harness.differentialRead().model.destructionFinished)
    }

    @Test("#512 as today (P11-1): on a tick land, a leave queued while the stop waits for the tick held at its record is dropped by the shutdown turn: no OnLeave, its caller returns, and the shutdown frame holds only \"shutdown\" (#512's fix flips this)")
    func shutdownDropsQueuedLeave512() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "stop-512", records: true)
        let source = try #require(pair.source)
        _ = await coreJoin(pair, "p1", "c1")
        _ = await coreJoin(pair, "p2", "c2")
        await pair.expectClean("after the joins")
        let coreHold = WatermarkGate()
        defer { coreHold.release() }

        // A tick held at its record, the stop waiting for it, then the leave, stepped while the
        // stop waits.
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        guard await coreHold.waitUntilEntered("the core's tick record") else { return }
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        let coreLeaveTask = Task { await coreLeave(pair, "p1", "c1") }
        guard await pair.harness.waitForInputs(named: "leave", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.pendingItems.count == 1, "the leave is queued behind the stop")

        coreHold.release()
        // The tick's end moves the stop on in its own step: read right after it, so a stop left
        // waiting fails here, not at the hang bound (mutant m5 at db097c23).
        guard await pair.harness.waitForInputs(named: "tickRecordTaken", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.stopPhase != .waitingForTick, "the tick's end didn't move the stop on")
        guard let coreLeft = await valueWithinHangBound(coreLeaveTask) else {
            Issue.record("the leave never returned"); return
        }
        #expect(coreLeft == "done", "core \(coreLeft)")
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }

        let coreDone = await pair.digest()
        #expect(!coreDone.log.contains { $0.hasPrefix("leave:") }, "#512 as today: no OnLeave for the dropped leave: \(coreDone.log)")
        let recorder = try #require(await source.getReevaluationRecorder())
        let coreLast = await recorder.getAllFrames().last?.lifecycleEvents.map(\.kind) ?? []
        #expect(coreLast == ["shutdown"], "the shutdown frame: core \(coreLast)")
    }

    @Test("A tickless batch's record in flight when the stop arrives (plan §13.2.1): the batch counts in no tick, so nothing waits for it; once the record is taken its caller gets its result, then the shutdown turn and the drain run")
    func ticklessRecordInFlightAtDrainStart() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "stop-record-tickless", records: true)
        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        // A join's batch, held at its record.
        pair.harness.armedRecordGate.arm(coreHold)
        let coreJoined = Task { await coreJoin(pair, "p1", "c1") }
        guard await coreHold.waitUntilEntered("the core's batch record") else { return }
        #expect(await pair.harness.differentialRead().model.ticksInFlight == 0, "a tickless batch counts in no tick")

        // The stop, queued behind the held batch.
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        #expect(await pair.harness.differentialRead().model.drainPhase == .notStarted, "the core's drain waits for the shutdown turn")

        coreHold.release()
        guard let coreJoin = await valueWithinHangBound(coreJoined) else {
            Issue.record("the join never returned"); return
        }
        guard case .joined(allowed: true, _) = coreJoin else { Issue.record("the held batch's caller: \(coreJoin)"); return }
        // The shutdown turn sets the drain flag before any drain runs; the stop must still ask
        // for one. Read right after the turn's record (the second `.recordTaken`), so a stop that took the flag for a drain
        // fails here, not at the hang bound (mutant m7 at db097c23).
        guard await pair.harness.waitForInputs(named: "recordTaken", count: 2) else { return }
        #expect(await pair.harness.differentialRead().model.drainRequested, "the shutdown turn's flag was taken for a drain in progress")
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        #expect(await pair.harness.differentialRead().model.drainPhase == .finished)
        await pair.expectClean("after the stop")
    }

    @Test("A shutdown while frozen (P11-2): the freeze ends first, so the held action re-enters behind the shutdown item and gets .landClosed, and the held server input is never applied")
    func shutdownWhileFrozenDropsHeldIntakes() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:stop-frozen:\(UUID().uuidString)"
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        // Joined, frozen, and a server input held by the freeze, on the source before the twin
        // copies it (the core has no server-input entry of its own yet).
        await source.awaitInitialization()
        _ = try await source.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        // The join's work ends when its turn answers it; its drain ends after, and the twin
        // copies only an idle keeper.
        await source.waitForInFlightWorkForTesting()
        await source.waitForInputDrainIdleForTesting()
        #expect(await source.debugFreeze(generation: 1, timeout: .seconds(5)))
        guard case .accepted = await source.submitServerInput(CoreDiffServerInput(n: 9)) else { Issue.record("not accepted"); return }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(), clock: CoreDiffClock())
        await harness.start()
        let pair = CoreDiffPair(harness: harness, landID: landID, source: source)
        let coreHeldCount = await harness.differentialRead().model.serverInputsHeldWhileFrozen.count
        #expect(coreHeldCount == 1, "the core holds \(coreHeldCount) server inputs")

        // An action held at the freeze.
        let (coreHeld, coreProbe) = probeEvents("input-held-frozen")
        await harness.setProbe(coreProbe)
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        guard await firstWithinHangBound(coreHeld) else { Issue.record("the core's action was never held"); return }
        await harness.setProbe(nil)

        guard case .success(.done)? = await resultWithinHangBound(Task { try await harness.call(.shutdown) }) else {
            Issue.record("the core's stop wasn't answered .done"); return
        }
        guard let coreResult = await valueWithinHangBound(coreAct) else {
            Issue.record("the held action never returned"); return
        }
        // The result keeps the error's type only: `.landClosed` is a `LandInputRejection`.
        #expect(coreResult == .failed(nil, "LandInputRejection"), "the held action re-enters behind the shutdown: \(coreResult)")
        let core = await harness.differentialRead().model
        #expect(!core.diffState.log.contains("input:9") && !core.diffState.log.contains("action:2"), "\(core.diffState.log)")
        #expect(core.serverInputsHeldWhileFrozen.isEmpty && !core.debugFrozen && core.debugInFlightWork == 0,
                "held \(core.serverInputsHeldWhileFrozen.count), frozen \(core.debugFrozen), work \(core.debugInFlightWork)")
        #expect(core.drainPhase == .finished, "drain phase \(core.drainPhase)")
        await pair.expectClean("after the stop")
    }

    @Test("A drain in the stop's window before its shutdown turn applies, on a land whose freeze held a server input, is refused closed, so its resume can't put the held input back ahead of the drain: the input is never applied (Review r1 and r2 on #987, MF)")
    func drainBeforeTheShutdownTurnKeepsHeldInputsOut() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:stop-frozen-redrain:\(UUID().uuidString)"
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        // As P11-2: joined, frozen as generation 1, and a server input held by the freeze, on
        // the source before the twin copies it (the core has no server-input entry).
        await source.awaitInitialization()
        _ = try await source.joinReportingAdmission(session: session("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), services: LandServices(), admitThroughTransport: false)
        await source.waitForInFlightWorkForTesting()
        await source.waitForInputDrainIdleForTesting()
        #expect(await source.debugFreeze(generation: 1, timeout: .seconds(5)))
        guard case .accepted = await source.submitServerInput(CoreDiffServerInput(n: 9)) else { Issue.record("not accepted"); return }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(), clock: CoreDiffClock())
        await harness.start()
        let pair = CoreDiffPair(harness: harness, landID: landID, source: source)
        let coreHold = WatermarkGate()
        defer { coreHold.release() }

        // The window: a join (joins run while frozen) held at its record, and the stop committed
        // with its shutdown queued behind it, its shutdown turn not applied.
        harness.armedRecordGate.arm(coreHold)
        let coreJoinTask = Task { await coreJoin(pair, "p2", "c2") }
        guard await coreHold.waitUntilEntered("the core's join record") else { return }
        let coreStop = Task { try await harness.call(.shutdown) }
        guard await harness.waitForInputs(named: "shutdown", count: 1) else { return }

        // The writes that would answer by another route haven't happened: no drain flag, and the
        // freeze's server input is still held (`releaseHeldInputsForDrain` runs at the shutdown turn).
        let coreBeforeRead = await harness.differentialRead()
        #expect(!coreBeforeRead.isDraining, "the drain flag is set already: core \(coreBeforeRead.isDraining)")
        let coreBefore = coreBeforeRead.model
        #expect(coreBefore.shutdownRequested, "a stop hasn't committed")
        #expect(coreBefore.serverInputsHeldWhileFrozen.count == 1, "held: core \(coreBefore.serverInputsHeldWhileFrozen.count)")

        // Generation 2 is refused at admission (a zero budget: an admitted drain answers at once,
        // frozen), and nothing froze, before its resume.
        let coreOutcome = await valueWithinHangBound(Task { await coreDrain(pair, 2, .zero) }) ?? nil
        #expect(coreOutcome == .closed(nil), "core \(String(describing: coreOutcome))")
        try await expectNotFrozenAgain(pair)

        // Its resume puts nothing back: the held input stays out of the queue, for the drain to drop.
        await harness.drive(.resume(generation: 2))
        let coreAfter = await harness.differentialRead().model
        // The queue holds the stop's shutdown item alone, before and after.
        #expect(coreAfter.pendingItems.count == coreBefore.pendingItems.count,
                "the resume re-queued: core \(coreBefore.pendingItems.count) → \(coreAfter.pendingItems.count)")
        #expect(coreAfter.serverInputsHeldWhileFrozen.count == 1, "held: core \(coreAfter.serverInputsHeldWhileFrozen.count)")

        coreHold.release()
        guard await valueWithinHangBound(coreJoinTask) != nil else {
            Issue.record("the held join never returned"); return
        }
        guard case .success(.done)? = await resultWithinHangBound(coreStop) else { Issue.record("the core's stop wasn't answered .done"); return }
        let coreDone = await pair.digest()
        #expect(!coreDone.log.contains("input:9"), "core \(coreDone.log)")
        await pair.expectClean("after the stop")
    }

    @Test("A tick land's freeze steps on the core since the tick-record hold (K2-2 commit 1b): an idle land freezes at once")
    func tickLandFreezeSteps() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "freeze-tick")
        guard case let .success(answer)? = await resultWithinHangBound(Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(5))) }) else {
            Issue.record("the freeze wasn't answered"); return
        }
        guard case .frozen(.drained) = answer else { Issue.record("not drained: \(answer)"); return }
        #expect(await pair.harness.differentialRead().model.debugFrozen == true)
    }

    @Test("A tick land's freeze waits for the tick held at its record, and is answered drained once the record is taken (the tick-record hold, plan §13.1)")
    func tickLandFreezeWaitsForTheRecord() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "freeze-record", records: true)
        let coreHold = WatermarkGate()
        // An early return releases the hold, so no tick stays parked past the case.
        defer { coreHold.release() }
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        guard await coreHold.waitUntilEntered() else { Issue.record("the core's tick never reached its record"); return }
        // The tick is in flight, held at the record: the core counts the work.
        #expect(await pair.harness.differentialRead().model.ticksInFlight == 1)
        let coreFreeze = Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(30))) }
        // Not answered before the release, by an event, not a read race: the core's `.freeze`
        // stepped and left its caller parked behind the held tick.
        guard await pair.harness.waitForInputs(named: "freeze", count: 1) else { return }
        let parked = await pair.harness.freezeWaitsForTesting(generation: 1)
        #expect(parked == 1, "the core's freeze answered without waiting for the held tick: \(parked)")
        coreHold.release()
        guard case .success(.frozen(.drained))? = await resultWithinHangBound(coreFreeze) else { Issue.record("the core's freeze wasn't answered drained"); return }
        await pair.expectClean("after the record")
    }

    @Test("The resume's kick counts as work: a freeze right after a resume that released a held server input waits for that input's turn (Review on #948, MF2)")
    func freezeAfterResumeWaitsForTheKick() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let landID = "core-diff:resume-kick:\(UUID().uuidString)"
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        await source.awaitInitialization()
        #expect(await source.debugFreeze(generation: 1, timeout: .seconds(5)))
        guard case .accepted = await source.submitServerInput(CoreDiffServerInput(n: 9)) else { Issue.record("not accepted"); return }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(), clock: CoreDiffClock())
        await harness.start()
        let pair = CoreDiffPair(harness: harness, landID: landID, source: source)

        let cg = WatermarkGate()
        defer { cg.release() }
        harness.armedRecordGate.arm(cg)
        await harness.drive(.resume(generation: 1))
        guard await cg.waitUntilEntered("the core's kicked record") else { return }
        let coreFreezeTask = Task { await coreFreeze(pair, 2, .seconds(3600)) }
        guard await harness.waitForInputs(named: "freeze", count: 1) else { return }
        #expect(await harness.freezeWaitsForTesting(generation: 2) == 1, "the freeze waits for the kick's work")
        cg.release()
        let coreFroze = await coreFreezeTask.value

        #expect(coreFroze == true, "core \(String(describing: coreFroze))")
        await harness.drive(.resume(generation: 2))
        await pair.expectClean("after the kick")
        #expect((await harness.differentialRead().model.state as! CoreDiffState).log.contains("input:9"))
    }

    @Test("The intake is its own barrier: while frozen a tickless action is held in its step, a second freeze answers true with nothing applied, and the resume runs it (Review on #948, MF3)")
    func intakeHeldAtTheBarrier() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "barrier")
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)

        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        guard await pair.harness.waitForInputs(named: "action", count: 1) else {
            // Resume, so the held action ends with the case.
            await pair.harness.drive(.resume(generation: 1))
            return
        }

        // A freeze between the barrier and the intake finds no work and nothing applied.
        let coreAgain = await coreFreeze(pair, 1, .seconds(5))
        #expect(coreAgain == true, "core \(String(describing: coreAgain))")
        let coreLog = await pair.digest().log
        #expect(!coreLog.contains("action:2"), "core \(coreLog)")

        await pair.harness.drive(.resume(generation: 1))
        let coreResult = await coreAct.value
        #expect(coreResult == .completed(2), "core \(coreResult)")
        await pair.expectClean("after the held action")
    }

    @Test("Two held intakes, an action and a client event, are released by the resume; the core runs both in arrival order in the resume's step (Review r2 on #948, r3)")
    func twoHeldIntakesReleasedInOrder() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "barrier-two")
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)

        let (coreHeld, coreProbe) = probeEvents("input-held-frozen")
        await pair.harness.setProbe(coreProbe)
        var coreHolds = coreHeld.makeAsyncIterator()
        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        _ = await coreHolds.next()
        let coreEv = Task { await coreEvent(pair, CoreDiffEvent(n: 9, fails: false), "p1", "c1") }
        _ = await coreHolds.next()
        await pair.harness.setProbe(nil)
        await pair.harness.drive(.resume(generation: 1))
        let coreResults = (await coreAct.value, await coreEv.value)

        #expect(coreResults.0 == .completed(2), "core \(coreResults.0)")
        #expect(coreResults.1 == "done", "core \(coreResults.1)")
        let coreLog = await pair.digest().log
        let applied = coreLog.filter { $0 == "action:2" || $0 == "event:9" }
        #expect(applied == ["action:2", "event:9"], "the core's arrival order: \(applied)")
        await pair.expectClean("after two held intakes")
    }

    @Test("A held intake goes on when the land fails while frozen: the land fails, and the held caller is answered without a resume, so no caller waits for a resume that never comes (Review on #948, MF3)")
    func heldIntakeReleasedOnFailure() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "barrier-fail")
        let source = try #require(pair.source)
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)
        defer { CoreDiffHandlerReentry.clear(pair.landID) }

        let coreAct = Task { await coreTicklessAction(pair, CoreDiffAction(n: 2, fails: false), "p1", "c1") }
        guard await pair.harness.waitForInputs(named: "action", count: 1) else { return }
        // A join isn't held: its OnJoin re-enters, and the land fails in that step.
        CoreDiffHandlerReentry.register(pair.landID) { [source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the handler's re-entry the sentinel refuses
        }
        _ = await coreJoin(pair, "p2", "c2")
        // The held caller ends with no resume sent.
        let coreResult = await coreAct.value

        #expect(await pair.harness.differentialRead().failure != nil, "the core's land failed; the held action answered \(coreResult)")
    }

    @Test("A sync stream's drafts: an output and a marker, in turn and outside, record the same frames on the core twin and on a live keeper's core (Review on #948, MF6; 4d-5 PR B, B3)", arguments: [false, true])
    func syncStreamDraft(outsideTurn: Bool) async throws {
        let pair = try await TracePair.make("sync-draft")
        await pair.harness.drive(.syncStreamDraft([outputDraft(1), markerDraft()], outsideTurn: outsideTurn))
        await pair.harness.waitForSubmissions()
        await pair.expectTrace("after the drafts")
        let coreFrames = try await pair.frames()

        // A live keeper (4d-5 PR B, B3), which runs on the core, through its own entry records
        // the same frames as the core twin.
        let live = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)),
                                             initialState: CoreDiffState(), enableLiveStateHashRecording: true, autoStartLoops: false,
                                             landID: "core-diff:sync-draft:live-core:\(UUID().uuidString)", transport: CoreDiffTraceTransport(CoreDiffTrace()))
        #expect(live.liveTurns != nil, "built on the core")
        await live.awaitInitialization()
        let recorder = try #require(await live.getReevaluationRecorder())
        await recorder.setMetadata(ReevaluationRecordMetadata(landID: "core-diff", landType: "core-diff", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                                                              metadata: [:], landDefinitionID: "core-diff", rngSeed: 1, version: ReevaluationRecordVersion.current))
        await live.submitSyncStream([outputDraft(1), markerDraft()], outsideTurn: outsideTurn)
        await live.waitForRecorderSubmissionsForTesting()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let liveFrames = try await recorder.getAllFrames().map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        #expect(liveFrames == coreFrames, "live core \(liveFrames), core twin \(coreFrames)")
        await live.forceShutdown()
    }

    @Test("A re-entering draft factory ends the land in the body: one violation, no late backstop (Review on #948, MF4)")
    func syncStreamDraftFactoryReentry() async throws {
        let pair = try await TracePair.make("sync-draft-reentry")
        let coreBefore = (await pair.source.reentryViolationsForTesting, await pair.source.lateReentriesAppliedForTesting)
        await pair.harness.drive(.syncStreamDraft([outputDraft(7, reentering: pair.source)], outsideTurn: false))
        let coreDelta = (await pair.source.reentryViolationsForTesting - coreBefore.0, await pair.source.lateReentriesAppliedForTesting - coreBefore.1)
        #expect(coreDelta == (1, 0), "core \(coreDelta)")
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure != nil, "core \(String(describing: coreFailure))")
        await pair.harness.waitForSubmissions()
        await pair.expectTrace("after the re-entry", failed: true)
    }

    @Test("A cancelled caller's job is never started: the cancellation rides the input, read in the caller's task, not the core's (Review on #948, MF5)", arguments: [false, true])
    func cancelledCallerJobNotStarted(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "job-cancelled-caller")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 6, fails: false)
        // Through the facade, which reads the caller's cancel at intake (Review r1 on #1004).
        let coreResult = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return describeJob(await Result { try await pair.harness.submitAction(jobEnvelope(action), playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), ticket: .unfenced) }.map { _ in InputOutcome.none })
        }.value
        #expect(coreResult == "cancelled", "core \(coreResult)")
        let seen = await pair.harness.inputsSeen
        #expect(!seen.contains("actionResolved"), "no job ran: \(seen)")
        await pair.expectClean("after the cancelled caller")
    }

    /// The other order, a caller cancelled after the resume released its intake and its job
    /// started, is `actionJobCallerCancel`'s: that cancel rides the job's box.
    @Test("A caller held at the freeze's barrier and cancelled before the resume gets CancellationError and starts no job, with the resume sent right after cancel() returns (Review r3 on #948, MF1)")
    func parkedCallerCancelledBeforeResume() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "parked-cancelled")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 8, fails: false)
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)

        // The core, through the facade: held at the barrier in its step. The facade's
        // `onCancel` sets the flag the input carries, synchronously, inside `cancel()`, so the
        // resume that follows finds it set: no hop can lose to the thaw.
        let (coreHeld, coreProbe) = probeEvents("input-held-frozen")
        await pair.harness.setProbe(coreProbe)
        let coreAct = Task {
            describeJob(await Result { try await pair.harness.submitAction(jobEnvelope(action), playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), ticket: .unfenced) }.map { _ in InputOutcome.none })
        }
        var coreHolds = coreHeld.makeAsyncIterator()
        _ = await coreHolds.next()
        await pair.harness.setProbe(nil)
        coreAct.cancel()
        await pair.harness.debugResume(generation: 1)
        let coreResult = await coreAct.value

        #expect(coreResult == "cancelled", "core \(coreResult)")
        let seen = await pair.harness.inputsSeen
        #expect(!seen.contains("actionResolved"), "no job ran on the core: \(seen)")
        #expect(await pair.harness.differentialRead().model.actionJobs.isEmpty, "no job on the core")
        await pair.expectClean("after the cancelled held caller")
    }

    /// The resume-first order, forced (Review on #966, MF1): the resume releases the held
    /// intake, its job starts and is held at its resolver's gate, the caller is cancelled there,
    /// then the gate opens. The cancel-first order is `parkedCallerCancelledBeforeResume`.
    @Test("A held caller resumed first, then cancelled while its job is held at the resolver, is answered .pending with its job run, checked once the core's input drain ended (Review on #966, MF1)")
    func parkedCallerResumedThenCancelled() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "parked-resumed-cancelled")
        _ = await coreJoin(pair, "p1", "c1")
        let action = CoreDiffJobAction(n: 8, fails: false)
        defer { CoreDiffJobGates.set(pair.landID, nil) }
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)

        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffJobGates.set(pair.landID, coreGate)
        let (coreHeld, coreProbe) = probeEvents("input-held-frozen")
        await pair.harness.setProbe(coreProbe)
        let coreAct = Task {
            describeSubmission(await Result { try await pair.harness.submitAction(jobEnvelope(action), playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), ticket: .unfenced) })
        }
        guard await firstWithinHangBound(coreHeld) else { Issue.record("the core never held the intake"); return }
        await pair.harness.setProbe(nil)
        await pair.harness.debugResume(generation: 1)
        guard await coreGate.waitUntilEntered("the core's resolver") else { return }
        // From here the only input drain is the job's delivery: wait for its end, so the core
        // is checked after `.recordTaken`, not mid-job.
        let ends = await pair.harness.drainEnds().stream
        coreAct.cancel()
        coreGate.release()
        guard let coreResult = await valueWithinHangBound(coreAct) else { Issue.record("the core's cancelled caller never ended"); return }
        guard await firstWithinHangBound(ends) else { Issue.record("the core's input drain never ended"); return }
        await pair.harness.setProbe(nil)

        #expect(coreResult.hasPrefix("pending "), "core \(coreResult)")
        #expect(await pair.harness.inputsSeen.contains("actionResolved"), "the job ran on the core")
        #expect(await pair.harness.differentialRead().coreWaitsLeft == 0, "nothing left waiting on the core")
        await pair.expectClean("after the resumed, then cancelled, caller")
    }

    /// The settle's cases (#948 round 2, MF1): the body checks the land, the deadline and the
    /// generation before it asks the port's witness, through `callOut`.
    enum SettleCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The fence's generation isn't the frozen one: `.released`, and the witness isn't asked.
        case released
        /// The fence's deadline has passed: `.timedOut`, and the witness isn't asked.
        case timedOut
        /// The fence holds: the witness, then the settle phase.
        case settled
        /// The witness re-enters the twin's source keeper: the land ends in the settle's step.
        case settleCheck
        var testDescription: String { rawValue }
    }

    @Test("The settle asks the port's witness after its fence, through callOut; a re-entry from it ends the land in the settle (Review r2 on #948, MF1)", arguments: SettleCase.allCases)
    func settleWitnessAfterTheFence(_ settleCase: SettleCase) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "settle-\(settleCase.rawValue)")
        let source = try #require(pair.source)
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)
        let generation: UInt64 = settleCase == .released ? 2 : 1
        let deadline = settleCase == .timedOut ? ContinuousClock.now - .seconds(1) : ContinuousClock.now + .seconds(3600)
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        if settleCase == .settleCheck {
            corePort.armWitnessReentry(source)
        }
        func describe(_ outcome: KeeperSettleTurnOutcome) -> String {
            switch outcome {
            case .settled(_, _, _, let planned): "settled planned=\(planned)"
            case .timedOut: "timedOut"
            case .released: "released"
            case .closed(let failure): "closed \(failure.map { "\($0.kind)" } ?? "-")"
            case .refused(let refusal): "refused \(refusal)"
            case .failed(let failure): "failed \(failure.kind)"
            }
        }
        func describe(_ outcome: LandSettleTurnOutcome<CoreDiffState>) -> String {
            switch outcome {
            case .settled(_, _, _, let planned): "settled planned=\(planned)"
            case .timedOut: "timedOut"
            case .released: "released"
            case .closed(let failure): "closed \(failure.map { "\($0.kind)" } ?? "-")"
            case .refused(let refusal): "refused \(refusal)"
            case .failed(let failure): "failed \(failure.kind)"
            }
        }
        guard case let .settle(coreAnswer) = await pair.harness.ask(.settle(port: corePort, owner: pair.harness.owner, generation: generation, deadline: deadline)) else {
            Issue.record("not a settle answer"); return
        }
        let coreOutcome = describe(coreAnswer)
        let expectedOutcome: String = switch settleCase {
        case .released: "released"
        case .timedOut: "timedOut"
        // The test port's settle plans nothing (`.empty`).
        case .settled: "settled planned=false"
        case .settleCheck: "failed keeperReentry"
        }
        #expect(coreOutcome == expectedOutcome, "core \(coreOutcome)")
        // The fence's refusals ask no witness; a held fence asks it once.
        let expectedWitness = settleCase == .released || settleCase == .timedOut ? 0 : 1
        #expect(corePort.witnessCount == expectedWitness, "witness: core \(corePort.witnessCount)")
        guard settleCase == .settleCheck else {
            await pair.expectClean("after the settle (\(settleCase.rawValue))")
            return
        }
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure != nil, "core \(String(describing: coreFailure))")
    }

    @Test("The initialization on the core: OnInitialize's resolvers as an effect, the record's hand-off or the finish's own step, and a waiter that came first answered when it ends (K2-2 commit 1a)", arguments: [false, true])
    func initializationOnTheCore(records: Bool) async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-\(records ? "recorded" : "unrecorded")", initializes: false, records: records)
        #expect(await pair.harness.differentialRead().model.didInitialize == false)
        // A waiter before the initialization: it waits at the barrier, an event the case reads.
        let coreWaiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 1)

        await pair.harness.drive(.initialize)
        guard case .success(.done)? = await resultWithinHangBound(coreWaiter) else { Issue.record("the waiter wasn't answered .done"); return }
        let seen = await pair.harness.inputsSeen
        #expect(seen.contains("initializeResolved"), "the resolvers ran as an effect: \(seen)")
        // The record's hand-off comes back as an input; without a record the finish is a second
        // step in OnInitialize's handler, with no input of its own, so the phase's end is checked
        // instead.
        #expect(seen.contains("initializeRecorded") == records, "\(seen)")
        #expect(await pair.harness.differentialRead().model.initializationPhase == .done)
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 0)
        let coreLog = await pair.digest().log
        #expect(coreLog == ["init:1"], "core \(coreLog)")
        await pair.expectClean("after the initialization")
        // The land is open: a join goes through.
        _ = await coreJoin(pair, "p1", "c1")
        await pair.expectClean("after a join")
    }

    @Test("A held initialize record: two waiters that came first stay parked until the record is taken, then both get .done (Review on #966, MF2 (a))")
    func initializationHeldRecordTwoWaiters() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-held-record", initializes: false, records: true)
        let hold = WatermarkGate()
        defer { hold.release() }
        pair.harness.armedRecordGate.arm(hold)
        let first = Task { try await pair.harness.call(.awaitInitialized) }
        let second = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 2) else { return }
        await pair.harness.drive(.initialize)
        guard await hold.waitUntilEntered("the core's initialize record") else { return }
        // Held at the record: OnInitialize applied, the waiters still parked.
        let held = await pair.harness.differentialRead().model
        guard case .recording = held.initializationPhase else { Issue.record("phase \(held.initializationPhase)"); return }
        // In `.recording` (as in `.finishing` and `.startingLoops`) `applied` is true and
        // `didInitialize` false (Review r2 on #966, MF): the drain's `stateIsSetUp` reads
        // `applied`.
        #expect(held.initializationApplied && !held.didInitialize, "held at the record: applied \(held.initializationApplied), didInitialize \(held.didInitialize)")
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 2)
        hold.release()
        for waiter in [first, second] {
            guard case .success(.done)? = await resultWithinHangBound(waiter) else { Issue.record("a waiter wasn't answered .done"); return }
        }
        #expect(await pair.harness.differentialRead().model.initializationPhase == .done)
        await pair.expectClean("after the held record")
    }

    @Test("The core's initialization waits for the recorder to take its record: with a submission held ahead of it in the twin's recorder queue, the record effect carries the submission and waits on it, the phase stays .recording, and the waiter is answered only after the queue moves (966 mutant (a), Review r3 should 1)")
    func initializationWaitsForTheRecorderOnTheCore() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-recorder-queue", initializes: false, records: true)
        // The recorder's queue applies in submit order (a FIFO): a held submission ahead of the
        // record keeps the record from being taken.
        let queueHold = WatermarkGate()
        defer { queueHold.release() }
        let log = EventLog()
        await pair.harness.recorderSubmissions().submit(label: "held") {
            await queueHold.enterAndWait()
            log.append("queue moved")
        }
        let waiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        // The effect's own event, before it waits: the step staged the record and handed the
        // effect its submission. A step that hands it none lets the core finish at once.
        guard await pair.harness.recordHandOffs.waitFor({ !$0.isEmpty }) else { Issue.record("the record effect never ran"); return }
        #expect(pair.harness.recordHandOffs.events == ["awaiting the hand-off"], "\(pair.harness.recordHandOffs.events)")
        let held = await pair.harness.differentialRead().model
        guard case .recording = held.initializationPhase else { Issue.record("phase \(held.initializationPhase) while the record waits"); return }
        #expect(held.initializationApplied && !held.didInitialize)
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 1, "the waiter is still parked")

        queueHold.release()
        guard case .success(.done)? = await resultWithinHangBound(waiter) else { Issue.record("the waiter wasn't answered .done"); return }
        #expect(log.events == ["queue moved"])
        #expect(await pair.harness.differentialRead().model.initializationPhase == .done)
    }

    @Test("A failed initialization (OnInitialize's resolver throws): an early and a late waiter both get the failure, the phase is .failed (Review on #966, MF2 (b), and the should on §3.3.1)")
    func initializationFailureAnswersTheWaiters() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-fails", initializes: false, before: { CoreDiffInitGates.setFails($0, true) })
        defer { CoreDiffInitGates.setFails(pair.landID, false) }
        let early = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        await expectInitializationCauses(pair, early: await resultWithinHangBound(early), "\(CoreDiffError(token: -1))")
        #expect(await pair.harness.differentialRead().model.initializationPhase == .failed)
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 0)

        // A drain after the failed initialization is refused closed: the core's teardown sets
        // the drain flag in the failing step (Review r1 and r2 on #987).
        let coreOutcome = await valueWithinHangBound(Task { await coreDrain(pair, 1, .zero) }) ?? nil
        #expect(coreOutcome == .closed(nil), "core \(String(describing: coreOutcome))")
        try await expectNotFrozenAgain(pair)
    }

    @Test("A drain flag set while OnInitialize's resolver is held: the initialization ends .abandonedByDrain, applies nothing, and the waiter gets the closed land (Review on #966, MF2 (e), the keeper's T12)")
    func initializationDrainDuringResolvers() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-drain-resolvers", initializes: false, autoStartLoops: true)
        defer { CoreDiffInitGates.set(pair.landID, nil) }

        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffInitGates.set(pair.landID, coreGate)
        let waiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        guard await coreGate.waitUntilEntered("the core's OnInitialize resolver") else { return }
        await pair.harness.markDraining(cause: .forceShutdown)
        coreGate.release()
        let answer = await resultWithinHangBound(waiter)

        let corePhase = await pair.harness.differentialRead().model.initializationPhase
        #expect(corePhase == .abandonedByDrain, "core \(corePhase)")
        // An abandoned initialization is a failed one to its waiters (K2 §3.3.1): the land closed
        // under it, with no failure of its own. A late caller after `.abandonedByDrain` gets the
        // same (the phase is over).
        await expectInitializationCauses(pair, early: answer, "\(LandInputRejection.landClosed)")
        #expect(!(await pair.harness.flushed.contains { if case .startLoops = $0 { true } else { false } }), "no loop on a draining land")
        let coreLog = await pair.digest().log
        #expect(coreLog.isEmpty, "core \(coreLog)")
        await pair.expectClean("after the drain during the resolvers")
    }

    @Test("A drain flag set while the initialize record is held: OnInitialize still applied, the phase ends without starting loops, and the waiter is answered (Review on #966, MF2 (e), the keeper's T2b)")
    func initializationDrainDuringRecord() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-drain-record", initializes: false, records: true, autoStartLoops: true)

        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        pair.harness.armedRecordGate.arm(coreHold)
        let waiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        guard await coreHold.waitUntilEntered("the core's initialize record") else { return }
        await pair.harness.markDraining(cause: .forceShutdown)
        coreHold.release()
        let answer = await resultWithinHangBound(waiter)

        let corePhase = await pair.harness.differentialRead().model.initializationPhase
        #expect(corePhase == .done, "core \(corePhase)")
        guard case .success(.done)? = answer else { Issue.record("the core's waiter: \(String(describing: answer))"); return }
        #expect(!(await pair.harness.flushed.contains { if case .startLoops = $0 { true } else { false } }), "no loop on a draining land")
        let coreLog = await pair.digest().log
        #expect(coreLog == ["init:1"], "still applied: core \(coreLog)")
        await pair.expectClean("after the drain during the record")
    }

    @Test("OnInitialize's validate refuses: the phase is .failed, nothing applies, no loop starts, and an early and a late waiter both get the failure (Review on #966, MF2 (b))")
    func initializationValidateRefuses() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, initializeRefuses: true)
        let pair = await CoreDiffPair.make(shape, "init-refuses", initializes: false, autoStartLoops: true)
        let early = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        await expectInitializationCauses(pair, early: await resultWithinHangBound(early), "\(CoreDiffError(token: -2))")
        let corePhase = await pair.harness.differentialRead().model.initializationPhase
        #expect(corePhase == .failed, "core \(corePhase)")
        #expect(!(await pair.harness.flushed.contains { if case .startLoops = $0 { true } else { false } }), "no loop after a refusal")
        let coreLog = await pair.digest().log
        #expect(coreLog.isEmpty, "core \(coreLog)")
    }

    @Test("A stop parked during the initialization, whose OnInitialize fails the land by its late re-entry, joins the failure's teardown: one .failureTeardown, no ordinary drain start, and the land's failure is the re-entry (Review r2 on #969, MF1: the failure takes precedence wherever a drain is claimed)")
    func parkedStopJoinsTheInitializationsFailure() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-reentry-stop", initializes: false)
        let source = try #require(pair.source)
        defer { CoreDiffHandlerReentry.clear(pair.landID) }
        defer { CoreDiffInitGates.set(pair.landID, nil) }

        let coreGate = WatermarkGate()
        defer { coreGate.release() }
        CoreDiffInitGates.set(pair.landID, coreGate)
        await pair.harness.drive(.initialize)
        guard await coreGate.waitUntilEntered("the core's OnInitialize resolver") else { return }
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .stopAfterInitialization) == 1)
        CoreDiffHandlerReentry.register(pair.landID) { [source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: OnInitialize's re-entry the sentinel refuses
        }
        coreGate.release()
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the core's stop wasn't answered .done"); return }
        let flushed = await pair.harness.flushed
        let teardowns = flushed.filter { if case .failureTeardown = $0 { true } else { false } }.count
        let starts = flushed.filter { if case .drainStarting = $0 { true } else { false } }.count
        #expect(teardowns == 1 && starts == 0, "the stop claimed an ordinary drain: teardowns \(teardowns), starts \(starts)")
        // No port on this tickless shape (a tickless land with a transport is refused until
        // commit 3), so `landDidFail` is read as the teardown's output before the drain's end.
        let teardownAt = flushed.firstIndex { if case .failureTeardown = $0 { true } else { false } }
        let detachAt = flushed.firstIndex { if case .detachTransport = $0 { true } else { false } }
        #expect(teardownAt != nil && detachAt != nil && teardownAt! < detachAt!, "\(flushed.map { "\($0)".prefix(30) })")
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
        #expect(await pair.harness.barrierWaitersForTesting() == 0)
    }

    @Test("OnInitialize's late re-entry (the keeper's T11): the backstop fails the land in OnInitialize's step, so the finish starts no loop; the initialization itself ended .done (Review on #966, MF2 (d))")
    func initializationLateReentry() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-reentry", initializes: false, autoStartLoops: true)
        let source = try #require(pair.source)
        defer { CoreDiffHandlerReentry.clear(pair.landID) }
        CoreDiffHandlerReentry.register(pair.landID) { [source] in
            source.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: OnInitialize's re-entry the sentinel refuses
        }
        let waiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        let answer = await resultWithinHangBound(waiter)

        #expect(await source.lateReentriesAppliedForTesting == 1)
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry, "core \(String(describing: coreFailure))")
        #expect(!(await pair.harness.flushed.contains { if case .startLoops = $0 { true } else { false } }), "no loop after the backstop failed the land")
        let corePhase = await pair.harness.differentialRead().model.initializationPhase
        // The initialization itself succeeded (OnInitialize applied); the land failed after it,
        // in that step's backstop. So the phase ends `.done` with no loop, and the waiter is
        // answered `.done`: the land's failure, not the initialization's, ends what comes next.
        #expect(corePhase == .done, "core \(corePhase)")
        guard case .success(.done)? = answer else { Issue.record("the core's waiter: \(String(describing: answer))"); return }
    }

    @Test("autoStartLoops: the core's .startLoops is answered by the owner's .initializeDone, which ends the phase and answers the waiter (Review on #966, MF2 (c))")
    func initializationStartsLoops() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-loops", initializes: false, autoStartLoops: true)
        let waiter = Task { try await pair.harness.call(.awaitInitialized) }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await pair.harness.drive(.initialize)
        guard case .success(.done)? = await resultWithinHangBound(waiter) else { Issue.record("the waiter wasn't answered .done"); return }
        #expect(await pair.harness.inputsSeen.contains("initializeDone"), "the owner's answer to .startLoops")
        #expect(await pair.harness.differentialRead().model.initializationPhase == .done)
        await pair.expectClean("after the loops' start")
    }

    @Test("A resolution of another sequence, while the core's initialization is in .resolving, stops the process: the result step checks the sequence its request left, not only the phase (966 mutant (f))")
    func staleInitializeResolutionStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
            let gate = WatermarkGate()
            let pair = await CoreDiffPair.make(shape, "init-stale-resolution", initializes: false, before: { CoreDiffInitGates.set($0, gate) })
            await pair.harness.drive(.initialize)
            // The core's resolvers are held, so its phase is `.resolving(sequence:)` of this
            // request; a resolution carrying another sequence is a broken flow.
            guard await gate.waitUntilEntered("the core's OnInitialize resolver"),
                  let resolving = pair.harness.initializeResolvingSeen.value else { return }
            let stale = KeeperInitializeResolving(
                ctx: resolving.ctx,
                sequence: resolving.sequence + 1,
                sequenceAfterTake: resolving.sequenceAfterTake,
                executors: resolving.executors,
                resolverContext: resolving.resolverContext,
                cancellation: resolving.cancellation
            )
            await pair.harness.drive(.initializeResolved(stale, .success(resolving.ctx), initializationTaskCancelled: false))
            // A waiter queued behind it: answered only if the stale resolution was applied, so
            // the body doesn't end (and the process exit 0) before the stale input steps. The
            // harness calls with `.ignoresCancel`: bounded, a lost reply ends the body (exit 0,
            // the case fails) instead of hanging the child.
            _ = await replyWithinHangBound(pair, .awaitInitialized)
        }
        #if DEBUG
        // An optimized build's `preconditionFailure` traps without its message: the message is
        // checked only where it is printed.
        let standardError = result.map { String(decoding: $0.standardErrorContent, as: UTF8.self) } ?? ""
        #expect(standardError.contains("OnInitialize's resolvers ended in phase"), "\(standardError)")
        #else
        _ = result
        #endif
    }

    @Test("The initialization's barrier is open after OnInitialize (Review on #948, MF6: the open case until commit 1)")
    func awaitInitializedOpen() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "await-initialized")
        guard case .done = try await pair.harness.call(.awaitInitialized) else { Issue.record("not a done reply"); return }
        #expect(await pair.harness.barrierWaitersForTesting() == 0)
        await pair.expectClean("after the initialization's barrier")
    }

    @Test("A drain that finishes during the initialization (its resolvers' perform held before the start) defers the core's end to the initialization's end (Review r7 on #1004, should 2): an ordinary input is still taken after the drain finished, and refused .closed once the initialization ended")
    func drainDuringTheInitializationDefersTheCoreEnd() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let landID = "core-diff:init-deferred-end:\(UUID().uuidString)"
        let failure = LandFailure(kind: .syncPlan, detail: "r7", position: LandFailurePosition(stage: .syncPhase))
        let coreGate = WatermarkGate()
        defer {
            coreGate.release()
            CoreDiffInitGates.set(landID, nil)
        }
        let source = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        }
        // The failure is queued for the twin only, so the copy carries it, and the core's drain
        // applies it while the core's resolver is held.
        await source.queueLandFailureForTwinForTesting(failure)
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(initialized: false))
        await harness.start()
        CoreDiffInitGates.set(landID, coreGate)
        // `.initialize` makes the request; its perform is held before the start, so the
        // initialization can't end until the release (a cancelled box answers at its start).
        let startHold = WatermarkGate()
        defer { startHold.release() }
        harness.initializeStartGate.arm(startHold)
        await harness.drive(.initialize)
        guard await startHold.waitUntilEntered("the perform, before its start") else { return }
        await harness.drive(.inputDrainDue)
        guard await harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished during the initialization"); return }
        let during = await harness.differentialRead().model
        #expect(!during.didInitialize && during.endsCoreAfterInitialization, "phase \(during.initializationPhase), deferred \(during.endsCoreAfterInitialization)")
        // The intake is still open: an ordinary input steps (a manual tick, `.tickDue`, `.normal`;
        // `.awaitActionResult` is `.control` since Review r1 on #1063, P-B8).
        let open = await resultWithinHangBound(Task { try await harness.call(.tickDue(fold: nil, foldStart: nil)) })
        if case let .failure(error)? = open, error as? TurnError == .closed { Issue.record("the intake closed before the initialization ended") }
        guard open != nil else { Issue.record("the ordinary input never answered"); return }

        startHold.release()
        let ended = await resultWithinHangBound(Task { try await harness.call(.awaitInitialized) })
        guard ended != nil else { Issue.record("the initialization never ended"); return }
        let after = await harness.differentialRead().model
        #expect(after.didInitialize && !after.endsCoreAfterInitialization, "phase \(after.initializationPhase), deferred \(after.endsCoreAfterInitialization)")
        let refused = await resultWithinHangBound(Task { try await harness.call(.tickDue(fold: nil, foldStart: nil)) })
        guard case let .failure(error)? = refused, error as? TurnError == .closed else {
            Issue.record("an ordinary input wasn't refused .closed once the initialization ended: \(String(describing: refused))"); return
        }
    }

    @Test("A drain that finishes while the initialization waits for the owner's .initializeDone (.startingLoops) defers the core's end to that step (Review r7 on #1004, should 2): an ordinary input is still taken before it, and refused .closed after it")
    func drainDuringStartingLoopsDefersTheCoreEnd() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)
        let pair = await CoreDiffPair.make(shape, "init-starting-loops-drain", initializes: false, autoStartLoops: true)
        let loopsHold = WatermarkGate()
        defer { loopsHold.release() }
        pair.harness.startLoopsGate.arm(loopsHold)
        await pair.harness.drive(.initialize)
        guard await loopsHold.waitUntilEntered("the owner's .initializeDone") else { return }
        #expect(await pair.harness.differentialRead().model.initializationPhase == .startingLoops)
        // A drain now (at 4d-5 a stop or a failure's teardown): the flag, then `.drainStart`.
        await pair.harness.markDraining(cause: .forceShutdown)
        await pair.harness.drive(.drainStart)
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished in .startingLoops"); return }
        let during = await pair.harness.differentialRead().model
        #expect(!during.didInitialize && during.endsCoreAfterInitialization, "phase \(during.initializationPhase), deferred \(during.endsCoreAfterInitialization)")
        let open = await resultWithinHangBound(Task { try await pair.harness.call(.tickDue(fold: nil, foldStart: nil)) })
        if case let .failure(error)? = open, error as? TurnError == .closed { Issue.record("the intake closed before .initializeDone") }
        guard open != nil else { Issue.record("the ordinary input never answered"); return }
        loopsHold.release()
        guard await pair.harness.waitForInputs(named: "initializeDone", count: 1) else { return }
        let after = await pair.harness.differentialRead().model
        #expect(after.didInitialize && !after.endsCoreAfterInitialization, "phase \(after.initializationPhase), deferred \(after.endsCoreAfterInitialization)")
        let refused = await resultWithinHangBound(Task { try await pair.harness.call(.tickDue(fold: nil, foldStart: nil)) })
        guard case let .failure(error)? = refused, error as? TurnError == .closed else {
            Issue.record("an ordinary input wasn't refused .closed after .initializeDone: \(String(describing: refused))"); return
        }
    }

    @Test("A land failure while OnInitialize's resolver is held, with the deadlines off, answers every initialization waiter with the land's failure before the resolver returns, whether the resolver honours cancellation or ignores it: the cancel reaches the resolver, the box is gone, and the group counts as abandoned, not timed out, until it ends (#955)", arguments: [false, true])
    func landFailureDuringHeldInitializeResolversAnswersTheWaiters(honoursCancellation: Bool) async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let landID = "core-diff:init-held-failure:\(honoursCancellation):\(UUID().uuidString)"
        let failure = LandFailure(kind: .syncPlan, detail: "#955", position: LandFailurePosition(stage: .syncPhase))
        let coreGate = WatermarkGate()
        let coreMetrics = ResolverDeadlineMetrics()
        // Released on every exit, a failed expectation's early return included: the resolver
        // ends only here, after the asserts.
        defer {
            coreGate.release()
            CoreDiffInitGates.set(landID, nil)
            CoreDiffInitGates.setHonoursCancellation(landID, false)
            CoreDiffInitGates.clearCancelsSeen(landID)
        }
        CoreDiffInitGates.setHonoursCancellation(landID, honoursCancellation)
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on")
        let source = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        }

        // The failure is queued for the twin only, so the copy carries it, and the core's drain
        // applies it while the core's resolver is held.
        await source.queueLandFailureForTwinForTesting(failure)
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(initialized: false))
        await ResolverDeadline.$metricsForTesting.withValue(coreMetrics) { await harness.start() }
        CoreDiffInitGates.set(landID, coreGate)
        let coreEarly = Task { try await harness.call(.awaitInitialized) }
        guard await harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await ResolverDeadline.$metricsForTesting.withValue(coreMetrics) { await harness.drive(.initialize) }
        guard await coreGate.waitUntilEntered("the core's OnInitialize resolver") else { return }
        #expect(await harness.differentialRead().holdsInitializeResolversTask, "the core's side holds no box during the resolvers")
        await harness.drive(.inputDrainDue)
        #expect(await harness.differentialRead().failure != nil, "the failure didn't apply on the core")
        guard let coreEarlyResult = await resultWithinHangBound(coreEarly) else {
            Issue.record("the core's waiter wasn't answered while OnInitialize's resolver was held")
            return
        }
        let coreLate = await resultWithinHangBound(Task { try await harness.call(.awaitInitialized) })
        let coreRead = await harness.differentialRead()
        #expect(!coreRead.holdsInitializeResolversTask, "the core's side still holds the box after the drain ended the initialization")
        #expect(CoreDiffInitGates.cancelsSeen(landID) == (honoursCancellation ? 1 : 0), "the cancel didn't reach the core's resolver: \(CoreDiffInitGates.cancelsSeen(landID))")

        let expected = String(describing: failure)
        for (label, result) in [("early", coreEarlyResult), ("late", coreLate)] {
            guard case let .failure(error)? = result else { Issue.record("core \(label): \(String(describing: result))"); continue }
            #expect(initializationCause(error) == expected, "core \(label): \(error)")
        }
        let corePhase = coreRead.model.initializationPhase
        #expect(corePhase == .abandonedByDrain, "core \(corePhase)")

        // The gauges: abandoned, never timed out. A resolver that ignores the cancel holds its
        // group until the release, so the gauge reads 1 now; one that honours it may have ended.
        let held = coreMetrics.snapshot
        #expect(held.initTimeouts == 0 && held.timeouts == 0, "a land failure counted as a timeout: \(held)")
        if !honoursCancellation {
            #expect(held.abandonedOnInitialize == 1, "the held group isn't counted as abandoned: \(held)")
        }
        coreGate.release()
        let counter = harness.initializeAbandonments
        guard await valueWithinHangBound(Task { await counter.waitForCount(.onInitialize, 0) }) != nil else {
            Issue.record("the abandoned group's end was never counted")
            return
        }
        let ended = coreMetrics.snapshot
        #expect(ended.abandonedOnInitialize == 0 && ended.abandoned == 0 && ended.initTimeouts == 0, "after the group ended: \(ended)")
    }

    @Test("A land failure applied before the initialization begins ends it with the land's failure and starts none of OnInitialize's resolvers, with the deadlines off (Review r1 and r2 on #996)")
    func landFailureBeforeTheInitializationStartsNoResolver() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let landID = "core-diff:init-failed-first:\(UUID().uuidString)"
        let failure = LandFailure(kind: .syncPlan, detail: "#955 first", position: LandFailurePosition(stage: .syncPhase))
        // Released up front: a resolver that starts passes straight through and marks the gate
        // entered, so a started resolver fails the case by assertion instead of parking it
        // (Review r2 on #996).
        let coreGate = WatermarkGate()
        coreGate.release()
        defer { CoreDiffInitGates.set(landID, nil) }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on")
        let source = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        }
        let expected = String(describing: failure)

        // The failure is queued for the twin only, so the copy carries it unapplied. An early
        // waiter parks, the failure steps (`.inputDrainDue`),
        // then `.initialize`.
        CoreDiffInitGates.set(landID, coreGate)
        await source.queueLandFailureForTwinForTesting(failure)
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(initialized: false))
        await harness.start()
        let coreEarly = Task { try await harness.call(.awaitInitialized) }
        guard await harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        await harness.drive(.inputDrainDue)
        #expect(await harness.differentialRead().failure != nil, "the failure didn't apply on the core")
        await harness.drive(.initialize)
        let coreEarlyResult = await resultWithinHangBound(coreEarly)
        let coreLate = await resultWithinHangBound(Task { try await harness.call(.awaitInitialized) })
        let coreRead = await harness.differentialRead()
        #expect(!coreGate.hasEnteredForTesting, "a resolver started on the core's land that had already failed")

        for (label, result) in [("early", coreEarlyResult), ("late", coreLate)] {
            guard case let .failure(error)? = result else { Issue.record("core \(label): \(String(describing: result))"); continue }
            #expect(initializationCause(error) == expected, "core \(label): \(error)")
        }
        #expect(coreRead.model.initializationPhase == .abandonedByDrain, "core \(coreRead.model.initializationPhase)")
        #expect(!coreRead.holdsInitializeResolversTask, "a box was made on a failed land")
    }

    @Test("A land failure that steps between the core's .initialize and its perform's start through the box starts no resolver: the box answers CancellationError, and the drain ends the initialization with the land's failure (Review r3 on #996)")
    func landFailureBeforeTheCoresStartStartsNoResolver() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let landID = "core-diff:init-failed-before-start:\(UUID().uuidString)"
        let failure = LandFailure(kind: .syncPlan, detail: "#955 start", position: LandFailurePosition(stage: .syncPhase))
        // Released up front: a resolver that starts passes straight through and marks it entered.
        let resolverGate = WatermarkGate()
        resolverGate.release()
        let startHold = WatermarkGate()
        defer {
            startHold.release()
            CoreDiffInitGates.set(landID, nil)
        }
        CoreDiffInitGates.set(landID, resolverGate)
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on")
        let source = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), autoStartLoops: false, landID: landID)
        }
        // The failure is queued for the twin only, so the copy carries it unapplied.
        await source.queueLandFailureForTwinForTesting(failure)
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(initialized: false))
        await harness.start()
        let early = Task { try await harness.call(.awaitInitialized) }
        guard await harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }

        // `.initialize` makes the request and its box; the perform is held before the start.
        harness.initializeStartGate.arm(startHold)
        await harness.drive(.initialize)
        guard await startHold.waitUntilEntered("the perform, before its start") else { return }
        #expect(await harness.differentialRead().holdsInitializeResolversTask, "the side holds no box after .initialize")
        // The failure steps now: `failLand` cancels the box, which has no task yet.
        await harness.drive(.inputDrainDue)
        #expect(await harness.differentialRead().failure != nil, "the failure didn't apply on the core")
        startHold.release()

        let earlyResult = await resultWithinHangBound(early)
        let late = await resultWithinHangBound(Task { try await harness.call(.awaitInitialized) })
        let read = await harness.differentialRead()
        #expect(!resolverGate.hasEnteredForTesting, "a resolver started after the box was cancelled")
        let expected = String(describing: failure)
        for (label, result) in [("early", earlyResult), ("late", late)] {
            guard case let .failure(error)? = result else { Issue.record("\(label): \(String(describing: result))"); continue }
            #expect(initializationCause(error) == expected, "\(label): \(error)")
        }
        #expect(read.model.initializationPhase == .abandonedByDrain, "\(read.model.initializationPhase)")
        #expect(!read.holdsInitializeResolversTask, "the side still holds the box")
    }

    @Test("At the initialization's record the core's side no longer holds the resolvers' box (#955)")
    func landFailureAtInitializeRecordCancelsNothing() async throws {
        let shape = CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false, onInitialize: true)
        let pair = await CoreDiffPair.make(shape, "init-record-failure", initializes: false, records: true)
        let coreHold = WatermarkGate()
        defer { coreHold.release() }

        // The core, held at its record's hand-off (it has no land-failure input after its start).
        pair.harness.armedRecordGate.arm(coreHold)
        await pair.harness.drive(.initialize)
        guard await coreHold.waitUntilEntered("the core's initialization record") else { return }
        #expect(await pair.harness.differentialRead().holdsInitializeResolversTask == false, "the core's side still holds the box at the record")
    }
}

/// K2-2 commit 3a: `setTransport` as a step on the core, and the stored binding it writes
/// (rev 3's MF1). Each case drives the core's `.setTransport`.
@Suite("The core's setTransport step and its stored binding (#700 K2-2 commit 3a)", .timeLimit(.minutes(1)))
struct KeeperCoreSetTransportTests {
    private func attach(_ pair: CoreDiffPair, _ port: CoreDiffTraceTransport?) async {
        await pair.harness.drive(.setTransport(port, owner: pair.harness.owner))
    }

    @Test("An attach asks the witness once, in the step, stores its answer and rebinds; the ticks after it read the stored answer, never the witness, and run the port's phase once (MF1)")
    func attachStoresTheWitness() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "attach")
        let coreTrace = CoreDiffTrace()
        let corePort = CoreDiffTraceTransport(coreTrace)
        let coreBefore = await pair.harness.differentialRead().model.syncBinding.current
        await attach(pair, corePort)
        let attached = await pair.harness.differentialRead()
        #expect(corePort.witnessCount == 1, "the step asks the witness once: \(corePort.witnessCount)")
        #expect(attached.attachedTransport == "CoreDiffTraceTransport" && attached.attachedSyncsInTurn)
        let gate = await pair.harness.attachedGate()
        #expect(gate.name == "CoreDiffTraceTransport" && gate.matches, "the attach writes the gate's copy: \(gate)")
        #expect(attached.model.syncBinding.current != coreBefore, "the attach rebinds on the core")
        #expect(attached.model.hasHeldTransport)
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        await pair.harness.waitForSubmissions()
        #expect(corePort.witnessCount == 1, "a tick reads the stored binding: \(corePort.witnessCount)")
        let corePhases = coreTrace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }
        #expect(corePhases.count == 1, "core \(corePhases)")
    }

    @Test("A detach (nil) stores no port and a false binding, keeps the sync binding, and the next tick runs no phase (MF1; Review should 1)")
    func detachKeepsTheBinding() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "detach")
        let coreTrace = CoreDiffTrace()
        await attach(pair, CoreDiffTraceTransport(coreTrace))
        let coreBound = await pair.harness.differentialRead().model.syncBinding.current
        await attach(pair, nil)
        let detached = await pair.harness.differentialRead()
        #expect(detached.attachedTransport == "-" && !detached.attachedSyncsInTurn)
        let gate = await pair.harness.attachedGate()
        #expect(gate.name == "-" && gate.matches, "the detach clears the gate's copy: \(gate)")
        #expect(detached.model.syncBinding.current == coreBound, "a detach doesn't rebind on the core")
        coreTrace.clear()
        await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        await pair.harness.waitForSubmissions()
        #expect(!coreTrace.all.contains { $0.hasPrefix("runSyncPhaseInTurn") }, "core \(coreTrace.all)")
    }

    @Test("Once the destruction finished, an attach keeps the released stand-in and asks no witness, a rejecting one included; the step runs on the closed intake (a .control input) (MF1; Review should 1)", arguments: [true, false])
    func attachAfterTheDestruction(tick: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), "attach-after-destroy-\(tick)")
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.shutdown) }) else {
            Issue.record("the core's stop wasn't answered .done"); return
        }
        let standIn = await pair.harness.differentialRead()
        #expect(standIn.attachedTransport == "ReleasedLandTransport" && !standIn.attachedSyncsInTurn, "\(standIn.attachedTransport)")
        let standInGate = await pair.harness.attachedGate()
        #expect(standInGate.name == "ReleasedLandTransport" && standInGate.matches, "the drain's stand-in writes the gate's copy: \(standInGate)")
        // A rejecting witness would stop the process on a live attach: the core doesn't ask it.
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        corePort.witnessAnswer = false
        await attach(pair, corePort)
        guard await pair.harness.waitForInputs(named: "setTransport", count: 1) else { Issue.record("the attach never stepped"); return }
        let after = await pair.harness.differentialRead()
        #expect(corePort.witnessCount == 0, "witness: core \(corePort.witnessCount)")
        #expect(after.attachedTransport == "ReleasedLandTransport" && !after.attachedSyncsInTurn, "\(after.attachedTransport)")
        let afterGate = await pair.harness.attachedGate()
        #expect(afterGate.name == "ReleasedLandTransport" && afterGate.matches, "an attach after the destruction keeps the stand-in in the gate's copy: \(afterGate)")
        #expect(after.model.syncBinding.current == standIn.model.syncBinding.current, "no rebind after the destruction")
    }

    @Test("A witness that re-enters the keeper ends the land in the attach's step on the core (callOut), and the port isn't attached (a stated contract change, commit 4)")
    func witnessReentryEndsTheLand() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "attach-reentry")
        let source = try #require(pair.source)
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        corePort.armWitnessReentry(source)
        let after = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        }, read: { await pair.harness.differentialRead() })
        #expect(after.failure?.kind == .keeperReentry, "\(String(describing: after.failure))")
        #expect(after.attachedTransport == "-" && !after.attachedSyncsInTurn, "\(after.attachedTransport)")
        #expect(corePort.witnessCount == 1)
    }

    @Test("A live core's attach of a port whose witness rejects the owner stops the process with the live-transport precondition message (MF1)")
    func rejectingWitnessStopsTheProcess() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "attach-rejecting")
            let port = CoreDiffTraceTransport(CoreDiffTrace())
            port.witnessAnswer = false
            await pair.harness.drive(.setTransport(port, owner: pair.harness.owner))
        }
        let stderr = result.map { String(decoding: $0.standardErrorContent, as: UTF8.self) } ?? ""
        #expect(stderr.contains("a live keeper's transport must run its sync phase in turn"), "\(stderr)")
    }
}

/// K2-2 commit 3b: the join's admission on the core reads the stored binding, and the
/// transport's `requestJoinSyncTurn` is a core input (rev 3's MF3, MF4).
@Suite("The core's in-turn admission and join-sync turn (#700 K2-2 commit 3b)", .timeLimit(.minutes(1)))
struct KeeperCoreAdmissionTests {
    private func attachedPair(_ name: String, autoStartLoops: Bool = false) async -> (pair: CoreDiffPair, corePort: CoreDiffTraceTransport) {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), name, autoStartLoops: autoStartLoops)
        pair.transports = true
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        return (pair, corePort)
    }

    @Test("A join admitted through an attached port: the admission runs once, and the join reports it admitted (MF3)", arguments: [JoinAdmission.notAdmitted, .admitted, .admittedCompletesInTurn])
    func admissionThroughTheStoredBinding(admission: JoinAdmission) async throws {
        let (pair, corePort) = await attachedPair("admit-\(admission)")
        corePort.admission = admission
        let core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        #expect(core == .joined(allowed: true, admitted: admission.isAdmitted), "core \(core)")
        let coreAdmits = corePort.trace.all.filter { $0.hasPrefix("admitJoiningSession") }
        #expect(coreAdmits.count == 1, "core \(coreAdmits)")
        await pair.expectClean("after the admitted join")
    }

    @Test("No port attached: the admission is skipped and the join isn't admitted (MF3)")
    func admissionWithoutAPort() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "admit-none")
        let core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        #expect(core == .joined(allowed: true, admitted: false), "core \(core)")
    }

    @Test("An admission that re-enters the keeper ends the land in its step on the core (callOut), and the join ends landShuttingDown with its reservation (MF3, plan §3.6)")
    func admissionReentryEndsTheLand() async throws {
        let (pair, corePort) = await attachedPair("admit-reentry")
        let source = try #require(pair.source)
        corePort.admission = .admitted
        corePort.armAdmissionReentry(source)
        var core: CoreDiffJoinResult?
        let read = await readHoldingFailureTeardown(pair, step: {
            core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        }, read: { await pair.harness.differentialRead() })
        guard case let .failed(error)? = core else { Issue.record("the join wasn't refused: \(String(describing: core))"); return }
        #expect(error.contains("landShuttingDown"), "\(error)")
        #expect(read.failure?.kind == .keeperReentry, "\(String(describing: read.failure))")
        #expect(read.model.players.isEmpty, "\(read.model.players.keys)")
    }

    @Test("requestJoinSyncTurn with joins waiting runs one sync-only turn; with none waiting it runs none, and on a draining land it does nothing (MF4)", arguments: [false, true])
    func requestJoinSyncTurn(periodic: Bool) async throws {
        let (pair, corePort) = await attachedPair("join-sync-\(periodic)", autoStartLoops: periodic)
        corePort.trace.clear()
        // None waiting: no turn.
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.requestJoinSyncTurn) }) else {
            Issue.record("the core's request wasn't answered .done"); return
        }
        #expect(await pair.harness.differentialRead().model.joinSyncRequestTurnsForTesting == 0)
        corePort.trace.clear()
        corePort.joinsAwaiting = true
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.requestJoinSyncTurn) }) else {
            Issue.record("the core's request wasn't answered .done"); return
        }
        let coreTurns = await pair.harness.differentialRead().model.joinSyncRequestTurnsForTesting
        #expect(coreTurns == 1, "turns: core \(coreTurns)")
        // The reads before the phase: the joins, then (periodic) `periodicJoinSyncAllowed`'s.
        let beforePhase = corePort.trace.all.prefix { !$0.hasPrefix("runSyncPhaseInTurn") }
        #expect(beforePhase.count == (periodic ? 2 : 1) && beforePhase.allSatisfy { $0 == "hasJoinsAwaitingSync" }, "\(corePort.trace.all)")
        // Draining: a no-op, answered.
        await pair.harness.markDraining(cause: .forceShutdown)
        corePort.trace.clear()
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.requestJoinSyncTurn) }) else {
            Issue.record("the draining core's request wasn't answered"); return
        }
        #expect(corePort.trace.all.isEmpty, "\(corePort.trace.all)")
        #expect(await pair.harness.differentialRead().model.joinSyncRequestTurnsForTesting == 1)
    }
}

/// K2-2 commit 3c: the sync follow-ups on the core, each a tracked request under `.land` whose
/// effect carries its follow-up's ID (rev 3's MF5), and the tickless refusal lifted (MF6).
extension KeeperCoreDifferentialTests {
    private func noFollowUpLeft(_ harness: KeeperCoreHarness, sourceLocation: SourceLocation = #_sourceLocation) async {
        let read = await harness.differentialRead()
        #expect(read.violations.isEmpty, "\(read.violations)", sourceLocation: sourceLocation)
        #expect(read.model.requestedSyncWork == 0 && read.pendingSyncTurnAfterTurn == "-", "work \(read.model.requestedSyncWork), slot \(read.pendingSyncTurnAfterTurn)", sourceLocation: sourceLocation)
        #expect(read.model.joinSyncTurnBinding == nil && read.model.inTurnDrainRetryBinding == nil, sourceLocation: sourceLocation)
        #expect(read.coreWaitsLeft == 0, "waits \(read.coreWaitsLeft)", sourceLocation: sourceLocation)
    }

    private func phases(_ trace: CoreDiffTrace) -> Int { trace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count }

    @Test("A follow-up a tick's phase asks for runs on the core: a sync-only turn after the turn, one after the writer drained, or a join-sync turn that finds no join waiting; the work it began ends, and nothing is left (MF5)",
          arguments: [CoreDiffTraceTransport.FollowUp.keptEvents, .deferred, .joinsAwaiting])
    func followUpRunsOnTheCore(followUp: CoreDiffTraceTransport.FollowUp) async throws {
        let pair = try await TracePair.make("follow-up-\(followUp)")
        pair.coreTransport.followUp = followUp
        pair.coreTransport.followUpPhasesLeft = 1
        // The tick's own read schedules the join-sync turn; the turn's read finds none waiting.
        pair.coreTransport.joinsAwaitingReadsLeft = 1
        await harnessTick(pair)
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        let expectedPhases = followUp == .joinsAwaiting ? 1 : 2
        #expect(phases(pair.coreTrace) == expectedPhases, "\(pair.coreTrace.all)")
        if followUp == .deferred { #expect(pair.coreTrace.all.contains("waitForWriterDrain"), "\(pair.coreTrace.all)") }
        await noFollowUpLeft(pair.harness)
    }

    @Test("#1234 MF2: a follow-up whose keeper is gone returns no input, and its work stays as it was (no abandonment step), though the keeper is a flow host")
    func ownerGoneFollowUpEndsNothing() async throws {
        let coreTransport = CoreDiffTraceTransport(CoreDiffTrace())
        coreTransport.followUp = .keptEvents
        coreTransport.followUpPhasesLeft = 1
        let hold = WatermarkGate()
        defer { hold.release() }
        weak var weakSource: LandKeeper<CoreDiffState>?
        let harness: KeeperCoreHarness
        do {
            let shape = CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)
            let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(shape), initialState: CoreDiffState(), enableLiveStateHashRecording: true,
                                                   autoStartLoops: false, landID: "core-diff:owner-gone:\(UUID().uuidString)", transport: nil)
            await source.awaitInitialization()
            let recorder = try #require(await source.getReevaluationRecorder())
            await recorder.setMetadata(ReevaluationRecordMetadata(landID: "core-diff", landType: "core-diff", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                                                                  metadata: [:], landDefinitionID: "core-diff", rngSeed: 1, version: ReevaluationRecordVersion.current))
            harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: coreTransport))
            await harness.start()
            harness.followUpHold.arm(hold)
            let deadline = ContinuousClock.now
            await harness.drive(.syncDue(now: deadline - .milliseconds(1), tickDeadline: deadline, foldPending: false))
            let fold = await harness.flushedFolds.last
            await harness.drive(.tickDue(fold: fold, foldStart: fold.map { _ in deadline + .milliseconds(20) }))
            await harness.waitForSubmissions()
            guard await hold.waitUntilEntered("the follow-up's wake") else { return }
            weakSource = source
        }
        // The keeper is gone: the held worker finds its owner released and returns no input.
        try #require(weakSource == nil, "the source keeper is still held")
        let before = await harness.differentialRead().model.requestedSyncWork
        let recordsBefore = await harness.syncFollowUpRecords
        try #require(before == 1 && recordsBefore == 1, "work \(before), records \(recordsBefore)")
        hold.release()
        guard await harness.followUpWakes.waitFor("wake 0") else { Issue.record("the held worker never returned"); return }
        #expect(await harness.waitForQuiescence(.requests))
        // As before the keeper hosted flows: the nil completion ends nothing.
        let after = await harness.differentialRead().model.requestedSyncWork
        #expect(after == before, "the owner-gone nil ended the follow-up's work: \(after)")
        #expect(await harness.syncFollowUpRecords == recordsBefore, "the owner-gone nil ended the follow-up's record")
    }

    @Test("An .afterTurn slot that .syncTurnNow consumed while its wake was in flight, and whose phase armed a second slot: the second wake runs it, the first finds nothing, and the work ends once per slot (MF5 invariant: the slot owns the work)")
    func consumedSlotAndASecondArm() async throws {
        let pair = try await TracePair.make("follow-up-consumed")
        pair.coreTransport.followUp = .keptEvents
        pair.coreTransport.followUpPhasesLeft = 2
        let hold = WatermarkGate(), holdB = WatermarkGate()
        defer { hold.release(); holdB.release() }
        pair.harness.followUpHold.arm(hold)
        await harnessTick(pair)
        guard await hold.waitUntilEntered("the first wake") else { return }
        // B's wake is held too, so no worker can change the count before it is read.
        pair.harness.followUpHold.arm(holdB)
        // Consumes A's slot (its work ends) and arms B.
        _ = await pair.harness.syncTurnNow(via: pair.coreTransport, reason: .syncNow)
        // A's record and B's, both wakes held: checked at once, so a `.syncTurnNow` that left
        // A's slot armed (B never made) fails here, not at the hang bound.
        let records = await pair.harness.syncFollowUpRecords
        guard records == 2 else { Issue.record("follow-up records after .syncTurnNow: \(records), expected A's and B's"); return }
        guard await holdB.waitUntilEntered("B's wake") else { return }
        holdB.release()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        #expect(phases(pair.coreTrace) == 3, "tick, syncTurnNow, B's wake: \(pair.coreTrace.all)")
        hold.release()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 2) else { return }
        #expect(phases(pair.coreTrace) == 3, "A's late wake found no slot: \(pair.coreTrace.all)")
        await noFollowUpLeft(pair.harness)
    }

    /// The reversed release of `consumedSlotAndASecondArm` (Review r4 on #1037; P-B9): A's old
    /// wake lands first, after `.syncTurnNow` consumed A's slot and armed B's. It runs B's slot,
    /// so the work ends there, while B's request stays open until B's own wake returns and finds
    /// no slot (plan, PR B).
    @Test("An old .afterTurn wake released before the new one runs the new slot; the work ends then, the new wake's request stays open until it finds nothing")
    func consumedSlotOldWakeFirst() async throws {
        let pair = try await TracePair.make("follow-up-consumed-reversed")
        pair.coreTransport.followUp = .keptEvents
        pair.coreTransport.followUpPhasesLeft = 2
        let hold = WatermarkGate(), holdB = WatermarkGate()
        defer { hold.release(); holdB.release() }
        pair.harness.followUpHold.arm(hold)
        await harnessTick(pair)
        guard await hold.waitUntilEntered("the first wake") else { return }
        pair.harness.followUpHold.arm(holdB)
        _ = await pair.harness.syncTurnNow(via: pair.coreTransport, reason: .syncNow)
        let records = await pair.harness.syncFollowUpRecords
        guard records == 2 else { Issue.record("follow-up records after .syncTurnNow: \(records), expected A's and B's"); return }
        guard await holdB.waitUntilEntered("B's wake") else { return }
        // A's old wake first.
        hold.release()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        let afterA = await pair.harness.differentialRead()
        let recordsAfterA = await pair.harness.syncFollowUpRecords
        let openAfterA = await pair.harness.openRequests
        #expect(recordsAfterA == 1 && openAfterA == 1, "B's request is still open: records \(recordsAfterA), open \(openAfterA)")
        #expect(afterA.pendingSyncTurnAfterTurn == "-", "no slot left after A's wake")
        #expect(phases(pair.coreTrace) == 3, "A's old wake ran B's slot: \(pair.coreTrace.all)")
        #expect(afterA.model.requestedSyncWork == 0, "the work ended once B's slot ran")
        holdB.release()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 2) else { return }
        #expect(phases(pair.coreTrace) == 3, "B's wake found no slot: \(pair.coreTrace.all)")
        await noFollowUpLeft(pair.harness)
    }

    @Test("A writer-drain retry waiting on a back-pressured port: an attach of another port cancels its request and its worker (#988), the binding clears and the work ends; the old wake never runs a turn (MF5, the open question's answer)")
    func attachCancelsTheWriterDrainRetry() async throws {
        let pair = try await TracePair.make("follow-up-rebind")
        pair.coreTransport.followUp = .deferred
        pair.coreTransport.followUpPhasesLeft = 1
        pair.coreTransport.drainBlocks = true
        await harnessTick(pair)
        guard await pair.coreTransport.drainEntered.waitFor("drain entered") else { Issue.record("the retry never waited"); return }
        #expect(await pair.harness.differentialRead().model.requestedSyncWork == 1)
        let next = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.drive(.setTransport(next, owner: pair.harness.owner))
        // The attach's step cancels the retry's request at its end: checked at once, so a step
        // that doesn't fails here instead of at the hang bound.
        guard await pair.harness.openRequests == 0 else { Issue.record("the attach left the retry's request open"); return }
        guard await pair.coreTransport.drainEntered.waitFor("drain cancelled") else { Issue.record("the retry's wait wasn't cancelled"); return }
        // The cancelled worker's wake is a late result (`handleLateResult`), no step.
        guard await pair.harness.followUpWakes.waitFor("wake 0") else { Issue.record("the cancelled worker never returned"); return }
        #expect(phases(pair.coreTrace) == 1 && phases(next.trace) == 0, "\(pair.coreTrace.all), \(next.trace.all)")
        await noFollowUpLeft(pair.harness)
    }

    @Test("A bound requester's follow-up (a core never attached): the wake runs through the requester's port, the binding acceptsSyncTurn makes (MF5)")
    func boundRequesterFollowUp() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "follow-up-bound")
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        port.followUp = .keptEvents
        port.followUpPhasesLeft = 1
        _ = await pair.harness.syncTurnNow(via: port, reason: .syncNow)
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        #expect(port.trace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count == 2, "\(port.trace.all)")
        await noFollowUpLeft(pair.harness)
    }

    @Test("A tickless land with a transport is no longer refused: an input turn and an admitted join (its drain queued in the admission's step, 3b) step on the core (MF6)")
    func ticklessWithATransport() async throws {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "tickless-port")
        pair.transports = true
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        corePort.admission = .admittedCompletesInTurn
        await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        let core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        #expect(core == .joined(allowed: true, admitted: true), "core \(core)")
        await pair.expectClean("after the admitted tickless join")
        #expect(await pair.harness.differentialRead().violations.isEmpty)
    }
}

/// K2-2 plan §3.2: a tickless land's server input on the core, the `.serverInput` input.
extension KeeperCoreDifferentialTests {
    private func coreServerInput(_ pair: CoreDiffPair, _ input: any ServerInputPayload) async -> ServerInputOutcome? {
        guard case let .success(outcome)? = await resultWithinHangBound(Task { try await pair.harness.submitServerInput(input) }) else {
            Issue.record("the core's server input wasn't answered"); return nil
        }
        return outcome
    }

    @Test("A tickless server input steps on the core: accepted, applied in an input turn its kick queued, and the kick's work ended by that turn (§3.2)")
    func ticklessServerInput() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "server-input")
        guard let core = await coreServerInput(pair, CoreDiffServerInput(n: 9)) else { return }
        #expect({ if case .accepted = core { true } else { false } }(), "core \(core)")
        // The kick's drain is queued in the input's step, or has stepped already: checked at once,
        // so a step that doesn't queue it fails here, not at the hang bound.
        let queued = await pair.harness.queuedInputs, drained = await pair.harness.steppedCount("inputDrainDue")
        let drainQueued = queued > 0 || drained > 0
        guard drainQueued else { Issue.record("the server input's step queued no drain"); return }
        // The turn's record taken answers the kick's wait (`.recordTaken`).
        guard await pair.harness.waitForInputs(named: "recordTaken", count: 1) else { return }
        let read = await pair.harness.differentialRead()
        #expect((read.model.state as! CoreDiffState).log.contains("input:9"), "\((read.model.state as! CoreDiffState).log)")
        #expect(read.model.debugInFlightWork == 0 && read.coreWaitsLeft == 0, "work \(read.model.debugInFlightWork), waits \(read.coreWaitsLeft)")
        #expect(read.violations.isEmpty, "\(read.violations)")
        await pair.expectClean("after the server input's turn")
    }

    @Test("A refused tickless server input (an undeclared type) is refused as an unknown type, and begins no work and queues no drain (§3.2)")
    func ticklessServerInputRefused() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "server-input-refused")
        guard let core = await coreServerInput(pair, CoreDiffUndeclaredServerInput(n: 1)) else { return }
        #expect(core == .refused(.unknownType), "core \(core)")
        let read = await pair.harness.differentialRead()
        #expect(read.model.debugInFlightWork == 0 && read.coreWaitsLeft == 0 && !read.model.inputDrainScheduled)
        await pair.expectClean("after the refusal")
    }

    @Test("A tickless server input while frozen is held and kicks nothing; the resume kicks it once, and its turn ends that work (§3.2: the work begins once per input)")
    func ticklessServerInputWhileFrozen() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "server-input-frozen")
        guard case .success(.frozen(.drained))? = await resultWithinHangBound(Task { try await pair.harness.call(.freeze(generation: 1, timeout: .seconds(5))) }) else {
            Issue.record("the core didn't freeze"); return
        }
        guard let core = await coreServerInput(pair, CoreDiffServerInput(n: 9)) else { return }
        // Held, not refused: the input is taken with its sequence and applied after the resume.
        #expect({ if case .accepted = core { true } else { false } }(), "core \(core)")
        let held = await pair.harness.differentialRead()
        #expect(held.model.serverInputsHeldWhileFrozen.count == 1 && held.model.debugInFlightWork == 0 && held.coreWaitsLeft == 0,
                "held \(held.model.serverInputsHeldWhileFrozen.count), work \(held.model.debugInFlightWork), waits \(held.coreWaitsLeft)")
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.resume(generation: 1)) }) else {
            Issue.record("the core's resume wasn't answered"); return
        }
        // The turn's record taken answers the kick's wait (`.recordTaken`).
        guard await pair.harness.waitForInputs(named: "recordTaken", count: 1) else { return }
        let read = await pair.harness.differentialRead()
        #expect((read.model.state as! CoreDiffState).log.contains("input:9"), "\((read.model.state as! CoreDiffState).log)")
        #expect(read.model.debugInFlightWork == 0 && read.coreWaitsLeft == 0, "work \(read.model.debugInFlightWork), waits \(read.coreWaitsLeft)")
        await pair.expectClean("after the resumed input's turn")
    }
}

/// Review r1 on #990: the detach keeps a bound requester's retry, a refused port call ends a
/// tickless turn record, and the `.control` inputs step on a closed intake.
extension KeeperCoreDifferentialTests {
    @Test("A nil attach on a never-attached land keeps a bound requester's writer-drain retry: once the writer drains, the retry runs its sync-only turn, and no work is left (Review r1 on #990, MF2)")
    func nilAttachKeepsABoundRetry() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "nil-attach-retry")
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        corePort.followUp = .deferred
        corePort.followUpPhasesLeft = 1
        corePort.drainBlocks = true
        _ = await pair.harness.syncTurnNow(via: corePort, reason: .syncNow)
        guard await corePort.drainEntered.waitFor("drain entered") else {
            Issue.record("the retry never waited"); return
        }
        await pair.harness.drive(.setTransport(nil, owner: pair.harness.owner))
        guard await pair.harness.waitForInputs(named: "setTransport", count: 1) else { return }
        // Read at once: a detach that cancels the retry fails here, not at the hang bound.
        guard await pair.harness.openRequests == 1 else { Issue.record("the nil attach cancelled the core's retry"); return }
        corePort.releaseDrain()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        let phases = corePort.trace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count
        #expect(phases == 2, "core \(corePort.trace.all)")
        #expect(corePort.drainEntered.events.contains("drain released"), "\(corePort.drainEntered.events)")
        let read = await pair.harness.differentialRead()
        #expect(read.model.requestedSyncWork == 0 && read.model.inTurnDrainRetryBinding == nil && read.coreWaitsLeft == 0 && read.violations.isEmpty,
                "work \(read.model.requestedSyncWork), waits \(read.coreWaitsLeft), \(read.violations)")
    }

    /// Review r1 on #1063: on a live core keeper, `hasRequestedSyncWorkForTesting` and
    /// `waitForRequestedSyncTurnsForTesting` read the core's count, not the keeper's idle model.
    /// A writer-drain retry held at the drain keeps one unit of work open; the wait parks on the
    /// core until the drain is released and the retry ran.
    @Test("A live core keeper's requested-sync-work reads and wait follow the core's retry")
    func requestedSyncWorkFollowsTheCore() async throws {
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        port.followUp = .deferred
        port.followUpPhasesLeft = 1
        port.drainBlocks = true
        let keeper = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)),
                                               initialState: CoreDiffState(), autoStartLoops: false, landID: "sync-work-core-\(UUID().uuidString)", transport: port)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let parked = TestGate()
        parked.open()
        await core.onSyncWorkWaitParkForTesting { Task { await parked.arrive() } }
        _ = await keeper.syncTurnNow(via: port, reason: .syncNow)
        defer { port.releaseDrain() }
        guard await port.drainEntered.waitFor("drain entered") else { Issue.record("the retry never waited"); return }
        #expect(await keeper.hasRequestedSyncWorkForTesting, "the read missed the core's open retry")
        // A caller cancelled before its call sends nothing: no wait parks for it (Review r2).
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await keeper.waitForRequestedSyncTurnsForTesting()
        }
        await cancelled.value
        #expect(await core.barrierWaitersForTesting() == 0, "a cancelled caller parked a wait")
        // A caller cancelled while parked is withdrawn by the core's barrier: no entry stays
        // (Review r2 on #1063).
        let withdrawn = Task { await keeper.waitForRequestedSyncTurnsForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's sync work"); port.releaseDrain(); return
        }
        #expect(await core.barrierWaitersForTesting() == 1)
        withdrawn.cancel()
        guard case .finished = await raceDeadline(.seconds(10), { await withdrawn.value }) else {
            Issue.record("a cancelled wait never returned"); port.releaseDrain(); return
        }
        #expect(await core.barrierWaitersForTesting() == 0, "a withdrawn caller left its wait")
        let waiter = Task { await keeper.waitForRequestedSyncTurnsForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(2) }) else {
            Issue.record("the wait didn't park on the core's sync work"); port.releaseDrain(); return
        }
        // A level, not a crossing (Review r3 on #1063): with one follow-up open, a caller that
        // waits for at most one returns at once and parks nothing.
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.waitForRequestedSyncTurnsForTesting(atMost: 1) }) else {
            Issue.record("a wait whose level was already reached parked"); return
        }
        #expect(await core.barrierWaitersForTesting() == 1, "the level wait parked")
        port.releaseDrain()
        if case .timedOut = await raceDeadline(.seconds(10), { await waiter.value }) {
            Issue.record("the wait never returned"); return
        }
        #expect(await !keeper.hasRequestedSyncWorkForTesting)
        #expect(await core.differentialRead().model.requestedSyncWork == 0)
        await keeper.forceShutdown()
    }

    /// Review r2 on #1063, MF2: a writer-drain retry cancelled by an attach ends its work in
    /// `handleAbandoned`, not in a step through `handle`: the parked wait is answered there too.
    @Test("A requested-sync-work wait parked on a retry that an attach abandons returns")
    func abandonedRetryAnswersTheSyncWorkWait() async throws {
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        port.followUp = .deferred
        port.followUpPhasesLeft = 1
        port.drainBlocks = true
        defer { port.releaseDrain() }
        let keeper = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)),
                                               initialState: CoreDiffState(), autoStartLoops: false, landID: "sync-work-abandon-\(UUID().uuidString)", transport: port)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let parked = TestGate()
        parked.open()
        await core.onSyncWorkWaitParkForTesting { Task { await parked.arrive() } }
        _ = await keeper.syncTurnNow(via: port, reason: .syncNow)
        guard await port.drainEntered.waitFor("drain entered") else { Issue.record("the retry never waited"); return }
        let waiter = Task { await keeper.waitForRequestedSyncTurnsForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's sync work"); return
        }
        // The attach cancels the retry left on the old port; its drain stays held.
        await keeper.setTransport(CoreDiffTraceTransport(CoreDiffTrace()))
        if case .timedOut = await raceDeadline(.seconds(10), { await waiter.value }) {
            Issue.record("the wait stranded after the retry was abandoned"); return
        }
        #expect(await core.differentialRead().model.requestedSyncWork == 0)
        await keeper.forceShutdown()
    }

    @Test("A real detach (after an attach) keeps the retry's request, and the retry's wake refuses the detached port: no turn, and its work ends (Review r1 on #990, MF2)")
    func detachRefusesTheOldPortAtTheWake() async throws {
        let pair = try await TracePair.make("detach-retry")
        pair.coreTransport.followUp = .deferred
        pair.coreTransport.followUpPhasesLeft = 1
        pair.coreTransport.drainBlocks = true
        // A sync-only turn through the attached port, deferred by back-pressure: the retry waits.
        _ = await pair.harness.syncTurnNow(via: pair.coreTransport, reason: .syncNow)
        guard await pair.coreTransport.drainEntered.waitFor("drain entered") else {
            Issue.record("the retry never waited"); return
        }
        await pair.harness.drive(.setTransport(nil, owner: pair.harness.owner))
        guard await pair.harness.waitForInputs(named: "setTransport", count: 1) else { return }
        guard await pair.harness.openRequests == 1 else { Issue.record("the detach cancelled the core's retry"); return }
        pair.coreTransport.releaseDrain()
        guard await pair.harness.waitForInputs(named: "syncFollowUpDue", count: 1) else { return }
        let phases = pair.coreTrace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count
        #expect(phases == 1, "only the deferred phase: core \(pair.coreTrace.all)")
        let read = await pair.harness.differentialRead()
        #expect(read.model.requestedSyncWork == 0 && read.model.inTurnDrainRetryBinding == nil && read.coreWaitsLeft == 0,
                "work \(read.model.requestedSyncWork), waits \(read.coreWaitsLeft)")
    }

    /// The core's refused port call on a tickless land with a recorder: the failure's record
    /// ("terminal"), then exactly one turn end.
    private func expectTerminalThenTurnEnd(_ pair: CoreDiffPair, _ tracker: ReevaluationSubmissionTracker, sourceLocation: SourceLocation = #_sourceLocation) async {
        let after = await pair.harness.differentialRead()
        #expect(after.failure?.kind == .keeperReentry, "\(String(describing: after.failure))", sourceLocation: sourceLocation)
        let trace = tracker.traceForTesting
        #expect(trace == ["terminal", "endTurn"], "the failure's record, then one turn end: \(trace)", sourceLocation: sourceLocation)
    }

    @Test("A re-entering witness or fold read on a tickless land with a recorder: the attach's refused call ends the turn record once, after the failure's record (the stated contract change, commit 4) (Review r1 on #990, should 1)",
          arguments: [false, true])
    func ticklessRefusedAttachEndsTheTurnRecord(foldRead: Bool) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "attach-reentry-tickless-\(foldRead)", records: true)
        let source = try #require(pair.source)
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        if foldRead {
            corePort.armFoldsReentry(source)
        } else {
            corePort.armWitnessReentry(source)
        }
        let stored = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        }, read: { await pair.harness.differentialRead().attachedTransport })
        #expect(stored == "-", "the refused attach stored no port: \(stored)")
        await expectTerminalThenTurnEnd(pair, tracker)
    }

    @Test("A re-entering joins read in a tickless requestJoinSyncTurn: the refused read ends the turn record once, after the failure's record (Review r1 on #990, should 1)")
    func ticklessRefusedJoinsReadEndsTheTurnRecord() async throws {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "joins-reentry-tickless", records: true)
        pair.transports = true
        let source = try #require(pair.source)
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        corePort.joinsAwaiting = true
        corePort.armJoinsReentry(source, onRead: 1)
        _ = try? await pair.harness.call(.requestJoinSyncTurn)
        await expectTerminalThenTurnEnd(pair, tracker)
    }

    @Test("The three new .control inputs step on a closed intake, where an ordinary input is refused (Review r1 on #990, should 4)")
    func controlInputsStepOnAClosedIntake() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "closed-intake")
        guard await pair.harness.closeIntake() else { return }
        // An ordinary input (`.awaitInitialized`, then `.awaitActionResult`, were the example until
        // 4d-4 and Review r1 on #1063 made them `.control`).
        let refused = await resultWithinHangBound(Task { try await pair.harness.call(.tickDue(fold: nil, foldStart: nil)) })
        guard case let .failure(error)? = refused, error as? TurnError == .closed else {
            Issue.record("an ordinary input wasn't refused TurnError.closed on a closed intake: \(String(describing: refused))"); return
        }
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        // `drive` steps on the actor before it returns: the count is read at once, so a
        // `.normal` policy (refused here) fails on the value, not at the hang bound.
        await pair.harness.drive(.setTransport(port, owner: pair.harness.owner))
        let attaches = await pair.harness.steppedCount("setTransport")
        guard attaches == 1 else { Issue.record("the attach didn't step on a closed intake: \(attaches)"); return }
        guard case .success(.done)? = await resultWithinHangBound(Task { try await pair.harness.call(.requestJoinSyncTurn) }) else {
            Issue.record("requestJoinSyncTurn wasn't answered on a closed intake"); return
        }
        await pair.harness.drive(.syncFollowUpDue(id: 999))
        let wakes = await pair.harness.steppedCount("syncFollowUpDue")
        guard wakes == 1 else { Issue.record("the follow-up's wake didn't step on a closed intake: \(wakes)"); return }
        #expect(await pair.harness.differentialRead().attachedTransport != "-")
    }
}

/// K2-2 commit 4 (plan §14.1): the join's admission in the core's step returns the clear it
/// makes, and the core records it there, in the admission's step.
@Suite("The core records the admission's clear in its step (#700 K2-2 commit 4)", .timeLimit(.minutes(1)))
struct KeeperCoreInStepAdmissionTests {
    private func recordingPair(_ name: String, tick: Bool, records: Bool = true, corePort: any LandKeeperTransport) async -> CoreDiffPair {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false), name, records: records)
        pair.transports = true
        await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))
        return pair
    }

    @Test("A superseding admission's clear, returned by the in-step admission, is numbered once in the core's step, and the land doesn't fail (plan §14.1)", arguments: [true, false])
    func clearRecordedInTheStep(tick: Bool) async throws {
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        let pair = await recordingPair("in-step-clear-\(tick)", tick: tick, corePort: corePort)
        corePort.admission = .admitted
        corePort.clearOnAdmission = PlayerID("p1")
        let core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        #expect(core == .joined(allowed: true, admitted: true), "core \(core)")
        #expect(corePort.inStepRecords.events == ["true"], "\(corePort.inStepRecords.events)")
        let coreClears = corePort.clearsNumbered.events
        #expect(coreClears.count == 1, "core \(coreClears)")
        #expect(await pair.harness.differentialRead().failure == nil)
        await pair.expectClean("after the superseding admission's clear")
    }

    @Test("Without a recorder the in-step admission is told not to record: no clear is made, and the join is admitted (plan §14.1)")
    func noRecorderNoClear() async throws {
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        let pair = await recordingPair("in-step-clear-unrecorded", tick: true, records: false, corePort: corePort)
        corePort.admission = .admitted
        corePort.clearOnAdmission = PlayerID("p1")
        let core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        #expect(core == .joined(allowed: true, admitted: true), "core \(core)")
        #expect(corePort.inStepRecords.events == ["false"], "\(corePort.inStepRecords.events)")
        #expect(corePort.clearsNumbered.events.isEmpty)
        await pair.expectClean("after the unrecorded admission")
    }

    @Test("A clear whose factory re-enters the keeper, numbered in the admission's step, ends the land there: the join is refused landShuttingDown and the land fails .keeperReentry (plan §14.1)", arguments: [true, false])
    func reenteringClearFactoryEndsTheLand(tick: Bool) async throws {
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        let pair = await recordingPair("in-step-clear-reentry-\(tick)", tick: tick, corePort: corePort)
        let source = try #require(pair.source)
        corePort.admission = .admitted
        corePort.clearOnAdmission = PlayerID("p1")
        corePort.armClearFactoryReentry(source)
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let lateBefore = await source.lateReentriesAppliedForTesting
        var core: CoreDiffJoinResult?
        let read = await readHoldingFailureTeardown(pair, step: {
            core = await coreJoin(pair, "p1", "c1", admitThroughTransport: true)
        }, read: { await pair.harness.differentialRead() })
        guard case let .failed(error)? = core else { Issue.record("the join wasn't refused: \(String(describing: core))"); return }
        #expect(error.contains("landShuttingDown"), "\(error)")
        #expect(read.failure?.kind == .keeperReentry, "\(String(describing: read.failure))")
        #expect(corePort.clearsNumbered.events.first == "re-enter submitSyncStream from the clear's factory", "\(corePort.clearsNumbered.events)")
        // The site's own guard ended the land, not a backstop (Review r1 on #997, should 1).
        #expect(await source.lateReentriesAppliedForTesting == lateBefore, "no backstop applied the refusal")
        if !tick {
            // The tickless record ends after the failure's record, once (the clear's marker may
            // come first).
            let trace = tracker.traceForTesting
            #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                    "the failure's record, then one turn end: \(trace)")
        }
    }
}

/// K2-2 commit 4 (plan §14.2): the attached gate's copy follows every write of the attached
/// transport, a refused attach included.
@Suite("The attached gate's copy follows the attached transport (#700 K2-2 commit 4)", .timeLimit(.minutes(1)))
struct KeeperCoreAttachedGateTests {
    @Test("A side built with a transport seeds the gate's copy with it, before any step reads it (Review r2 mutants on #997: the init's seed)")
    func initSeedsTheCopy() async throws {
        let source = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false)),
                                               initialState: CoreDiffState(), autoStartLoops: false, landID: "core-diff:gate-seed:\(UUID().uuidString)")
        await source.awaitInitialization()
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        // Read from the store's reference to the side's gate box, which the store takes at its
        // init: no step and no borrow (the store isn't bound yet), so the debug assert at a
        // step's end can't stand in for the read, and a missing seed fails here.
        let twin = await source.coreTwinForTesting(transport: port)
        let seeded = twin.store.attachedGate.port.map { ObjectIdentifier($0 as AnyObject) }
        #expect(seeded == ObjectIdentifier(port), "the copy holds the side's transport from the init: \(String(describing: seeded))")
    }

    @Test("A second attach replaces the copy with the new instance; a refused attach after it leaves the old port in both the side and the copy (plan §14.2)")
    func refusedAttachKeepsTheCopy() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "gate-copy")
        let source = try #require(pair.source)
        let first = CoreDiffTraceTransport(CoreDiffTrace()), second = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.drive(.setTransport(first, owner: pair.harness.owner))
        await pair.harness.drive(.setTransport(second, owner: pair.harness.owner))
        let replaced = await pair.harness.attachedGate()
        #expect(replaced.matches && replaced.id == ObjectIdentifier(second), "the second attach writes the copy: \(replaced)")
        let refused = CoreDiffTraceTransport(CoreDiffTrace())
        refused.armWitnessReentry(source)
        let gate = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.setTransport(refused, owner: pair.harness.owner))
        }, read: { await pair.harness.attachedGate() })
        #expect(gate.id == ObjectIdentifier(second) && gate.matches, "the refused attach changed nothing: \(gate)")
        #expect(refused.witnessCount == 1 && second.witnessCount == 1, "witness: refused \(refused.witnessCount), second \(second.witnessCount)")
    }
}

/// K2-2 commit 4d-1 (plan §14.2, §15's table): the facade's attach and sync queries on the live
/// owner (`KeeperOwner.swift`), outside a step and from inside one.
@Suite("The facade's attach and sync queries on the core (#700 K2-2 commit 4d-1)", .timeLimit(.minutes(1)))
struct KeeperFacadeSyncEntryTests {
    /// The table's rows.
    enum Entry: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case setTransport, syncTurnNow, settleTurn, syncTurnTicket, requestJoinSyncTurn, debugResume
        var testDescription: String { rawValue }
        /// What the refused call answers on the facade.
        var refusedAnswer: String {
            switch self {
            case .setTransport, .requestJoinSyncTurn, .debugResume: "-"
            case .syncTurnNow: "skipped"
            case .settleTurn: "closed -"
            case .syncTurnTicket: "nil"
            }
        }
    }

    /// The gate a refusal closes.
    enum Gate: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// A port attached: the attached gate's copy holds it.
        case attached
        /// No port attached, a requester bound (`syncTurnTicket`): the requester box holds it.
        case requester
        var testDescription: String { rawValue }
    }

    private static func describe(_ outcome: KeeperSettleTurnOutcome) -> String {
        switch outcome {
        case .settled(_, _, _, let planned): "settled planned=\(planned)"
        case .timedOut: "timedOut"
        case .released: "released"
        case .closed(let failure): "closed \(failure.map { "\($0.kind)" } ?? "-")"
        case .refused(let refusal): "refused \(refusal)"
        case .failed(let failure): "failed \(failure.kind)"
        }
    }

    private static func describe(_ outcome: LandSettleTurnOutcome<CoreDiffState>) -> String {
        switch outcome {
        case .settled(_, _, _, let planned): "settled planned=\(planned)"
        case .timedOut: "timedOut"
        case .released: "released"
        case .closed(let failure): "closed \(failure.map { "\($0.kind)" } ?? "-")"
        case .refused(let refusal): "refused \(refusal)"
        case .failed(let failure): "failed \(failure.kind)"
        }
    }

    private static let fence = KeeperSettleFence(generation: 1, deadline: ContinuousClock.now + .seconds(3600))

    /// The port's gate closes so far.
    private static func closes(_ port: CoreDiffTraceTransport) -> Int {
        port.trace.all.filter { $0.hasPrefix("closeOutputs") }.count
    }

    /// The facade's call of `entry` through `port`, as the callback makes it.
    private static func call(_ entry: Entry, on turns: isolated LiveLandTurns, via port: CoreDiffTraceTransport) -> String {
        switch entry {
        case .setTransport: turns.setTransport(nil); return "-"
        case .syncTurnNow: return "\(turns.syncTurnNow(via: port, reason: .syncNow))"
        case .settleTurn: return describe(turns.settleTurn(via: port, fence: fence))
        case .syncTurnTicket: return turns.syncTurnTicket(via: port) == nil ? "nil" : "ticket"
        case .requestJoinSyncTurn: turns.requestJoinSyncTurn(); return "-"
        case .debugResume: turns.debugResume(generation: 1); return "-"
        }
    }

    /// A frozen tickless core with one player, its gate set up as `gate` says.
    private static func frozenPair(_ name: String, _ gate: Gate) async -> (pair: CoreDiffPair, corePort: CoreDiffTraceTransport) {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), name)
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        if gate == .attached {
            pair.transports = true
            await pair.harness.setTransport(corePort)
        }
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)
        if gate == .requester {
            #expect(await pair.harness.syncTurnTicket(via: corePort) != nil)
            #expect(await pair.harness.hasBoundRequester(), "the requester is bound")
        }
        return (pair, corePort)
    }

    @Test("Outside a step each entry forwards to its core input or query: the attach, a ticket, a sync-only turn, a join-sync turn, a settle and a detach each step and leave the core clean (plan §15, 4d-1)")
    func entriesForwardOutsideAStep() async throws {
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-forward")
        pair.transports = true
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.setTransport(corePort)
        #expect(await pair.harness.steppedCount("setTransport") == 1, "the attach stepped once, before the call returned")
        #expect(await pair.harness.attachedGate().matches)
        _ = await coreJoin(pair, "p1", "c1")
        await pair.expectClean("after the attach and a join")

        let coreTicket = await pair.harness.syncTurnTicket(via: corePort)
        #expect(coreTicket != nil, "core \(String(describing: coreTicket))")
        _ = await pair.harness.syncTurnNow(via: corePort, reason: .lagTimer, ticket: coreTicket)
        await pair.expectClean("after a ticketed sync-only turn")

        corePort.joinsAwaiting = true
        await pair.harness.requestJoinSyncTurn()
        #expect(await pair.harness.steppedCount("requestJoinSyncTurn") == 1, "the join-sync turn stepped before the call returned")
        #expect(await pair.harness.differentialRead().model.joinSyncRequestTurnsForTesting == 1)
        corePort.joinsAwaiting = false
        await pair.expectClean("after a join-sync turn")

        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)
        let coreSettle = Self.describe(await pair.harness.settleTurn(via: corePort, fence: Self.fence))
        #expect(coreSettle == "settled planned=false", "core \(coreSettle)")
        await pair.expectClean("after a settle")

        await pair.harness.setTransport(nil)
        #expect(await pair.harness.attachedGate().name == "-")
        await pair.expectClean("after a detach")
    }

    @Test("Called back from a port call inside a core step, each entry is refused: it sends nothing, closes the current gate once, and the step whose call made the callback fails the land (refused in its callOut) (plan §14.2, §15's table)", arguments: Entry.allCases, Gate.allCases)
    func entryRefusedDuringAStep(_ entry: Entry, _ gate: Gate) async throws {
        let (pair, corePort) = await Self.frozenPair("facade-refusal-\(entry.rawValue)-\(gate.rawValue)", gate)
        let source = try #require(pair.source)
        let coreAnswer = CoreDiffLatest<String>()
        // The gate closes counted right after the refused call returns, before the witness
        // returns to `callOut`: the refusal's own close, which the later `failLand` (closing the
        // same gate with the same text) can't stand in for (Review r1 on #997, MF2).
        let coreClosesAtSite = CoreDiffLatest<Int>()
        let turns = pair.harness
        corePort.armWitnessCallback {
            turns.assumeIsolated { coreAnswer.set(Self.call(entry, on: $0, via: corePort)) } // lint-allow: turns-isolated: a port's callback into the facade during a core step, which the facade refuses
            coreClosesAtSite.set(Self.closes(corePort))
        }
        let attachesBefore = await pair.harness.steppedCount("setTransport")
        let joinSyncsBefore = await pair.harness.steppedCount("requestJoinSyncTurn")
        let resumesBefore = await pair.harness.steppedCount("resume")
        let coreBefore = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        let gateBefore = await pair.harness.attachedGate()

        // The settle's witness is asked through `callOut` in the settle's step; the callback
        // runs there. The failure's teardown is held, so the gate is read before the drain
        // attaches its stand-in.
        var coreOutcome = ""
        let gateAfter = await readHoldingFailureTeardown(pair, step: {
            coreOutcome = Self.describe(await pair.harness.settleTurn(via: corePort, fence: Self.fence))
        }, read: { await pair.harness.attachedGate() })

        // Read right after the step: a send the facade let through would have stepped by now.
        #expect(await pair.harness.steppedCount("setTransport") == attachesBefore, "no .setTransport stepped")
        #expect(await pair.harness.steppedCount("requestJoinSyncTurn") == joinSyncsBefore, "no .requestJoinSyncTurn stepped")
        #expect(await pair.harness.steppedCount("resume") == resumesBefore, "no .resume stepped")
        #expect(coreAnswer.value == entry.refusedAnswer, "the refused call's answer: \(String(describing: coreAnswer.value))")
        #expect(coreOutcome == "failed keeperReentry", "the settle's step failed the land: \(coreOutcome)")
        let coreFailure = await pair.harness.differentialRead().failure
        #expect(coreFailure?.kind == .keeperReentry && coreFailure?.detail == "\(entry.rawValue) was called while a turn body ran",
                "\(String(describing: coreFailure))")
        let coreAfter = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        #expect(coreAfter.0 - coreBefore.0 == 1 && coreAfter.1 - coreBefore.1 == 1 && coreAfter.2 == coreBefore.2,
                "one refusal, applied by the settle's callOut and not the backstop: before \(coreBefore), after \(coreAfter)")
        #expect(coreClosesAtSite.value == 1, "the refusal closed the \(gate.rawValue) gate itself: \(String(describing: coreClosesAtSite.value)) closes when the call returned")
        let coreCloses = corePort.trace.all.filter { $0.hasPrefix("closeOutputs") }
        #expect(coreCloses == ["closeOutputs keeperReentry \(entry.rawValue) was called while a turn body ran"], "the \(gate.rawValue) gate closed once: \(coreCloses)")
        #expect(gateAfter.id == gateBefore.id && gateAfter.matches, "the attached port is unchanged: before \(gateBefore), after \(gateAfter)")
    }

    /// The two sync queries whose witness the core asks in the query's own step.
    enum SyncQuery: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case syncTurnTicket, syncTurnNow
        var testDescription: String { rawValue }
    }

    @Test("Called back from a sync query's own witness, an entry is refused and the query's step fails the land: the witness is asked through callOut, so the query answers nil or the land's failure and binds and syncs nothing (Review r1 on #997, MF1; K2-3)", arguments: SyncQuery.allCases, Gate.allCases)
    func entryRefusedFromASyncQueryWitness(_ query: SyncQuery, _ gate: Gate) async throws {
        let (pair, corePort) = await Self.frozenPair("facade-witness-\(query.rawValue)-\(gate.rawValue)", gate)
        let source = try #require(pair.source)
        let calledBack = CoreDiffLatest<String>(), closesAtSite = CoreDiffLatest<Int>()
        let turns = pair.harness
        corePort.armWitnessCallback {
            turns.assumeIsolated { calledBack.set(Self.call(.setTransport, on: $0, via: corePort)) } // lint-allow: turns-isolated: a callback from the query's witness into the facade, which the facade refuses
            closesAtSite.set(Self.closes(corePort))
        }
        let attachesBefore = await pair.harness.steppedCount("setTransport")
        let syncsBefore = await pair.harness.differentialRead().model.requestedSyncTurnsForTesting[.syncNow, default: 0]
        let before = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        let gateBefore = await pair.harness.attachedGate()

        var answer = ""
        let gateAfter = await readHoldingFailureTeardown(pair, step: {
            switch query {
            case .syncTurnTicket: answer = await pair.harness.syncTurnTicket(via: corePort) == nil ? "nil" : "ticket"
            case .syncTurnNow: answer = "\(await pair.harness.syncTurnNow(via: corePort, reason: .syncNow))"
            }
        }, read: { await pair.harness.attachedGate() })

        #expect(calledBack.value == "-", "the callback ran: \(String(describing: calledBack.value))")
        #expect(await pair.harness.steppedCount("setTransport") == attachesBefore, "no .setTransport stepped")
        // `syncTurnNow` answers the failure its witness's refusal caused, as a refusal in the
        // phase does (K2-3; before, it answered `.skipped`).
        #expect(query == .syncTurnTicket ? answer == "nil" : answer.hasPrefix("landFailed"), "the query's answer: \(answer)")
        if query == .syncTurnNow {
            let syncs = await pair.harness.differentialRead().model.requestedSyncTurnsForTesting[.syncNow, default: 0]
            #expect(syncs - syncsBefore == 1, "the query stepped once: \(syncs - syncsBefore)")
        }
        let failure = await pair.harness.differentialRead().failure
        #expect(failure?.kind == .keeperReentry && failure?.detail == "setTransport was called while a turn body ran", "\(String(describing: failure))")
        let after = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        #expect(after.0 - before.0 == 1 && after.1 - before.1 == 1 && after.2 == before.2,
                "one refusal, applied by the witness's callOut: before \(before), after \(after)")
        #expect(closesAtSite.value == 1, "the refusal closed the gate itself: \(String(describing: closesAtSite.value))")
        let closes = corePort.trace.all.filter { $0.hasPrefix("closeOutputs") }
        #expect(closes == ["closeOutputs keeperReentry setTransport was called while a turn body ran"], "closed once: \(closes)")
        #expect(gateAfter.id == gateBefore.id && gateAfter.matches, "before \(gateBefore), after \(gateAfter)")
    }

    /// Where the sync handler's callback is refused.
    enum SyncHandlerCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// A recording tickless land: the backstop ends the turn record after the failure's.
        case recordedTickless
        /// A tick land with the tick due inside the coincident-sync window: no fold after the failure.
        case coincidentTick
        var testDescription: String { rawValue }
    }

    @Test("Called back from the sync handler, which runs outside any frame, an entry is refused and the sync's step fails the land before its sync-only turn or fold, and a tickless land's turn record ends after the failure's (Review r1 and r2 on #997)", arguments: SyncHandlerCase.allCases)
    func entryRefusedFromTheSyncHandler(_ handlerCase: SyncHandlerCase) async throws {
        let tick = handlerCase == .coincidentTick
        var pair = await CoreDiffPair.make(CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false, syncHandlerFires: true),
                                           "facade-sync-handler-\(handlerCase.rawValue)", records: !tick)
        let source = try #require(pair.source)
        pair.transports = true
        let corePort = CoreDiffTraceTransport(CoreDiffTrace())
        await pair.harness.setTransport(corePort)
        _ = await coreJoin(pair, "p1", "c1")
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let turns = pair.harness
        let calledBack = CoreDiffLatest<String>()
        CoreDiffHandlerReentry.register(pair.landID) {
            turns.assumeIsolated { calledBack.set(Self.call(.requestJoinSyncTurn, on: $0, via: corePort)) } // lint-allow: turns-isolated: the sync handler's callback into the facade, which the facade refuses
        }
        defer { CoreDiffHandlerReentry.clear(pair.landID) }
        if tick {
            // The positive control (Review r3 on #997, S4): unarmed, the same deadline folds the
            // sync into the tick, so the armed run's "no fold" below isn't vacuous.
            CoreDiffHandlerReentry.clear(pair.landID)
            let controlBefore = (await pair.harness.differentialRead().model.foldedSyncs, await pair.harness.flushedFolds.count)
            let controlNow = ContinuousClock.now
            await pair.harness.drive(.syncDue(now: controlNow, tickDeadline: controlNow + .milliseconds(1), foldPending: false))
            let controlAfter = (await pair.harness.differentialRead().model.foldedSyncs, await pair.harness.flushedFolds.count)
            #expect(controlAfter.0 == controlBefore.0 + 1 && controlAfter.1 == controlBefore.1 + 1,
                    "unarmed, the sync folds: folded \(controlBefore.0) → \(controlAfter.0), folds \(controlBefore.1) → \(controlAfter.1)")
            CoreDiffHandlerReentry.register(pair.landID) {
                turns.assumeIsolated { calledBack.set(Self.call(.requestJoinSyncTurn, on: $0, via: corePort)) } // lint-allow: turns-isolated: the sync handler's callback into the facade, after the unarmed control
            }
        }
        let joinSyncsBefore = await pair.harness.steppedCount("requestJoinSyncTurn")
        let before = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        let syncPhasesBefore = corePort.trace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count
        let modelBefore = await pair.harness.differentialRead().model
        let foldsBefore = await pair.harness.flushedFolds.count

        // Everything is read while the teardown is held (Review r3 on #997, S2): the drain after
        // it changes the side and the record.
        let now = ContinuousClock.now
        let (failure, modelAfter, foldsAfter, trace) = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.syncDue(now: now, tickDeadline: tick ? now + .milliseconds(1) : nil, foldPending: false))
        }, read: {
            let read = await pair.harness.differentialRead()
            return (read.failure, read.model, await pair.harness.flushedFolds.count, tracker.traceForTesting)
        })

        #expect(calledBack.value == "-", "the handler's callback ran: \(String(describing: calledBack.value))")
        #expect(await pair.harness.steppedCount("requestJoinSyncTurn") == joinSyncsBefore, "no .requestJoinSyncTurn stepped")
        #expect(failure?.kind == .keeperReentry && failure?.detail == "requestJoinSyncTurn was called while a turn body ran", "\(String(describing: failure))")
        let after = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        #expect(after.0 - before.0 == 1 && after.1 == before.1 && after.2 - before.2 == 1,
                "one refusal, applied after the handler (no callOut): before \(before), after \(after)")
        let syncPhases = corePort.trace.all.filter { $0.hasPrefix("runSyncPhaseInTurn") }.count
        #expect(syncPhases == syncPhasesBefore, "no sync-only turn after the refusal: \(corePort.trace.all)")
        let closes = corePort.trace.all.filter { $0.hasPrefix("closeOutputs") }
        #expect(closes == ["closeOutputs keeperReentry requestJoinSyncTurn was called while a turn body ran"], "closed once: \(closes)")
        #expect(modelAfter.foldedSyncs == modelBefore.foldedSyncs && foldsAfter == foldsBefore,
                "no fold after the failure: folded \(modelBefore.foldedSyncs) → \(modelAfter.foldedSyncs)")
        if !tick {
            #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                    "the failure's record, then one turn end: \(trace)")
        }
    }

    @Test("Called back from a payload's encode(to:), which the input drain runs before the batch's frame, an entry is refused and the drain's step fails the land before the batch applies; the turn record ends after the failure's (Review r2 on #997, MF1)")
    func entryRefusedFromAPayloadEncode() async throws {
        // An event queued before the land recorded (no record bytes): the drain encodes its
        // fallback record bytes before the batch's frame. A live intake on a recording land
        // keeps the bytes it read, so the core twin is copied with the item already queued.
        let n = 997_201
        let item = KeeperPendingItem.clientEvent(KeeperPendingClientEventItem(
            sequence: 1_000_000, typeIdentifier: CoreDiffEvent._payloadWireName, payload: .decoded(CoreDiffEvent(n: n, fails: false)),
            recorded: nil, playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), resolvedAtTick: -1))
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-encode", records: true,
                                           beforeTwin: { await $0.appendPendingItemForTesting(item) })
        let source = try #require(pair.source)
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let turns = pair.harness, port = CoreDiffTraceTransport(CoreDiffTrace())
        let calledBack = CoreDiffLatest<String>()
        CoreDiffEncodeCallback.register(n) {
            turns.assumeIsolated { calledBack.set(Self.call(.requestJoinSyncTurn, on: $0, via: port)) } // lint-allow: turns-isolated: a payload encoder's callback into the facade, which the facade refuses
        }
        defer { CoreDiffEncodeCallback.clear(n) }
        let queued = await pair.harness.differentialRead().model
        #expect(queued.pendingItems.count == 1, "the event is queued on the core")
        let before = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        let (_, drainEndCount) = await pair.harness.drainEnds()

        // A tickless tick: its drain ends the tick's work (`endsTickWork`), so a drain that
        // stops at the encode instead of ending is seen (Review r3 on #997, S3). Read while the
        // teardown is held.
        let (read, trace) = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        }, read: { (await pair.harness.differentialRead(), tracker.traceForTesting) })

        #expect(calledBack.value == "-", "the encoder's callback ran: \(String(describing: calledBack.value))")
        #expect(!(read.model.state as! CoreDiffState).log.contains("event:\(n)"), "the batch didn't apply: \((read.model.state as! CoreDiffState).log)")
        #expect(read.model.pendingItems.isEmpty, "the failure dropped the batch")
        #expect(read.failure?.kind == .keeperReentry && read.failure?.detail == "requestJoinSyncTurn was called while a turn body ran", "\(String(describing: read.failure))")
        let after = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        #expect(after.0 - before.0 == 1 && after.1 == before.1 && after.2 - before.2 == 1,
                "one refusal, applied after the encode: before \(before), after \(after)")
        #expect(drainEndCount.value == 1, "the drain ended once: \(drainEndCount.value)")
        #expect(!read.model.inputDrainScheduled && read.model.debugInFlightWork == queued.debugInFlightWork,
                "the drain flag cleared and the tick's work ended: scheduled \(read.model.inputDrainScheduled), work \(queued.debugInFlightWork) → \(read.model.debugInFlightWork)")
        #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                "the failure's record, then one turn end: \(trace)")
    }

    @Test("The step's own backstop: a callback from the empty input drain's end probe, inside the step and outside any frame or site backstop, is applied at the step's end (Review r2 on #997, MF1)")
    func stepBackstopAppliesAnUnlistedSite() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-step-backstop", records: true)
        let source = try #require(pair.source)
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let turns = pair.harness, port = CoreDiffTraceTransport(CoreDiffTrace())
        let calledBack = CoreDiffLatest<String>()
        await pair.harness.setProbe { name in
            guard name == "input-drain-end", calledBack.value == nil else { return }
            turns.assumeIsolated { calledBack.set(Self.call(.requestJoinSyncTurn, on: $0, via: port)) } // lint-allow: turns-isolated: a probe's callback into the facade inside a step, which the facade refuses
        }
        let before = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)

        let failure = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        }, read: { await pair.harness.differentialRead().failure })

        #expect(calledBack.value == "-", "the probe's callback ran: \(String(describing: calledBack.value))")
        #expect(failure?.kind == .keeperReentry && failure?.detail == "requestJoinSyncTurn was called while a turn body ran", "\(String(describing: failure))")
        let after = (await source.reentryViolationsForTesting, await source.reentriesAppliedInCallForTesting, await source.lateReentriesAppliedForTesting)
        #expect(after.0 - before.0 == 1 && after.1 == before.1 && after.2 - before.2 == 1,
                "one refusal, applied by the step's end: before \(before), after \(after)")
        let trace = tracker.traceForTesting
        #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                "the failure's record, then one turn end: \(trace)")
    }

    /// Review on #1074: `entrySession` answers nil during a step only because the refusal fails
    /// the land (`keeperReentry`). A soft nil would let the public `registerSession`, which reads
    /// it, bind the session `.unfenced`. Pinned: a read inside a step answers nil and fails the land.
    @Test("entrySession during a step is a refusal that fails the land, never a soft nil")
    func entrySessionDuringAStepFailsTheLand() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-entry-session-in-step", records: true)
        let turns = pair.harness
        let calledBack = CoreDiffLatest<String>()
        await pair.harness.setProbe { name in
            guard name == "input-drain-end", calledBack.value == nil else { return }
            turns.assumeIsolated { calledBack.set($0.entrySession(for: PlayerID("p1")) == nil ? "nil" : "entry") } // lint-allow: turns-isolated: a probe's callback reading the facade's entrySession inside a step, which the facade refuses
        }
        let failure = await readHoldingFailureTeardown(pair, step: {
            await pair.harness.drive(.tickDue(fold: nil, foldStart: nil))
        }, read: { await pair.harness.differentialRead().failure })
        #expect(calledBack.value == "nil", "the read inside the step: \(String(describing: calledBack.value))")
        #expect(failure?.kind == .keeperReentry && failure?.detail == "entrySession was called while a turn body ran", "\(String(describing: failure))")
    }

    @Test("A sync query's refused witness on a recording tickless land with nothing bound: the query binds no requester, and the turn record ends after the failure's (Review r2 on #997, should 3)", arguments: SyncQuery.allCases)
    func refusedWitnessEndsTheTicklessRecord(_ query: SyncQuery) async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-witness-record-\(query.rawValue)", records: true)
        let tracker = await pair.harness.recorderSubmissions()
        tracker.startTraceForTesting()
        let turns = pair.harness, corePort = CoreDiffTraceTransport(CoreDiffTrace())
        let calledBack = CoreDiffLatest<String>()
        corePort.armWitnessCallback {
            turns.assumeIsolated { calledBack.set(Self.call(.setTransport, on: $0, via: corePort)) } // lint-allow: turns-isolated: a callback from the query's witness into the facade, which the facade refuses
        }
        let boundBefore = await pair.harness.hasBoundRequester()
        #expect(!boundBefore)
        var answer = ""
        // Read while the teardown is held: the drain after it clears the requester box
        // (Review r3 on #997, S2).
        let (failure, boundAfter, trace) = await readHoldingFailureTeardown(pair, step: {
            switch query {
            case .syncTurnTicket: answer = await pair.harness.syncTurnTicket(via: corePort) == nil ? "nil" : "ticket"
            case .syncTurnNow: answer = "\(await pair.harness.syncTurnNow(via: corePort, reason: .syncNow))"
            }
        }, read: { (await pair.harness.differentialRead().failure, await pair.harness.hasBoundRequester(), tracker.traceForTesting) })
        #expect(calledBack.value == "-")
        // `syncTurnNow` answers the failure its witness's refusal caused, as a refusal in the
        // phase does (K2-3; before, it answered `.skipped`).
        #expect(query == .syncTurnTicket ? answer == "nil" : answer.hasPrefix("landFailed"), "the query's answer: \(answer)")
        #expect(failure?.kind == .keeperReentry, "\(String(describing: failure))")
        #expect(!boundAfter, "the refused query bound no requester")
        #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                "the failure's record, then one turn end: \(trace)")
    }
}

/// The facade's joins and leaves on the live owner (#700 K2-2 commit 4d-2). The differential's
/// `coreJoin` and `coreLeave` call them, so every join and leave case above runs through them;
/// this suite pins what only the facade does.
@Suite("The facade's joins and leaves on the live owner (#700 K2-2 commit 4d-2)")
struct KeeperFacadeJoinLeaveTests {
    @Test("Before the land initialized, the facade's join waits for the initialization (.awaitInitialized) and joins once it ended (4d-4)")
    func joinWaitsForTheInitialization() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-join-waits-init", initializes: false)
        let coreJoined = Task { await coreJoin(pair, "p1", "c1") }
        guard await pair.harness.waitForInputs(named: "awaitInitialized", count: 1) else { return }
        #expect(!(await pair.harness.inputsSeen).contains("join"), "the join was sent before the initialization ended")
        #expect(await pair.harness.barrierWaitersForTesting(on: .initialized) == 1, "the join's wait isn't parked in the initialization's barrier")
        await pair.harness.drive(.initialize)
        guard let core = await valueWithinHangBound(coreJoined) else { Issue.record("the core's join never returned"); return }
        #expect(core == .joined(allowed: true, admitted: false), "core \(core)")
        await pair.expectClean("after the join that waited for the initialization")
    }

    @Test("A leave whose caller is cancelled while OnLeave's resolver is held: the core applies OnLeave and returns, and so does a live keeper on the core under a resolver deadline (plan §15; no production caller is cancelled)")
    func cancelledLeaveCallerCoreApplies() async throws {
        // The whole case under its own long deadline, set here, not the 5 s default
        // (`RESOLVER_TIMEOUT_MS`): its resolvers are held behind gates, and on a loaded runner the
        // default fired before the gate opened (#1254). The deadline is its subject, so it isn't
        // turned off.
        try await ResolverDeadline.$overrideForTesting.withValue(.seconds(60)) {
            try await cancelledLeaveCallerCoreAppliesUnderADeadline()
        }
    }

    private func cancelledLeaveCallerCoreAppliesUnderADeadline() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "facade-leave-cancel")
        _ = await coreJoin(pair, "p1", "c1")
        let coreGate = WatermarkGate()
        defer { coreGate.release() }

        // The core: `.leave` is `.ignoresCancel`, and the resolvers run as an effect, off the
        // caller's task, so the cancel reaches neither.
        CoreDiffLeaveGates.arm(pair.landID, coreGate)
        let coreLeft = Task { await coreLeave(pair, "p1", "c1") }
        guard await coreGate.waitUntilEntered("the core's OnLeave resolver") else { return }
        coreLeft.cancel()
        coreGate.release()
        guard let coreResult = await valueWithinHangBound(coreLeft) else {
            Issue.record("the core's leave never returned"); return
        }

        #expect(coreResult == "done", "core: \(coreResult)")
        let coreDigest = await pair.digest()
        #expect(coreDigest.log.contains("leave:p1"), "the core dropped OnLeave: \(coreDigest.log)")
        let coreModel = await pair.harness.differentialRead().model
        #expect(coreModel.players[PlayerID("p1")] == nil, "the player is removed")

        // A live keeper on the core (4d-5) answers as the core, under a resolver deadline.
        let live = await LiveCoreKeeper.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: true), "facade-leave-cancel")
        guard (try? await live.joinTask("p1", "c1").value) != nil else { Issue.record("the live keeper's set-up join"); return }
        let liveGate = WatermarkGate()
        defer { liveGate.release() }
        CoreDiffLeaveGates.arm(live.landID, liveGate)
        let liveKeeper = live.keeper
        let liveLeft = Task {
            await ResolverDeadline.$overrideForTesting.withValue(.seconds(60)) {
                await ResolverDeadline.$metricsForTesting.withValue(ResolverDeadlineMetrics()) {
                    do {
                        try await liveKeeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"))
                        return "done"
                    } catch {
                        return String(describing: error)
                    }
                }
            }
        }
        guard await liveGate.waitUntilEntered("the live keeper's OnLeave resolver") else { return }
        liveLeft.cancel()
        liveGate.release()
        guard let liveResult = await valueWithinHangBound(liveLeft) else { Issue.record("the live keeper's leave never returned"); return }
        let liveModel = await live.read().model
        #expect(liveResult == "done", "the live keeper on the core returns: \(liveResult)")
        #expect(liveModel.diffState.log.contains("leave:p1") && liveModel.players[PlayerID("p1")] == nil, "the live keeper on the core applies OnLeave: \(liveModel.diffState.log)")
    }
}

/// The facade's actions, client events and server inputs on the live owner (#700 K2-2 commit
/// 4d-3). The differential's core helpers call them, so every action, event and server-input
/// case above runs through them; this suite pins what only the facade does.
@Suite("The facade's actions, client events and server inputs on the live owner (#700 K2-2 commit 4d-3)")
struct KeeperFacadeInputsTests {
    @Test("A join on a destroyed land: the facade answers landShuttingDown before CanJoin runs; a stated contract change (Review r6 on #1004, should 1; Main's pick: shutdown first)")
    func joinOnADestroyedLandAnswersShuttingDownFirst() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-join-destroyed")
        await pair.harness.forceShutdown()
        func describe(_ body: () async throws -> Void) async -> String {
            do { try await body(); return "returned" } catch { return "\(error)" }
        }
        let core = await describe { try await pair.harness.join(playerID: PlayerID("denied"), clientID: ClientID("c1"), sessionID: SessionID("c1")) }
        #expect(core == "\(JoinError.landShuttingDown)", "the facade refuses before CanJoin: \(core)")
    }

    /// The owner's server-named join vouches for its player, as `LandKeeper.join(playerID:)` does
    /// (#1097 step 6): on a land with no opt-in, its second join of a player takes over.
    @Test("A second join(playerID:) through the facade takes over: it is a verified join")
    func serverNamedJoinTakesOver() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-join-takeover")
        try await pair.harness.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"))
        try await pair.harness.join(playerID: PlayerID("p1"), clientID: ClientID("c2"), sessionID: SessionID("c2"))
        await pair.expectKicked()
    }

    @Test("A tick land's server inputs through the facade: a declared one queued, an undeclared one .unknownType (Review r1 on #1004, should 2)")
    func tickServerInputs() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "facade-tick-server-input")
        let core = ["\(await pair.harness.submitServerInput(CoreDiffServerInput(n: 1)))", "\(await pair.harness.submitServerInput(CoreDiffUndeclaredServerInput(n: 2)))"]
        #expect(core[1] == "\(ServerInputOutcome.refused(.unknownType))", "\(core)")
        // Read by sequence: the queued item's bytes print with their buffer's address.
        let digest = await pair.digest()
        #expect(digest.pendingSequences == [0], "core \(digest.pendingSequences)")
    }

    @Test("A tick land's handleActionEnvelope through the facade acknowledges the action and queues it once (Review r1 on #1004, should 2)")
    func tickHandleActionEnvelope() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "facade-tick-envelope")
        _ = await coreJoin(pair, "p1", "c1")
        let ids = (PlayerID("p1"), ClientID("c1"), SessionID("c1"))
        let before = await pair.digest()
        let core = await Result { try await pair.harness.handleActionEnvelope(envelope(CoreDiffAction(n: 1, fails: false)), playerID: ids.0, clientID: ids.1, sessionID: ids.2) }
        // A tick land acknowledges at intake (the action waits for the next tick) and queues it.
        #expect((try? core.get()) != nil, "the envelope wasn't acknowledged: \(core)")
        let after = await pair.digest()
        #expect(after.pendingSequences.count == before.pendingSequences.count + 1,
                "the action wasn't queued once: before \(before.pendingSequences), core \(after.pendingSequences)")
        await pair.expectClean("after the tick land's envelope")
    }

    @Test("join(playerID:) through the facade throws a denied join's reason (Review r1 on #1004, should 2)")
    func joinByPlayerIDDenied() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-join-denied")
        let core = await Result { try await pair.harness.join(playerID: PlayerID("denied"), clientID: ClientID("c1"), sessionID: SessionID("c1")) }
        #expect("\(core)" == "\(Result<Void, any Error>.failure(JoinError.custom("denied")))", "core \(core)")
        await pair.expectClean("after the denied join")
    }

    @Test("A leave without a session ID through the facade removes the player (Review r1 on #1004, should 2)")
    func leaveWithoutASessionID() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-leave-no-session")
        let coreJoined = await coreJoin(pair, "p1", "c1")
        #expect(coreJoined == .joined(allowed: true, admitted: false), "the set-up join: core \(coreJoined)")
        guard coreJoined == .joined(allowed: true, admitted: false) else { return }
        try await pair.harness.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        await pair.expectClean("after the session-less leave")
        #expect(await pair.harness.differentialRead().model.players.isEmpty, "the player is still in")
    }

    @Test("On a drained tickless land, whose core intake is closed, each facade entry answers: a join JoinError.landShuttingDown, a leave returns, an action and a client event LandInputRejection.landClosed, a server input .refused(.draining) after the type check (Review r1 on #1004, should 1)")
    func closedIntakeAnswersEachEntry() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-closed-intake")
        _ = await coreJoin(pair, "p1", "c1")
        let ids = (PlayerID("p1"), ClientID("c1"), SessionID("c1"))
        func describe(_ body: () async throws -> Void) async -> String {
            do { try await body(); return "returned" } catch { return "\(error)" }
        }
        // The core: the stop drains, and the drain's end ends the core (`endCore`), which closes
        // the intake: an ordinary input is refused there.
        await pair.harness.forceShutdown()
        let refused = await resultWithinHangBound(Task { try await pair.harness.call(.tickDue(fold: nil, foldStart: nil)) })
        guard case let .failure(error)? = refused, error as? TurnError == .closed else {
            Issue.record("an ordinary input wasn't refused TurnError.closed: \(String(describing: refused))"); return
        }
        let core = [
            await describe { _ = try await pair.harness.joinReportingAdmission(session: session("p2"), clientID: ClientID("c2"), sessionID: SessionID("c2"), services: LandServices(), admitThroughTransport: false) },
            await describe { try await pair.harness.leave(playerID: ids.0, clientID: ids.1, sessionID: ids.2) },
            await describe { _ = try await pair.harness.submitAction(envelope(CoreDiffAction(n: 1, fails: false)), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced) },
            await describe { try await pair.harness.handleClientEvent(AnyClientEvent(CoreDiffEvent(n: 2, fails: false)), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced) },
            "\(await pair.harness.submitServerInput(CoreDiffServerInput(n: 3)))",
            "\(await pair.harness.submitServerInput(CoreDiffUndeclaredServerInput(n: 4)))",
        ]
        #expect(core == ["\(JoinError.landShuttingDown)", "returned", "\(LandInputRejection.landClosed)", "\(LandInputRejection.landClosed)",
                         "\(ServerInputOutcome.refused(.draining))", "\(ServerInputOutcome.refused(.unknownType))"], "\(core)")
    }

    @Test("After a failed initialization each facade entry answers: a join JoinError.landShuttingDown, a server input .refused(.draining), and a leave, an action and a client event the initialization's failure, on a closed intake too (.awaitInitialized is .control, 4d-4)", arguments: [false, true])
    func failedInitializationAnswersEachEntry(tick: Bool) async throws {
        let shape = CoreDiffShape(tick: tick, joinResolvers: false, leaveResolver: false, initializeRefuses: true)
        let pair = await CoreDiffPair.make(shape, "facade-failed-init", initializes: false)
        let ids = (PlayerID("p1"), ClientID("c1"), SessionID("c1"))
        func describe(_ body: () async throws -> Void) async -> String {
            do { try await body(); return "returned" } catch let error as JoinError { return "\(error)" } catch { return initializationCause(error) }
        }
        // The core: the failed initialization drains, and the drain's end ends the core, which
        // closes the intake: an ordinary input is refused there, so the entries' wait must be
        // `.control` to get the failure (Review r2 on #1004, MF1, on the real close).
        await pair.harness.drive(.initialize)
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the failed initialization's drain never finished"); return }
        let refused = await resultWithinHangBound(Task { try await pair.harness.call(.tickDue(fold: nil, foldStart: nil)) })
        guard case let .failure(error)? = refused, error as? TurnError == .closed else {
            Issue.record("an ordinary input wasn't refused TurnError.closed on the closed intake: \(String(describing: refused))"); return
        }
        let core = [
            await describe { _ = try await pair.harness.joinReportingAdmission(session: session("p1"), clientID: ids.1, sessionID: ids.2, services: LandServices(), admitThroughTransport: false) },
            await describe { try await pair.harness.leave(playerID: ids.0, clientID: ids.1, sessionID: ids.2) },
            await describe { _ = try await pair.harness.submitAction(envelope(CoreDiffAction(n: 1, fails: false)), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced) },
            await describe { try await pair.harness.handleClientEvent(AnyClientEvent(CoreDiffEvent(n: 2, fails: false)), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced) },
            "\(await pair.harness.submitServerInput(CoreDiffServerInput(n: 3)))",
        ]
        #expect(core[0] == "\(JoinError.landShuttingDown)" && core[4] == "\(ServerInputOutcome.refused(.draining))", "\(core)")
        // Each of the leave, the action and the client event gets the fixture's own initialization
        // cause, not just some error (Review r1 on #1089, S-1: "returned" passed a prefix check).
        let cause = "\(CoreDiffError(token: -2))"
        #expect(core[1...3].allSatisfy { $0 == cause }, "an entry didn't get the initialization's failure \(cause): \(core)")
    }

    @Test("On a tickless land at its in-flight job cap, the facade's submitAction is rejected, and its handleActionEnvelope isn't: the tickless .action carries enforcingLimits (Review on #1004, core gap)")
    func handleActionEnvelopeSkipsTheJobCapsOnTickless() async throws {
        try await ActionJobLimits.$inFlightPerSessionOverrideForTesting.withValue(1) {
            try await ActionJobLimits.$abandonedActionsOverrideForTesting.withValue(0) {
                try await ActionJobLimits.$abandonedActionsPerLandOverrideForTesting.withValue(0) {
                    try await capsCase()
                }
            }
        }
    }

    private func capsCase() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-envelope-caps")
        _ = await coreJoin(pair, "p1", "c1")
        let gate = WatermarkGate()
        CoreDiffJobGates.set(pair.landID, gate)
        defer { gate.release(); CoreDiffJobGates.set(pair.landID, nil) }
        func job(_ n: Int) -> ActionEnvelope { jobEnvelope(CoreDiffJobAction(n: n, fails: false)) }
        let ids = (PlayerID("p1"), ClientID("c1"), SessionID("c1"))

        // One job held in its resolver fills the session's cap of one.
        let coreFirst = try await pair.harness.submitAction(job(1), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced)
        guard case .pending = coreFirst else { Issue.record("core \(coreFirst)"); return }

        // submitAction enforces the cap.
        let coreOver = await Result { try await pair.harness.submitAction(job(2), playerID: ids.0, clientID: ids.1, sessionID: ids.2, ticket: .unfenced) }
        if case let .failure(error) = coreOver {
            #expect(error as? ActionLimitRejection == .inFlightLimit(limit: 1), "core: \(error)")
        } else {
            Issue.record("core: submitAction over the cap wasn't rejected: \(coreOver)")
        }

        // handleActionEnvelope doesn't: its job starts and its result comes back once released.
        let coreEnvelope = Task { await Result { try await pair.harness.handleActionEnvelope(job(3), playerID: ids.0, clientID: ids.1, sessionID: ids.2) } }
        gate.release()
        guard let coreResult = await valueWithinHangBound(coreEnvelope) else {
            Issue.record("the handleActionEnvelope never returned"); return
        }
        guard case let .success(value) = coreResult else {
            Issue.record("handleActionEnvelope over the cap was rejected: core \(coreResult)"); return
        }
        // The job's own answer, not another job's or a placeholder.
        let ack = (value.base as? CoreDiffAck) ?? ((value.base as? AnyCodable)?.base as? CoreDiffAck)
        #expect(ack?.n == 3, "core \(value)")
    }
}

/// The facade's freeze, debug reads and stop on the live owner (#700 K2-2 commit 4d-4).
@Suite("The facade's freeze, debug reads and stop on the live owner (#700 K2-2 commit 4d-4)")
struct KeeperFacadeFreezeStopTests {
    @Test("On a closing land the facade's debugDrain answers .closed (closed first): the refused .freeze isn't a throw (Review r4 on #1004)")
    func debugDrainOnAClosingLandAnswersClosed() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-drain-closed")
        await pair.harness.forceShutdown()
        let core = await pair.harness.debugDrain(generation: 1, timeout: .seconds(5))
        #expect(core == .closed(nil), "core \(core)")
        #expect(await pair.harness.debugFreeze(generation: 1, timeout: .seconds(5)) == false)
    }

    @Test("Called back from inside a core step, the facade's two debug reads answer the copy taken at the last step's end, without reading the core (which traps there) and without failing the land (Review r4 on #1004)")
    func debugReadsInsideAStep() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-debug-reads-in-step")
        _ = await coreJoin(pair, "p1", "c1")
        #expect(await coreFreeze(pair, 1, .seconds(5)) == true)
        let expected = (await pair.harness.isDebugFrozen(), await pair.harness.debugLastCommittedTickId())
        #expect(expected.0, "frozen before the step")
        let turns = pair.harness
        let read = CoreDiffLatest<String>()
        // A client event on the frozen land is held inside its step, where the probe calls back.
        await pair.harness.setProbe { name in
            guard name == "input-held-frozen", read.value == nil else { return }
            turns.assumeIsolated { read.set("\($0.isDebugFrozen()) \($0.debugLastCommittedTickId())") } // lint-allow: turns-isolated: a probe's callback reading the facade's debug state inside a step
        }
        let event = Task {
            try await pair.harness.handleClientEvent(AnyClientEvent(CoreDiffEvent(n: 1, fails: false)), playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), ticket: .unfenced)
        }
        guard await pair.harness.waitForInputs(named: "clientEvent", count: 1) else { return }
        await pair.harness.setProbe(nil)
        #expect(read.value == "\(expected.0) \(expected.1)", "the in-step reads: \(String(describing: read.value))")
        #expect(await pair.harness.differentialRead().failure == nil, "a read failed the land")
        await pair.harness.debugResume(generation: 1)
        guard await resultWithinHangBound(event) != nil else { Issue.record("the held event never ended"); return }
    }

    @Test("The facade's forceShutdown holds at its return (the .forceShutdownReturn hold point, plan §11.1), after the drain finished")
    func forceShutdownHoldsAtItsReturn() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-stop-return")
        let hold = WatermarkGate()
        defer { hold.release() }
        pair.harness.forceShutdownReturnGate.arm(hold)
        let returned = CoreDiffLatest<Bool>()
        let stop = Task { await pair.harness.forceShutdown(); returned.set(true) }
        guard await hold.waitUntilEntered("the stop, at its return") else { return }
        #expect(returned.value == nil, "the stop returned past its hold")
        #expect(await pair.harness.drainFinishes.waitFor("drain finished"), "the drain finished before the return")
        hold.release()
        guard await valueWithinHangBound(stop) != nil else { Issue.record("the stop never returned"); return }
        #expect(returned.value == true)
        await pair.expectClean("after the stop")
    }
}

/// The facade's drain wait on the live owner (#700 K2-2 commit 4d-4): `.awaitDrained`, the core
/// input `waitUntilDrained` lacked (a core gap).
@Suite("The facade's drain wait on the live owner (#700 K2-2 commit 4d-4)")
struct KeeperFacadeDrainWaitTests {
    @Test("waitUntilDrained returns at once before any drain and after it finished, and during a drain held at onLandDestroyed returns only after onLandDestroyed (.awaitDrained, 4d-4)")
    func waitUntilDrainedWaitsForTheDrainsEnd() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "facade-drain-wait")
        let coreTrace = CoreDiffTrace()
        let corePort = CoreDiffTraceTransport(coreTrace)
        await pair.harness.drive(.setTransport(corePort, owner: pair.harness.owner))

        // No drain yet: the wait returns at once.
        guard await valueWithinHangBound(Task { await pair.harness.waitUntilDrained(); return true }) != nil else {
            Issue.record("a wait with no drain didn't return"); return
        }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drainEnded) == 0)

        // The stop's drain held at onLandDestroyed, with the waiter parked in `drainEnded` while
        // the notify is held; the wait returns after it.
        let coreHold = WatermarkGate()
        defer { coreHold.release() }
        corePort.destroyedHold.arm(coreHold)
        let coreStop = Task { try await pair.harness.call(.shutdown) }
        guard await coreHold.waitUntilEntered("the core's onLandDestroyed") else { return }
        #expect(await pair.harness.differentialRead().model.drainPhase == .notifyingTransport)
        let coreWait = Task { await pair.harness.waitUntilDrained(); coreTrace.append("drain waited") }
        guard await pair.harness.waitForInputs(named: "awaitDrained", count: 2) else { return }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drainEnded) == 1, "the wait isn't parked while the drain runs")
        coreHold.release()
        guard await valueWithinHangBound(coreWait) != nil, await resultWithinHangBound(coreStop) != nil else {
            Issue.record("the core's wait or stop never returned"); return
        }

        // The wait returned after the port's onLandDestroyed.
        let ends = coreTrace.all.filter { $0 == "onLandDestroyed" || $0 == "drain waited" }
        #expect(ends == ["onLandDestroyed", "drain waited"], "core: \(coreTrace.all)")
        // Finished: the wait returns at once again, and nothing is left parked.
        guard await valueWithinHangBound(Task { await pair.harness.waitUntilDrained(); return true }) != nil else {
            Issue.record("a wait after the drain didn't return"); return
        }
        #expect(await pair.harness.barrierWaitersForTesting(on: .drainEnded) == 0)
    }
}

/// The input kinds a drain requested before a queued input drain step must leave unapplied.
enum CoreDiffQueuedInput: String, CaseIterable, Sendable {
    case action
    case clientEvent
}

extension KeeperCoreDifferentialTests {
    /// Core gap found on #1092: an empty-room drain is requested in the timer's step, and the
    /// owner starts it later (`.drainStart`, held here). An `.inputDrainDue` stepped in between
    /// applied the pending inputs although intake was closed. The drain's start drops them
    /// instead, and their callers get `.landClosed` (`dropPendingInputs`, as the actor's drain).
    @Test("A drain requested before a queued input drain step: the step applies no pending input, and the drain drops it (#1092)", arguments: CoreDiffQueuedInput.allCases)
    func drainRequestedBeforeTheInputDrainStep(_ kind: CoreDiffQueuedInput) async throws {
        let n = 1_092_001
        let item: KeeperPendingItem
        switch kind {
        case .action:
            item = .action(KeeperPendingActionItem(
                sequence: 1_000_000, decoded: .value(CoreDiffAction(n: n, fails: false)), handlerIndex: nil, recorded: nil,
                playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), heldResolverOutputs: [:], resolvedAtTick: -1))
        case .clientEvent:
            item = .clientEvent(KeeperPendingClientEventItem(
                sequence: 1_000_000, typeIdentifier: CoreDiffEvent._payloadWireName, payload: .decoded(CoreDiffEvent(n: n, fails: false)),
                recorded: nil, playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("c1"), resolvedAtTick: -1))
        }
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: false, joinResolvers: false, leaveResolver: false), "drain-before-input-drain-\(kind)",
                                           beforeTwin: { await $0.appendPendingItemForTesting(item) })
        let queued = await pair.harness.differentialRead().model
        #expect(queued.pendingItems.count == 1 && queued.players.isEmpty, "control: one input queued on an empty land")
        let hold = WatermarkGate()
        defer { hold.release() }
        pair.harness.armedDrainStartGate.arm(hold)
        let ticket = await armDestroyTicketForTesting(pair.harness)
        await pair.harness.drive(.destroyTimerFired(ticket))
        guard await hold.waitUntilEntered("the timer's drain start") else { return }
        let drainSteps = await pair.harness.steppedCount("inputDrainDue")
        await pair.harness.drive(.inputDrainDue)
        guard await pair.harness.waitForInputs(named: "inputDrainDue", count: drainSteps + 1) else { return }
        let held = await pair.harness.differentialRead().model
        let applied = kind == .action ? "action:\(n)" : "event:\(n)"
        #expect(!held.diffState.log.contains(applied), "the input applied after the drain was requested: \(held.diffState.log)")
        #expect(held.pendingItems.count == 1, "the input is left for the drain to drop")
        hold.release()
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished"); return }
        let done = await pair.harness.differentialRead().model
        #expect(done.pendingItems.isEmpty, "the drain dropped the input")
        #expect(!done.diffState.log.contains(applied), "the dropped input applied: \(done.diffState.log)")
    }
}

/// Arms the core's empty-room ticket, as a last leave does, on the core's executor.
private func armDestroyTicketForTesting(_ core: isolated KeeperCoreHarness) -> DestroyTicket {
    core.store.withSide { $0.replaceDestroyTicket() }
}
