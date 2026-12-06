// The library side of the probe: a land-shaped machine on the turn core, generic over the
// adopter's State (as KeeperModel<State> / LiveLandTurns<State>), and an erased twin.
//
// One action is the real action path's shape: `sendAndWait(.action)` submits and steps the
// machine, which issues a request (the resolver); the effect runs off the actor (`perform`), its
// result comes back through `launch`/`complete` as `.resolved`, and that step applies the action
// to the state and replies to the caller.

import Foundation
import SwiftStateTurns

/// The adopter's state, as the generic shape sees it.
public protocol ProbeState: PlainData, Sendable {
    associatedtype Action: Sendable
    associatedtype Reply: Sendable
    init()
    mutating func apply(_ action: Action) -> Reply
}

/// A clock whose sleep ends only when its task is cancelled: no probe lets a deadline pass.
public struct ProbeClock: TurnClock {
    public init() {}
    public var now: TurnInstant { TurnInstant(ContinuousClock.now) }

    public func sleep(until instant: TurnInstant) async {
        let gate = CancelGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { gate.wait($0) }
        } onCancel: {
            gate.cancel()
        }
    }
}

final class CancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelled = false

    func wait(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

// MARK: - G and E: the machine is generic over State

public struct ProbeEffect<Action: Sendable>: Sendable {
    public let ticket: Int
    public let action: Action

    @inlinable
    public init(ticket: Int, action: Action) {
        self.ticket = ticket
        self.action = action
    }
}

@PlainData
public struct ProbeMachine<State: ProbeState>: TurnMachine {
    public enum Input: Sendable {
        case setup
        /// A caller's action: issues the resolver request.
        case action(State.Action)
        /// The resolver's result: applies the action and answers the caller.
        case resolved(ticket: Int, State.Action)
    }

    public typealias Effect = ProbeEffect<State.Action>
    public typealias Output = Int
    public typealias Key = Int
    public typealias Reply = State.Reply

    public var state: State
    public var callers: [Int: InputID]
    public var nextTicket: Int

    public init() {
        state = State()
        callers = [:]
        nextTicket = 0
    }

    public mutating func handle(_ input: Input, _ turn: inout Turn<ProbeMachine<State>>) {
        switch input {
        case .setup:
            turn.start(0)
        case .action(let action):
            guard let caller = turn.input else { return }
            nextTicket &+= 1
            callers[nextTicket] = caller
            turn.request(ProbeEffect(ticket: nextTicket, action: action), for: 0)
        case .resolved(let ticket, let action):
            guard let caller = callers.removeValue(forKey: ticket) else { return }
            let reply = state.apply(action)
            turn.emit(ticket, for: 0)
            turn.reply(to: caller, .success(reply))
        }
    }
}

/// G: the generic actor, in the library (as LiveLandTurns<State>).
public actor GenericLand<State: ProbeState>: TurnActor {
    public let core = TurnCore(ProbeMachine<State>(), queueLimit: 1 << 20, maxReleasesPerBatch: 1 << 20, clock: ProbeClock())
    var flushed = 0

    public init() {}

    @concurrent public nonisolated func perform(_ effect: ProbeEffect<State.Action>) async -> ProbeMachine<State>.Input? {
        .resolved(ticket: effect.ticket, effect.action)
    }

    public func flush(_ outputs: consuming [Int]) { flushed &+= outputs.count }

    public func setUp() { send(.setup) }

    public func act(_ action: State.Action) async throws -> State.Reply {
        try await sendAndWait(.action(action), cancellation: .ignoresCancel)
    }
}

// MARK: - C: a non-generic machine; the per-State work is the adopter's table

/// The adopter's state, as the erased shape stores it: an existential the machine may hold.
public protocol ProbeStateBase: PlainData, Sendable {}

extension ProbeStateBase {
    /// Runs `body` on the state in place, as its concrete type `T` (which must be `Self`). Called
    /// on an `inout any ProbeStateBase`, it opens the existential without copying it out.
    @inlinable
    public mutating func mutate<T: ProbeStateBase, R>(as type: T.Type, _ body: (inout T) -> R) -> R {
        precondition(Self.self == T.self, "ProbeStateBase.mutate: wrong state type")
        return withUnsafeMutablePointer(to: &self) { pointer in
            pointer.withMemoryRebound(to: T.self, capacity: 1) { body(&$0.pointee) }
        }
    }
}

/// The per-land table, built by the adopter where its State is concrete (by hand here; a
/// registration or a macro would build it). The machine's `Behavior`: fixed functions.
public struct ProbeOps: Sendable {
    public let makeState: @Sendable () -> any ProbeStateBase
    public let apply: @Sendable (inout any ProbeStateBase, any Sendable) -> any Sendable

    public init(
        makeState: @escaping @Sendable () -> any ProbeStateBase,
        apply: @escaping @Sendable (inout any ProbeStateBase, any Sendable) -> any Sendable
    ) {
        self.makeState = makeState
        self.apply = apply
    }
}

public struct ErasedEffect: Sendable {
    public let ticket: Int
    public let action: any Sendable
}

@PlainData
public struct ErasedProbeMachine: TurnMachine {
    public enum Input: Sendable {
        case setup
        case action(any Sendable)
        case resolved(ticket: Int, any Sendable)
    }

    public typealias Effect = ErasedEffect
    public typealias Output = Int
    public typealias Key = Int
    public typealias Reply = any Sendable
    public typealias Behavior = ProbeOps

    public var state: any ProbeStateBase
    public var callers: [Int: InputID]
    public var nextTicket: Int

    public init(state: any ProbeStateBase) {
        self.state = state
        callers = [:]
        nextTicket = 0
    }

    public mutating func handle(_ input: Input, _ turn: inout Turn<ErasedProbeMachine>) {
        switch input {
        case .setup:
            turn.start(0)
        case .action(let action):
            guard let caller = turn.input else { return }
            nextTicket &+= 1
            callers[nextTicket] = caller
            turn.request(ErasedEffect(ticket: nextTicket, action: action), for: 0)
        case .resolved(let ticket, let action):
            guard let caller = callers.removeValue(forKey: ticket) else { return }
            let reply = turn.behavior.apply(&state, action)
            turn.emit(ticket, for: 0)
            turn.reply(to: caller, .success(reply))
        }
    }
}

/// C: the non-generic actor, in the library.
public actor ErasedLand: TurnActor {
    public let core: TurnCore<ErasedProbeMachine>
    var flushed = 0

    public init(ops: ProbeOps) {
        core = TurnCore(
            machine: ErasedProbeMachine(state: ops.makeState()), behavior: ops,
            queueLimit: 1 << 20, maxReleasesPerBatch: 1 << 20, clock: ProbeClock()
        )
    }

    @concurrent public nonisolated func perform(_ effect: ErasedEffect) async -> ErasedProbeMachine.Input? {
        .resolved(ticket: effect.ticket, effect.action)
    }

    public func flush(_ outputs: consuming [Int]) { flushed &+= outputs.count }

    public func setUp() { send(.setup) }

    public func act(_ action: any Sendable) async throws -> any Sendable {
        try await sendAndWait(.action(action), cancellation: .ignoresCancel)
    }
}

// MARK: - EI: E with the machine's hot path @inlinable (as an @inlinable KeeperModel would be)

@PlainData
public struct InlinableProbeMachine<State: ProbeState>: TurnMachine {
    public enum Input: Sendable {
        case setup
        case action(State.Action)
        case resolved(ticket: Int, State.Action)
    }

    public typealias Effect = ProbeEffect<State.Action>
    public typealias Output = Int
    public typealias Key = Int
    public typealias Reply = State.Reply

    @usableFromInline var state: State
    @usableFromInline var callers: [Int: InputID]
    @usableFromInline var nextTicket: Int

    @inlinable
    public init() {
        state = State()
        callers = [:]
        nextTicket = 0
    }

    @inlinable
    public mutating func handle(_ input: Input, _ turn: inout Turn<InlinableProbeMachine<State>>) {
        switch input {
        case .setup:
            turn.start(0)
        case .action(let action):
            guard let caller = turn.input else { return }
            nextTicket &+= 1
            callers[nextTicket] = caller
            turn.request(ProbeEffect(ticket: nextTicket, action: action), for: 0)
        case .resolved(let ticket, let action):
            guard let caller = callers.removeValue(forKey: ticket) else { return }
            let reply = state.apply(action)
            turn.emit(ticket, for: 0)
            turn.reply(to: caller, .success(reply))
        }
    }
}

// MARK: - CL: C with the table built in the library, generically (not inlinable)

extension ProbeOps {
    /// The table for `State`, built here in the library from the State's own operations: its
    /// closures are generic code in this module, so they run unspecialized (arm CL). The app-built
    /// table (arm C) is what an `@inlinable` builder or a macro would emit in the adopter's module.
    public static func libraryBuilt<State: ProbeState & ProbeStateBase>(for type: State.Type) -> ProbeOps {
        ProbeOps(
            makeState: { State() },
            apply: { state, payload in
                let action = payload as! State.Action
                return state.mutate(as: State.self) { $0.apply(action) }
            }
        )
    }
}

// MARK: - CF, CFN, CFI: C behind a generic facade (#1097 rev 3, the maintainer's question)

extension ErasedLand {
    /// A no-op isolated call, as `LiveLandTurns.startOwned()`, which `LandKeeper.submitAction`
    /// awaits before it forwards.
    public func startOwned() {}
}

/// A generic facade over the non-generic core, as `LandKeeper<State>` is over `LiveLandTurns`:
/// the table is built here, inside the generic facade (`libraryBuilt`), and every entry forwards.
public actor FacadeLand<State: ProbeState & ProbeStateBase> {
    @usableFromInline let core: ErasedLand

    public init() {
        core = ErasedLand(ops: .libraryBuilt(for: State.self))
    }

    public func setUp() async { await core.setUp() }

    /// CF: isolated to the generic facade, with the two awaited hops `LandKeeper.submitAction`
    /// makes (`startOwned`, then the submit).
    public func act(_ action: State.Action) async throws -> State.Reply {
        await core.startOwned()
        return try await core.act(action) as! State.Reply
    }

    /// CFN: the same forward, nonisolated: no hop onto the facade itself.
    public nonisolated func actNonisolated(_ action: State.Action) async throws -> State.Reply {
        await core.startOwned()
        return try await core.act(action) as! State.Reply
    }

    /// CFI: CFN, `@inlinable`: compiled in the caller's module, specialized there.
    @inlinable
    public nonisolated func actInlinable(_ action: State.Action) async throws -> State.Reply {
        await core.startOwned()
        return try await core.act(action) as! State.Reply
    }
}
