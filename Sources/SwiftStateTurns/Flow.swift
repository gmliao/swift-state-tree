// #954 step 1a: the chain engine's minimum on the turn core (plan
// `Notes/plans/2026-12-05-chain-api.md`, §4.9 and §7).
//
// It holds the engine's precedence and settlement rules (§4.9: the caller's cancel read live,
// one terminal transition per request, settlement and fail-stop, the drop step, the result's
// order per kind, one dispatcher, and the fence at a cross-core act), tested on a core-level
// machine (`FlowEngineRuleTests`). No land adopts it yet: the full engine is step 3, and the
// typed chain (P9) isn't here, so a link is an untyped value over one carried type per host.
// The keeper's join on the engine is step 1b, after #1097's PR C (its step 4 makes the keeper's
// types non-generic).
//
// Each rule has a switch (`FlowRules`). With a rule off, the engine behaves as plan rev 0.3.3
// wrote it, which is how each rule's test was seen to fail first. `FlowMutations` adds, per
// rule, another plausible wrong implementation that the tests must also kill. Both are read in
// debug builds only; a release build's engine is the plain path. Step 3 decides whether they
// stay.

import Foundation

/// One flow instance's ID, from the engine's counter.
package struct FlowInstanceID: Hashable, Comparable, Sendable, CustomStringConvertible {
    package let raw: UInt64
    /// The engine's only (#1266): a host gets an instance from its begin (`FlowEntryResult.begun`)
    /// and never mints one.
    init(raw: UInt64) { self.raw = raw }
    package static func < (a: Self, b: Self) -> Bool { a.raw < b.raw }
    package var description: String { "f\(raw)" }
}

/// A supersede scope (plan §4.3): the latest instance that claimed it is the only live one.
package struct FlowScope: Hashable, Sendable {
    package let name: String
    package init(_ name: String) { self.name = name }
}

/// A request's identity: its instance, the instance key's generation, its link and a filing
/// number unique in the engine, so a late result names exactly one request.
package struct FlowSeam: Hashable, Sendable {
    package let instance: FlowInstanceID
    package let generation: Generation
    package let link: Int
    package let filing: UInt64
}

/// Where an instance was when the framework answered it (#1278 F-b, Review's (2)): its link,
/// and what it was waiting for there. A link index alone isn't a place: a `.prepare(runsIn:
/// .inputTurn)` link is first at its worker, then at its pending input turn, and a host can
/// answer the two differently.
package struct FlowPlace: Equatable, Sendable, CustomStringConvertible {
    package enum Phase: Equatable, Sendable {
        /// Running in a step: no wait, request or input turn outstanding.
        case running
        /// Its request's worker is in flight.
        case worker
        /// Parked on a barrier wait.
        case wait
        /// Waiting for an `.after` link's timer.
        case timer
        /// Its `.inputTurn` result was appended and its turn hasn't run.
        case pendingInputTurn
    }
    package let link: Int
    package let phase: Phase
    package init(link: Int, phase: Phase) {
        self.link = link
        self.phase = phase
    }
    package var description: String { "\(link).\(phase)" }
}

/// The engine's own failures.
package enum FlowError: Error, Equatable, Sendable {
    case deadline(link: Int)
    /// A request's worker returned no input while its instance waited for the result (#1207).
    /// Under the worker's contract a worker returns its result input, also after a refused act
    /// (`flowAct`), so this is a broken worker: the framework's failure, through `onFailure`,
    /// when no seam exit (a recorded failure, the drain, a supersede, the caller's cancel)
    /// answers first.
    case noResult(link: Int)
    case gateBound(link: Int)
    /// A `runsIn: .inputTurn` link's input was dropped before its turn (the land closing).
    /// `at`: where the instance was, so a host can answer its caller by place (#1278 F-b); nil
    /// when the instance had no record (ended at its begin).
    case landClosed(at: FlowPlace?)
    /// The land failed its final check: the framework's answer, no exit body (§4.8). `at` as
    /// for `landClosed`.
    case landFailed(String, at: FlowPlace?)
    /// A value the host filled isn't the type its seam declares: the value a flow began with
    /// (link 0), or a request's result. The framework's answer, no exit body: the host paired a
    /// flow with another flow's value, and none of the flow's own code can read it.
    case mismatch(link: Int, expected: String, got: String)
    /// A caller's flow begun with no caller: refused at the begin when the definition says it
    /// has a caller (link 0), or, in a hand-built definition, where a gate asked to park an
    /// instance with nobody to answer (no caller and no reply token, #1746 §6.2).
    /// The framework's answer.
    case noCaller(link: Int)
    /// A trigger's flow begun with a caller: refused at the begin, so the caller isn't answered
    /// with a value no caller was meant to get. The framework's answer.
    case callerOfATrigger
    /// The instance was parked on a barrier wait that is no longer registered, and the engine
    /// didn't take it: the host released the key with `Turn.release(where:)`, or ended the wait
    /// without `flowWaitEnded`. Found by a debug build's check at the next engine step, which
    /// ends the instance so its caller isn't left waiting. The framework's answer.
    case waitLost(link: Int)
    /// The definition can't run: `FlowDefinition.buildRefusal` names why (plan §7.5, rev 0.5.17).
    /// Refused at the begin, before link 0. The framework's answer.
    case refusedDefinition(String)
    /// The instance began under a generation of its host's (`FlowDefinition.generation`) that
    /// has moved since (#1266): it ends before its next link, at a wake's seam, at an act, or at
    /// the host's sweep (`flowEndStale`). `current` is nil when the source names none now.
    case generationEnded(began: UInt64, current: UInt64?)
    /// #1637: a step round returned `.keep` on the wake of its own request's result or failure:
    /// the request is done, and `.idle` is the spelling. The framework's answer.
    case stepKeepAfterResult(link: Int)
    /// #1637: a step round's answer names another instance (the erased path; a typed body can't
    /// write it). The framework's answer; a debug build stops first.
    case stepAnswerForAnotherInstance(link: Int)
    /// #1637: a step round's answer found its instance's caller already answered or absent: a
    /// token kept past its round (a deliberate bypass: swapped into a captured box) and replied
    /// with later. The round's owed effects and `then` are dropped and the instance ends, so the
    /// caller is answered exactly once; its model writes stay. Counted in `staleAnswers`. The
    /// framework's answer.
    case stepAnswerWithoutCaller(link: Int)
    /// A conversation's begin of a definition with a step link at `link` (#1746 §6.2): a step's
    /// answer token and its `.wait` are a caller's, so a conversation's instance can't run one.
    /// Refused at the begin, with the terminal reply. The framework's answer.
    case conversationThroughStep(link: Int)
    /// #1637: a step round returned `.wait`, which parks the caller, but the instance has no
    /// caller (it was answered mid-flow, or it is a trigger's). The round's owed effects and
    /// `then` are dropped and the instance ends; its model writes stay. The framework's answer.
    case stepWaitWithoutCaller(link: Int)
    /// #1637: a step round returned `.wait` with an answer (only the erased initializer can
    /// write it): the answer would release the caller the wait parks. Refused before anything is
    /// staged: the answer, the owed effects and `then` are dropped, the model writes stay, and
    /// the caller gets this failure. The framework's answer.
    case stepWaitWithAnswer(link: Int)
    /// #1637 PR 1b: an instance of a signal flow got one more signal than its definition's
    /// `signalBound` while they were queued. The framework's answer to its caller.
    case signalBound(link: Int)
    /// #1637 PR 1b (rev 0.4, S2'): a step of a signal flow returned `.wait` (only the erased
    /// initializer can write it). Refused before anything is staged, in debug and release: the
    /// answer, the owed effects and `then` are dropped, the model writes stay, and the caller
    /// gets this failure. The framework's answer.
    case waitInSignalFlow(link: Int)
    /// #546 B3-1c: a link that isn't its definition's commit link returned owed commands (only a
    /// hand-built definition can: the typed builder offers the owing overloads on the commit link
    /// alone). The owes are dropped, the link's model writes stay, and the instance ends with this
    /// failure. The framework's answer.
    case owesOutsideCommit(link: Int)
    /// #1679: a link that isn't its definition's commit link returned keys to end (only a
    /// hand-built definition can), dropped with its owes as `owesOutsideCommit`'s are.
    case endingKeysOutsideCommit(link: Int)
    /// #1679: a commit's `endingKeys` named a key the engine owns (an instance's flow key):
    /// `Turn.end` ends the key alone, which would leave its record with no key. Nothing of the
    /// link is staged, and the instance ends with this failure. The framework's answer.
    case endingKeysEngineKey(link: Int)
}

/// What a value the host fills must be at its seam (the value a flow begins with, a request's
/// result): checked by the engine before the link's closure runs, so a wrong pairing ends the
/// instance with `FlowError.mismatch` and never reaches a cast.
///
/// The predicate is built where the link is, over the declared type, and is the cast the link
/// then runs (`is T`, as `as? T`), not a comparison of metatypes: the two disagree on optionals
/// and bridged values. It follows that what the cast accepts passes: a `nil` of another optional
/// type (`String?.none` is an `Int?`), as through `as?`. A hand-built definition declares no
/// type and has no check.
package struct FlowTypeCheck: Sendable {
    package let name: String
    let accepts: @Sendable (any FlowValue) -> Bool

    package init<T>(_ type: T.Type) {
        name = "\(T.self)"
        accepts = { $0 is T }
    }

    package func mismatch(_ value: any FlowValue, link: Int) -> FlowError? {
        accepts(value) ? nil : .mismatch(link: link, expected: name, got: "\(type(of: value))")
    }
}

/// Where a `.prepare` link's result is decided: in its completion's step, or in the land input
/// turn that takes the appended result (the join, plan §3.1).
package enum FlowRunsIn: Sendable { case completion, inputTurn }

package enum FlowVerdict<Value: Sendable>: Sendable {
    case accept(Value)
    case refuse(any Error)
}

/// Why a gate's body runs (plan §3.2): its first run, or the event that woke it. The carried
/// value stays the previous link's across every run; a request's result comes here.
package enum FlowGateWake: Sendable {
    case first
    /// The gate's wait was released. The seam's checks have already run: a caller that
    /// cancelled before the commit link never gets here.
    case released
    /// The gate's request succeeded with this value.
    case result(any FlowValue)
    case timer

    package var isFirst: Bool { if case .first = self { true } else { false } }
}

/// The two ways a gate parks: a budget from this park, or an absolute instant (#1291).
enum FlowGateWaitLimit {
    case budget(Duration?)
    case until(TurnInstant)
}

package enum FlowGateStep<M: FlowHost> {
    case open(any FlowValue)
    case wait(M.BarrierKey, timeout: Duration?)
    /// Parks the caller until its release or an absolute instant on the core's clock (#1291):
    /// every park of the gate keeps the instant, where `wait`'s budget restarts at each park.
    case waitUntil(M.BarrierKey, until: TurnInstant)
    /// Files a request with this ask, which the gate's `run` takes in the worker; the gate runs
    /// again with its result as the wake (`.result`). A failed request (`run` threw), or one past
    /// its deadline, takes `onFailure`, and the body doesn't see it.
    case request(any FlowValue, deadline: Duration?)
    /// Arms the instance's timer; the gate runs again when it fires (a deferred re-check, D7).
    case after(Duration)
}

/// What an exit answers the caller.
package enum FlowExit<Value: Sendable>: Sendable {
    case done(Value)
    case refused(any Error)
    case failed(any Error)
}

/// A link's worker side (5d-pre item 4): it takes the ask its link's `prepare` (or its gate's
/// body) returned in the turn, and the worker's handle, and resolves off the turn. A throw is a
/// failed request: the result seam routes it to `onFailure` with the error.
package typealias FlowRun<M: FlowHost> = @Sendable (any FlowValue, FlowWorker<M>) async throws -> any FlowValue

/// A filed request, as data (5d-pre item 4): which definition's link filed it, and its ask. It is
/// matched by its `FlowSeam` alone, like any result; the worker finds the link's `run` in the
/// host's definitions (`TurnActor.flowRun`), which are fixed for the host's life. `owner` and
/// `name` are the definition's, so a call run against another host's definitions stops, as a
/// start of another set does (`checkStart`).
package struct FlowCall: Sendable {
    package let definition: Int
    package let link: Int
    package let ask: any FlowValue
    /// The worker's input by value (#1321): what the link's `prepare` built in the turn besides
    /// its ask, handed to `run` on its `FlowWorker`. `Sendable`, not plain: it lives with the
    /// request (the host's effect, then the worker's task) and never in the record or the
    /// model, so a later step that ends the instance can't take it from the worker. nil: the
    /// link carries none.
    package let payload: (any Sendable)?
    let owner: FlowSetToken?
    /// The flow's name. Package (#1637): a host routes a late result by it (M1).
    package let name: String
}

/// What a `.prepare` link's turn side decides (#1321, #1417): a request, with its ask (plain, as
/// every ask) and its worker's input by value if any (`FlowCall.payload`), or to pass the link's
/// value on to the next link in the same entry, with no request and no worker call. The decision
/// is made in the turn from the model and the link's input alone, so replay makes the same one;
/// it has no record entry of its own.
package enum FlowFiling: Sendable {
    case request(ask: any FlowValue, payload: (any Sendable)?)
    /// No request this time: the next link gets this value, in the same entry.
    case passOn(any FlowValue)
    /// No request this time, because the value it would have asked for is known in the turn
    /// (#1424): the link's validate and apply still run, on this value, as they would on a
    /// worker's result. A `.completion` link decides in this entry; an `.inputTurn` link appends the
    /// value as the land's input, as a result would, and decides in that turn.
    case resolved(any FlowValue)

    /// A request with an optional payload.
    package init(_ ask: any FlowValue, payload: (any Sendable)? = nil) {
        self = .request(ask: ask, payload: payload)
    }
}

/// A typed link's filing (#1321): the ask and the worker's input by value, which `run` gets as
/// its second argument. The payload is `Sendable` and needn't be plain.
package struct FlowAsk<Ask: FlowValue, Payload: Sendable>: Sendable {
    package let ask: Ask
    package let payload: Payload

    package init(_ ask: Ask, payload: Payload) {
        self.ask = ask
        self.payload = payload
    }
}

/// What a request's `run` gets besides its ask (5d-pre item 4): the host's behavior (its
/// resolvers and services), the seam, and the fenced act (`FlowFence`, D20). No actor: a `run`
/// can't send to the actor or keep it; it acts only through `act`, whose fence refuses a seam
/// that moved on, so a worker kept past its request acts on nothing.
package struct FlowWorker<M: FlowHost>: Sendable {
    package let behavior: M.Behavior
    /// The request's payload (#1321, `FlowCall.payload`): nil when its link carries none. A
    /// typed link's `run` gets it cast back as its second argument, and a worker without it
    /// (`withoutPayload()`): a worker may be kept past its request, and a kept copy must not
    /// keep the payload alive. The payload lives as long as the run's own reference to it.
    package let payload: (any Sendable)?
    package var seam: FlowSeam { fence.seam }

    /// This worker without its payload: what a typed `run` is handed (#1321).
    func withoutPayload() -> FlowWorker<M> {
        FlowWorker(behavior: behavior, payload: nil, fence: fence)
    }
    let fence: FlowFence<M.FlowAccess>

    /// An interim exception (#1427): a fenced act runs host code from a worker, outside the
    /// model's turns. It is removed once the adapter's state moves into its model (#546 B3).
    /// New flows decide in an apply, leave effects owed to the host's after-commit step, and
    /// return work as a worker's result (`Notes/design/handler-principles.md`, rules 6 and 7).
    ///
    /// The fenced act (D20): `body` runs only while the seam is current. On `false` the worker
    /// doesn't act and doesn't retry; it returns its result as usual, whose seam ends the flow.
    /// It takes no access, so a host whose access is `Never` (the default) runs it too.
    package func interimAct(_ body: @escaping @Sendable () -> Void) async -> Bool {
        await fence.actPlain(body)
    }

    /// The fenced act with a value (B2, D64): `body` gets the host's access (`M.FlowAccess`),
    /// borrowed for the body's length, and runs only while the seam is current, in the fence's
    /// segment; its value comes back. `nil`: refused, and `body` didn't run. The contract on
    /// `nil` is `interimAct`'s on `false`.
    ///
    /// The access is the host's choice: a non-`Sendable` value with the operations the host
    /// allows a worker (a keeper call that answers a ticket), never the actor. It can't be
    /// returned (`T: Sendable`), sent to a task (`Task`, `Task.detached`, a `@MainActor` task),
    /// put in a `Mutex` or captured by a `@Sendable` closure: the compiler's region checks
    /// refuse each (scripts/must-not-compile/flows/). The turn lint checks the rest: every
    /// access type carries `@available(*, unavailable) extension …: Sendable {}` (a struct that
    /// holds only an actor is `Sendable` without it), and a worker's body holds no
    /// `@unchecked Sendable` or `nonisolated(unsafe)` (`flow-act`).
    ///
    /// Limits, deliberate bypasses the types don't stop: `Mirror(reflecting:)` reads an access's
    /// stored actor (an access type answers an empty `customMirror` to close it), and
    /// `unsafeBitCast` reads anything. On a host whose access is `Never` this act stops the process
    /// (`withAccess`'s default there); its workers use the plain act.
    package func interimAct<T: Sendable>(_ body: @escaping @Sendable (borrowing M.FlowAccess) -> T) async -> T? {
        await fence.act(body)
    }

    #if DEBUG
    /// `interimAct` behind a test's hold (plan §4.4): the hold is awaited, then the fence is read.
    package func interimAct(before hold: @escaping @Sendable () async -> Void, _ body: @escaping @Sendable () -> Void) async -> Bool {
        await fence.actPlain(before: hold, body)
    }

    /// `interimAct(_:)` with a value, behind a test's hold: the hold is awaited, then the fence is read.
    package func interimAct<T: Sendable>(before hold: @escaping @Sendable () async -> Void,
                                  _ body: @escaping @Sendable (borrowing M.FlowAccess) -> T) async -> T? {
        await fence.act(before: hold, body)
    }
    #endif
}

/// A host actor that fences a worker's act (`TurnActor.flowActIsolated`, D20). The host
/// supplies `withAccess`, which hands a body its access value; the engine supplies the fenced
/// act (`TurnActor.flowActIsolated`), so a flow host's actor writes only `withAccess`.
package protocol FlowFenceHost<Access>: Actor {
    /// What a worker's value act gets (D64): non-`Sendable`, with only the operations the host
    /// allows a worker, valid for the body's length. Never the actor itself. `Never` (the
    /// default) for a host whose workers only use the plain act; it writes no `withAccess`.
    associatedtype Access = Never
    /// Hands `body` this actor's access, on this actor. The host's own code: it makes the access
    /// and calls `body` once.
    func withAccess<T: Sendable>(_ body: (borrowing Access) -> T) -> T
    /// Runs `body` with the access only while `seam` is current: its value, or `nil` when
    /// refused (the body didn't run). The engine's (`TurnActor.flowActIsolated`).
    /// `stale`: the worker's note, where a refusal for a moved generation is written (#1266).
    func flowActIsolated<T: Sendable>(_ seam: FlowSeam, stale: FlowStaleNote?, _ body: @Sendable (borrowing Access) -> T) -> T?
    /// The plain act: `body` runs only while `seam` is current, with no access. The engine's.
    func flowActPlain(_ seam: FlowSeam, stale: FlowStaleNote?, _ body: @Sendable () -> Void) -> Bool
    #if DEBUG
    /// `flowActPlain` behind a test's hold: the hold is awaited, then the fence is read.
    func flowActPlain(_ seam: FlowSeam, stale: FlowStaleNote?, before hold: @Sendable () async -> Void, _ body: @Sendable () -> Void) async -> Bool
    /// `flowActIsolated` behind a test's hold: the hold is awaited, then the fence is read.
    func flowActIsolated<T: Sendable>(_ seam: FlowSeam, stale: FlowStaleNote?, before hold: @Sendable () async -> Void,
                                      _ body: @Sendable (borrowing Access) -> T) async -> T?
    #endif
}

extension FlowFenceHost where Access == Never {
    /// A host with no access: a worker's value act reaches here only by mistake (its body would
    /// take a `Never`), and it stops the process, naming the rule, in a release build too. An
    /// unavailable value act for such hosts was tried: overload resolution ranks an unavailable
    /// declaration below the general one, so it never applied.
    package func withAccess<T: Sendable>(_ body: (borrowing Never) -> T) -> T {
        fatalError("withAccess: this host's FlowAccess is Never; its workers use the plain act")
    }
}

/// A worker's note that one of its acts was refused because its instance's generation moved
/// (#1266). Owned by the worker's fence, not by the machine: written in the act's segment, read
/// by `flowRun` once `run` returns, which then completes with `FlowError.generationEnded`. Only
/// the generation refusal writes it; a refusal for a superseded scope, a recorded failure or a
/// cancel leaves it, and those end through their own seam reads.
package final class FlowStaleNote: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: FlowStaleCompletion?
    init() {}
    var value: FlowStaleCompletion? { lock.withLock { completion } }
    func set(_ error: FlowError) {
        guard case .generationEnded(let began, let current) = error else { return }
        lock.withLock { if completion == nil { completion = FlowStaleCompletion(began: began, current: current) } }
    }
}

/// The completion `flowRun` makes for a worker whose act was refused for a moved generation
/// (#1266). The engine's own type, which a host can't construct: a `FlowError.generationEnded`
/// a worker rethrows (another flow's) is an ordinary failure and reaches `onFailure`.
struct FlowStaleCompletion: Error {
    let began: UInt64
    let current: UInt64?
}

/// A worker's handle on its host's fence: the act, and nothing else of the actor. It holds the
/// actor weakly, as the worker's closure did, so a worker kept past its host acts on nothing.
/// One signal: a value means the body ran, `nil` means refused. A generic method, as
/// `MainActor.run` and `withLock` are, so the value needs no box and no cast.
struct FlowFence<Access>: Sendable {
    weak let host: (any FlowFenceHost<Access>)?
    let seam: FlowSeam
    /// The worker's own note of an act refused for a moved generation (#1266), read by `flowRun`
    /// when `run` returns: the completion carries it, so the result's step needs no other state.
    let stale = FlowStaleNote()

    init(host: any FlowFenceHost<Access>, seam: FlowSeam) {
        self.host = host
        self.seam = seam
    }

    func act<T: Sendable>(_ body: @escaping @Sendable (borrowing Access) -> T) async -> T? {
        guard let host else { return nil }
        return await Self.act(on: host, seam, stale, body)
    }

    private static func act<H: FlowFenceHost<Access>, T: Sendable>(
        on host: H, _ seam: FlowSeam, _ stale: FlowStaleNote, _ body: @escaping @Sendable (borrowing Access) -> T
    ) async -> T? {
        await host.flowActIsolated(seam, stale: stale, body)
    }

    func actPlain(_ body: @escaping @Sendable () -> Void) async -> Bool {
        guard let host else { return false }
        return await Self.actPlain(on: host, seam, stale, body)
    }

    private static func actPlain<H: FlowFenceHost<Access>>(
        on host: H, _ seam: FlowSeam, _ stale: FlowStaleNote, _ body: @escaping @Sendable () -> Void
    ) async -> Bool {
        await host.flowActPlain(seam, stale: stale, body)
    }

    #if DEBUG
    func actPlain(before hold: @escaping @Sendable () async -> Void, _ body: @escaping @Sendable () -> Void) async -> Bool {
        guard let host else { return false }
        return await Self.actPlain(on: host, seam, stale, before: hold, body)
    }

    private static func actPlain<H: FlowFenceHost<Access>>(
        on host: H, _ seam: FlowSeam, _ stale: FlowStaleNote, before hold: @escaping @Sendable () async -> Void, _ body: @escaping @Sendable () -> Void
    ) async -> Bool {
        await host.flowActPlain(seam, stale: stale, before: hold, body)
    }

    func act<T: Sendable>(before hold: @escaping @Sendable () async -> Void,
                          _ body: @escaping @Sendable (borrowing Access) -> T) async -> T? {
        guard let host else { return nil }
        return await Self.act(on: host, seam, stale, before: hold, body)
    }

    private static func act<H: FlowFenceHost<Access>, T: Sendable>(
        on host: H, _ seam: FlowSeam, _ stale: FlowStaleNote, before hold: @escaping @Sendable () async -> Void,
        _ body: @escaping @Sendable (borrowing Access) -> T
    ) async -> T? {
        await host.flowActIsolated(seam, stale: stale, before: hold, body)
    }
    #endif
}

/// A link: named by its first stage (plan §3.2). `validate` reads, `apply` writes and can't fail.
/// Its closures take the host's frame (plan §7.5): `borrowing` in a stage before the decision
/// (`prepare`, a gate's body, `validate`), `inout` in `apply`. A frameless host writes them
/// without it (the extension below).
package enum FlowLink<M: FlowHost>: Sendable {
    /// `apply` returns the next value with what the link owes: an owing commit link's commands
    /// (#546 B3-1c), and nothing for any other apply.
    case apply(String, apply: @Sendable (inout M, inout M.Frame, any FlowValue) -> FlowApplied<M>)
    /// `supersedes`: the scope this link claims (a `.validate` link runs once), read from the
    /// link's input before its validate, and claimed only when the link accepts: a refused
    /// link supersedes nobody (#1182). `acquires`: a name its apply acquires, provisional until the step commits.
    /// `decision`: the link's validate and apply, run only together (D32).
    case validate(
        String,
        supersedes: (@Sendable (any FlowValue) -> FlowScope)?,
        acquires: String?,
        decision: FlowDecision<M>
    )
    /// `prepare` returns the request; its result reaches the decision in one segment.
    case prepare(
        String,
        deadline: Duration?,
        runsIn: FlowRunsIn,
        files: @Sendable (M, borrowing M.Frame, any FlowValue) -> FlowFiling,
        run: FlowRun<M>,
        decision: FlowDecision<M>
    )
    /// `resolves`: what the gate's requests resolve to, checked before a result reaches `body`
    /// (nil: a hand-built gate, which takes any result).
    /// `run`: the worker side of the gate's requests (nil: a gate that files none).
    case gate(String, maxRuns: Int, resolves: FlowTypeCheck? = nil, run: FlowRun<M>? = nil,
              body: @Sendable (M, borrowing M.Frame, any FlowValue, FlowGateWake) -> FlowGateStep<M>)
    /// A delay: the next link gets the same value in the timer's step, after the seam checks.
    case after(String, delay: Duration)
    /// #1637: a step link, run once per wake (`FlowStep`), until it opens or exits. No carried
    /// value: each round reads the model (Q1). `maxRuns`: nil, unbounded. `resolves`: what its
    /// requests resolve to, checked before a result reaches the body. `failures`: a failed
    /// request wakes the body (`.failure`) instead of taking `onFailure`; a deadline still takes
    /// `onFailure`.
    case step(String, maxRuns: Int?, resolves: FlowTypeCheck?, failures: Bool, run: FlowRun<M>?, body: FlowStepBody<M>)

    /// The link's label, as the definition declared it: a host resolves a link index it reads
    /// in a framework answer (`FlowError.landFailed(_:at:)`) by label, once (#1278 F-b).
    package var label: String {
        switch self {
        case let .apply(label, _), let .validate(label, _, _, _), let .prepare(label, _, _, _, _, _),
             let .gate(label, _, _, _, _), let .after(label, _), let .step(label, _, _, _, _, _):
            label
        }
    }

    /// The worker side of the link's requests: a `.prepare` link's `run`, a gate's (nil when
    /// the gate files none); nil for the other links.
    package var run: FlowRun<M>? {
        switch self {
        case .prepare(_, _, _, _, let run, _): run
        case .gate(_, _, _, let run, _): run
        case .step(_, _, _, _, let run, _): run
        case .apply, .validate, .after: nil
        }
    }

    package var name: String {
        switch self {
        case .apply(let name, _), .validate(let name, _, _, _), .prepare(let name, _, _, _, _, _), .gate(let name, _, _, _, _), .after(let name, _),
             .step(let name, _, _, _, _, _): name
        }
    }
}

extension FlowLink {
    /// A hand-built `.prepare` whose turn side returns the ask alone (no payload, #1321).
    package static func prepare(
        _ name: String,
        deadline: Duration?,
        runsIn: FlowRunsIn,
        prepare: @escaping @Sendable (M, borrowing M.Frame, any FlowValue) -> any FlowValue,
        run: @escaping FlowRun<M>,
        decision: FlowDecision<M>
    ) -> Self {
        .prepare(name, deadline: deadline, runsIn: runsIn, files: { host, frame, value in FlowFiling(prepare(host, frame, value)) },
                 run: run, decision: decision)
    }
}

/// A frameless host's links (plan §7.5): the same links, with closures that take the model alone.
extension FlowLink where M.Frame == FlowNoFrame {
    package static func apply(_ name: String, apply: @escaping @Sendable (inout M, any FlowValue) -> any FlowValue) -> Self {
        .apply(name, apply: { host, _, value in FlowApplied(apply(&host, value)) })
    }

    package static func prepare(
        _ name: String,
        deadline: Duration?,
        runsIn: FlowRunsIn,
        prepare: @escaping @Sendable (M, any FlowValue) -> any FlowValue,
        run: @escaping FlowRun<M>,
        decision: FlowDecision<M>
    ) -> Self {
        .prepare(name, deadline: deadline, runsIn: runsIn, files: { host, _, value in FlowFiling(prepare(host, value)) },
                 run: run, decision: decision)
    }

    package static func gate(
        _ name: String, maxRuns: Int, resolves: FlowTypeCheck? = nil, run: FlowRun<M>? = nil,
        body: @escaping @Sendable (M, any FlowValue, FlowGateWake) -> FlowGateStep<M>
    ) -> Self {
        .gate(name, maxRuns: maxRuns, resolves: resolves, run: run, body: { host, _, value, wake in body(host, value, wake) })
    }
}

/// A registration's identity: one object per `FlowSet.add`, compared by identity. The stored
/// definition and the start that `add` returns carry it, so a start is matched to the very
/// definition it was made for, and not to an index and a name another set, or a diverged copy
/// of the same set, may share. It is no model state and needs no counter.
final class FlowSetToken: Sendable {}

/// What a definition declares (plan §3.3): a flow (the join) or a handler (an action as a one-link
/// chain). The kind sets the result order (MF-5) and the delivery boundary (rev 0.3.4's MF-1).
package enum FlowKind: Sendable {
    case flow
    case handler
}

/// Which of a failed result and the caller's cancel a result seam routes first (MF-5).
package enum FlowResultOrder: Sendable {
    /// A flow's order (§4.2): the cancel is checked before the failure is routed (today's join).
    case cancelFirst
    /// A handler's (an action's) order: today's `completeActionBody` answers a failed resolution
    /// with its error whatever the cancel, and checks the cancel on success only (LK:6905–6910).
    case failureFirst
}

extension FlowDefinition {
    /// The `run` of the link at `index`, if it files requests.
    func run(at index: Int) -> FlowRun<M>? { links.indices.contains(index) ? links[index].run : nil }
}

/// How far `runsDuringDrain(_:)` carries a flow through a drain (F5-core).
package enum FlowDrainScope: Sendable {
    /// The begin only: a later seam exits with `onDrain` (the leave, the stop).
    case begin
    /// Every seam: the flow that carries the drain itself.
    case everySeam
}

package struct FlowDefinition<M: FlowHost>: Sendable {
    // Every part a flow's author writes is fixed once built (`let`), so a definition can't be
    // edited in place (its `call` or `hasCaller` cleared, its links swapped). That is all `let`
    // gives: the parts are readable in the package and the init takes links, so `package` code
    // can still build a second definition around a typed flow's links, with no `call`.
    /// The one part that isn't `let`: the token of this definition's registration, set once by
    /// `FlowSet.add` on the copy it stores, and internal, so nothing outside the module writes
    /// it (nil for a definition used outside a set). A start is checked against it.
    var owner: FlowSetToken?
    package let name: String
    package let links: [FlowLink<M>]
    /// What the flow begins with, checked by `flowBegin` (nil: a hand-built definition, which
    /// takes any value).
    package let call: FlowTypeCheck?
    /// Whether the flow has a caller, checked by `flowBegin` (nil: a hand-built definition,
    /// which may be begun either way).
    package let hasCaller: Bool?
    /// Whether a begin on a draining land is refused before link 0, with `onDrain` (#1208, read
    /// at `flowBegin` with `flowIsDraining(_:)`, after a halted or ended land and the type and
    /// origin checks, and before a caller's cancel).
    /// - nil, the default: a flow begun with no caller is refused (a trigger, or a handler begun
    ///   with no caller: begun from a host's step that passes no intake check). The engine never
    ///   refuses a caller's flow during a drain, nor reads the drain for one; the host's intake
    ///   check does that, before the begin. A cancelled caller's flow then exits `.cancelled`.
    /// - true: refused whether or not it has a caller; the drain answers a cancelled caller too.
    /// - false: never refused at the begin. The framework's flows that must run during a drain
    ///   (the leave, the drain, the stop) declare it (`runsDuringDrain()`).
    /// Only the begin reads this: a later seam of the flow still checks the drain (§4.2 check 2),
    /// unless `passesDrainSeams`.
    package let refusesDuringDrain: Bool?
    /// Whether every seam of the flow skips the drain check (§4.2 check 2), not only its begin
    /// (F5-core, `runsDuringDrain(.everySeam)`). For the flow that carries the drain itself: its
    /// links run on a draining land by design. Implies `refusesDuringDrain == false`. The leave
    /// and the stop keep the begin-only form, so they still stop at a later seam.
    package let passesDrainSeams: Bool
    /// The host's teardown (F5-core, `.teardown()`): the flow that carries the land's end,
    /// begun only by the host (`flowBeginTeardown`), at most one definition per host and one
    /// instance at a time. A recorded land failure doesn't halt it: its events still step and
    /// its steps commit, so its requests (a port call, a destroy handler's resolvers) leave the
    /// step on a failed land. Every other instance still settles. Implies `passesDrainSeams`.
    /// `.teardown()` is checked by `end()` (`.unsuperseded()`, no acquires); a hand-built
    /// `FlowDefinition(isTeardown: true)` bypasses that check.
    package let isTeardown: Bool
    /// The link that carries `commits: .cancelContract`: past it the caller's cancel isn't read.
    package let commitLink: Int?
    /// What the flow's links acquire (`acquires:`), as declared. The engine releases what an
    /// instance's record acquired; it doesn't read this list.
    package let acquires: [String]
    /// The commit's terminal exits hand their reply to the host instead of sending it (plan §7.5,
    /// rev 0.5.17): the entry returns it (`FlowEntryResult.handoffs`), and the host answers it in
    /// the same step, after its drain. Accepted only when no link follows the commit point
    /// (`buildRefusal`).
    package let repliesThroughHost: Bool
    package let kind: FlowKind
    /// A flow checks the cancel first; a handler routes a failure first.
    package var resultOrder: FlowResultOrder { kind == .handler ? .failureFirst : .cancelFirst }
    package let onDrain: @Sendable (M, Int) -> FlowExit<any FlowValue>
    package let onSuperseded: @Sendable (M, Int) -> FlowExit<any FlowValue>
    package let onCancelled: @Sendable (M, Int) -> FlowExit<any FlowValue>
    package let onFailure: @Sendable (M, Int, any Error) -> FlowExit<any FlowValue>
    /// The host's generation for an instance begun with this call (#1266), or nil: unfenced.
    /// Read from the model at the begin (the stamp) and again before each link up to the commit,
    /// at each wake's seam, at each act and in `flowEndStale`; a different value ends the
    /// instance with `FlowError.generationEnded`. Synchronous, model-only and pure: it runs under
    /// the tripwire as a link body does, never in part 3.
    package let generation: (@Sendable (M, any FlowValue) -> UInt64?)?
    /// #1637 PR 1b: the type a signal to this flow's instances must have, or nil: the flow takes
    /// no signals (`flow(...)`, a hand-built definition).
    package let signal: FlowTypeCheck?
    /// The group an instance joins, from the begin's value (`signalFlow(…, group:)`), or nil.
    package let signalGroup: (@Sendable (any FlowValue) -> String)?
    /// How many signals an instance may queue: at least 1 (`end()` traps, `buildRefusal` names it
    /// for a hand-built definition).
    package let signalBound: Int
    /// Every signal must arrive: the first link is a step link and every other link comes after
    /// the last step link (`end()` traps, `buildRefusal` names it for a hand-built definition), so a
    /// signal is never queued, only dropped after the end.
    package let signalsMustArrive: Bool
    /// `signalFlow`'s default bound (plan §3.2).
    package static var defaultSignalBound: Int { 8 }

    package init(
        name: String,
        links: [FlowLink<M>],
        call: FlowTypeCheck? = nil,
        hasCaller: Bool? = nil,
        refusesDuringDrain: Bool? = nil,
        passesDrainSeams: Bool = false,
        isTeardown: Bool = false,
        commitLink: Int? = nil,
        acquires: [String] = [],
        repliesThroughHost: Bool = false,
        kind: FlowKind = .flow,
        onDrain: @escaping @Sendable (M, Int) -> FlowExit<any FlowValue>,
        onSuperseded: @escaping @Sendable (M, Int) -> FlowExit<any FlowValue>,
        onCancelled: @escaping @Sendable (M, Int) -> FlowExit<any FlowValue>,
        onFailure: @escaping @Sendable (M, Int, any Error) -> FlowExit<any FlowValue>,
        generation: (@Sendable (M, any FlowValue) -> UInt64?)? = nil,
        signal: FlowTypeCheck? = nil,
        signalGroup: (@Sendable (any FlowValue) -> String)? = nil,
        signalBound: Int = FlowDefinition.defaultSignalBound,
        signalsMustArrive: Bool = false
    ) {
        self.generation = generation
        self.signal = signal
        self.signalGroup = signalGroup
        self.signalBound = signalBound
        self.signalsMustArrive = signalsMustArrive
        self.name = name
        self.links = links
        self.call = call
        self.hasCaller = hasCaller
        precondition(!passesDrainSeams || refusesDuringDrain == false,
                     "flow \(name): a flow that passes the drain's seams runs its begin during a drain too")
        self.refusesDuringDrain = refusesDuringDrain
        precondition(!isTeardown || passesDrainSeams,
                     "flow \(name): a teardown passes the drain's seams (`runsDuringDrain(.everySeam)`)")
        self.passesDrainSeams = passesDrainSeams
        self.isTeardown = isTeardown
        self.commitLink = commitLink
        self.acquires = acquires
        self.repliesThroughHost = repliesThroughHost
        self.kind = kind
        self.onDrain = onDrain
        self.onSuperseded = onSuperseded
        self.onCancelled = onCancelled
        self.onFailure = onFailure
    }
}

extension FlowDefinition {
    /// Why this definition can't be built, or nil (plan §7.5, rev 0.5.17): a definition that
    /// replies through its host may have no link after its commit point, since a later link could
    /// reach `.done` in a step that no host drain follows.
    /// The first link whose decision runs in the commit's entry (plan §7.5, rev 0.5.18): the
    /// commit link, the `.validate` and `.apply` links right before it, and a `.prepare` link
    /// before those, whose decision runs in the result's entry and goes on to the commit. Nil
    /// without a commit link.
    package var commitStepStart: Int? {
        guard let commitLink, links.indices.contains(commitLink) else { return nil }
        var start = commitLink
        // A `.prepare` or gate commit link: its decision runs in a later entry than the links
        // before it.
        switch links[commitLink] {
        case .validate, .apply: break
        case .prepare, .gate, .after, .step: return start
        }
        while start > 0 {
            switch links[start - 1] {
            case .validate, .apply:
                start -= 1
                continue
            case .prepare:
                // Its decision runs in the result's entry, which goes on into the commit.
                start -= 1
            case .gate, .after, .step:
                break
            }
            break
        }
        return start
    }

    package var buildRefusal: String? { buildRefusal(stepAfterCommit: true) }

    /// `stepAfterCommit`: whether a step after a `.cancelContract` commit link is refused for
    /// every flow (#1637 0c, C4), not only one that replies through its host. False only for the
    /// begin's `stepAfterCommitHostOnly` mutant.
    func buildRefusal(stepAfterCommit: Bool) -> String? {
        if let refusal = signalRefusal { return refusal }
        if stepAfterCommit, let refusal = stepAfterCommitRefusal { return refusal }
        guard repliesThroughHost else { return nil }
        // A frameless host's entries discard what they return, so its handoffs would be lost.
        guard M.Frame.self != FlowNoFrame.self else { return "\(name): replies through its host, but the host has no frame (handler-principles rule 6)" }
        guard let commitLink else { return "\(name): replies through its host but names no commit link (handler-principles rule 6)" }
        guard links.indices.contains(commitLink) else {
            return "\(name): replies through its host, but its commit link \(commitLink) isn't one of its \(links.count) links (handler-principles rule 6)"
        }
        guard commitLink == links.count - 1 else {
            return "\(name): replies through its host, but link \(commitLink + 1) follows its commit point (handler-principles rule 6: nothing runs after the commit)"
        }
        return nil
    }
}

extension FlowDefinition {
    /// Why a step follows this definition's `.cancelContract` commit link, or nil (#1637 0c, C4;
    /// rule 6): a step's rounds decide again on each wake, which a decided flow can't. `end()`
    /// traps on it; `buildRefusal` names it for a hand-built definition.
    package var stepAfterCommitRefusal: String? {
        guard let commitLink, commitLink >= 0 else { return nil }
        for index in links.indices where index > commitLink {
            if case .step = links[index] {
                return "\(name): link \(index) is a step after its commit link \(commitLink) (handler-principles rule 6: a step's rounds decide again on each wake)"
            }
        }
        return nil
    }

    /// Why this definition's signal settings can't be built, or nil (#1637 PR 1b, plan §3.2):
    /// the bound is at least 1, and `signalsMustArrive` needs a first step link and no other
    /// link before the last step link.
    var signalRefusal: String? {
        if signal != nil, signalBound < 1 {
            return "\(name): its signal bound is \(signalBound): an instance may queue at least 1 signal"
        }
        guard signalsMustArrive else { return nil }
        guard signal != nil else { return "\(name): every signal must arrive, but it takes no signals" }
        func isStep(_ link: FlowLink<M>) -> Bool {
            if case .step = link { true } else { false }
        }
        guard let first = links.first, isStep(first) else {
            return "\(name): every signal must arrive, so its first link is a step link (a signal is never queued)"
        }
        let lastStep = links.lastIndex(where: isStep) ?? 0
        if let other = links[..<lastStep].firstIndex(where: { !isStep($0) }) {
            return "\(name): every signal must arrive, but its link \(links[other].label) comes before its last step link \(links[lastStep].label) (a signal there would be queued)"
        }
        return nil
    }
}

/// #1637 PR 1b: what a step round left for the sequence it runs in (`runStepSequence`).
enum FlowRoundOutcome: Equatable {
    /// The round opened the step: the next link runs.
    case opened
    /// The round returned `.keep` or `.idle`: the sequence's next wake may run.
    case continues
    /// The round requested, parked or exited.
    case ended
    /// The round was refused (the framework's exit), or a seam or the step's bound ended the
    /// instance before it ran: nothing of it is the sequence's result.
    case refused
}

/// A reply the commit hands to its host instead of sending it (`repliesThroughHost`, plan §7.5,
/// rev 0.5.17). Step-local: the entry returns it, and nothing stores it.
///
/// The handoff carries the instance's target (#1746 §6.2): a caller or a conversation, never
/// nobody. The engine counts it as handed over, so none of its own exits answers it again; from
/// the handoff on, the host owes the reply.
package struct FlowHandoff: Sendable {
    package let target: ReplyTarget
    package let reply: FlowExit<any FlowValue>

    /// A caller's handoff: the target's caller. A host that gets conversations' handoffs reads
    /// `target` instead; this traps on one.
    package var caller: InputID {
        guard case .caller(let caller) = target else { preconditionFailure("FlowHandoff: a conversation's handoff has no caller") }
        return caller
    }

    /// A host that answers on the commit's behalf after its drain (the keeper's join, #954
    /// 5b-2b) builds the handoff it sends.
    package init(caller: InputID, reply: FlowExit<any FlowValue>) {
        self.target = .caller(caller)
        self.reply = reply
    }

    /// A conversation's handoff (#1746 §6.2): the host answers `token`.
    package init(conversation token: UInt64, reply: FlowExit<any FlowValue>) {
        self.target = .conversation(token: token)
        self.reply = reply
    }
}

/// What a frame-taking entry returns to its host: the replies its commit handed over.
package struct FlowEntryResult: Sendable {
    package var handoffs: [FlowHandoff] = []
    /// A begin's instance (#1266), also when the begin ended it at once (`flowIsLive` tells);
    /// nil from the other entries.
    package var begun: FlowInstanceID?
    /// #1637 PR 1b: the instances a signal reached, in instance order: queued, or run (its
    /// seams and the step's bound passed, its round not refused). Not an instance the bound, a
    /// seam or a refused round ended instead, nor one the entry refused; empty from the other
    /// entries. A step that settles keeps what it queued (the
    /// land's end drops it, counted).
    package var signalled: [FlowInstanceID] = []
    package init(handoffs: [FlowHandoff] = [], begun: FlowInstanceID? = nil, signalled: [FlowInstanceID] = []) {
        self.handoffs = handoffs
        self.begun = begun
        self.signalled = signalled
    }
}

/// A value the engine stamps with its instance when a gate opens (#1266): the next link reads
/// its own instance from the value it receives, not from a table or an ambient read.
package protocol FlowInstanceStamped: FlowValue {
    func stamped(_ instance: FlowInstanceID) -> any FlowValue
}

/// The engine's rules (plan §4.9), one switch each, for the mutation runs. Off: plan rev 0.3.3's
/// behavior, under which the rule's tests fail. Only a debug build reads them: a release build's
/// engine has every rule on and no mutation, folded to the plain path (`rule`, `mutant`), and its
/// `FlowTable` refuses any other set.
package struct FlowRules: OptionSet, Sendable, Hashable {
    package let rawValue: UInt16
    package init(rawValue: UInt16) { self.rawValue = rawValue }

    /// MF-1: a seam reads the caller's cancel live (the host's flag, or `Turn.callerWaits`),
    /// never the release's snapshot carried into the resume's step.
    package static let liveCallerCancel = FlowRules(rawValue: 1 << 0)
    /// MF-1: the `.ignoresCancel` caller's wake goes through the seam order (drain and
    /// superseded first), not straight to `onCancelled`.
    package static let wakeThroughSeam = FlowRules(rawValue: 1 << 1)
    /// MF-2: one terminal transition per request: an abandonment is a seam (drain, superseded,
    /// cancel, then the deadline), and one whose instance already ended is cleanup only.
    package static let oneTerminalPerRequest = FlowRules(rawValue: 1 << 2)
    /// MF-3: a failed final check settles in its own step, framework code only.
    package static let settleOnFailedCheck = FlowRules(rawValue: 1 << 3)
    /// MF-3: new requests and waits are filed at the commit, not as part 1 asks for them.
    package static let stageUntilCommit = FlowRules(rawValue: 1 << 4)
    /// MF-4: the step that drops a pending `.inputTurn` input owns that instance's end.
    package static let dropStepOwnsInputTurn = FlowRules(rawValue: 1 << 5)
    /// MF-5: a definition's `resultOrder` is honored (a handler routes a failure first).
    package static let resultOrderPerKind = FlowRules(rawValue: 1 << 6)
    /// Should 2: a cross-core act checks the scope's fence as well as the generation.
    package static let scopeAtAct = FlowRules(rawValue: 1 << 7)
    /// Rev 0.3.4 MF-1: a handler's delivered input reads no cancel at its turn (delivery ends an
    /// action's cancel window, as today's tickless branch).
    package static let deliveryEndsCancel = FlowRules(rawValue: 1 << 8)
    /// Rev 0.3.4 MF-2: a wait filed again after a wake keeps its original deadline, and a wait
    /// that comes back expired is a timeout, not a cancel.
    package static let waitKeepsItsOutcome = FlowRules(rawValue: 1 << 9)
    /// Rev 0.3.4 MF-3: a settlement clears every event it consumed, and every entry skips an
    /// instance that waits for the end; a release runs the final check first.
    package static let settleClearsEvents = FlowRules(rawValue: 1 << 10)
    /// Rev 0.3.5 MF-1 (fail-stop): once a failure is recorded, every ordinary entry settles its
    /// event and runs no link (no gate, `validate` or `apply`).
    package static let failStop = FlowRules(rawValue: 1 << 11)
    /// Rev 0.3.5 should 2 (D27): every deadline a step files is computed from the batch's clock
    /// sample before the final check, so the commit reads no clock (no `.clockRead` diagnostic).
    package static let deadlinesBeforeCheck = FlowRules(rawValue: 1 << 12)
    /// Q-5b-1 (B, plan rev 0.5.3 §4.3): the step that stages a claim ends the older live
    /// instance of that scope, whatever it is parked on, by the supersede walk: `onSuperseded`
    /// staged in part 1, the ending in the commit. Off: the older instance stays parked until
    /// its next seam (P1's behaviour).
    package static let supersedeWalk = FlowRules(rawValue: 1 << 13)

    package static let all: FlowRules = [
        .liveCallerCancel, .wakeThroughSeam, .oneTerminalPerRequest, .settleOnFailedCheck,
        .stageUntilCommit, .dropStepOwnsInputTurn, .resultOrderPerKind, .scopeAtAct,
        .deliveryEndsCancel, .waitKeepsItsOutcome, .settleClearsEvents, .failStop,
        .deadlinesBeforeCheck, .supersedeWalk,
    ]
}

/// Per rule, one other plausible wrong implementation besides the switch's rev 0.3.3 one. Each is
/// off by default; a mutation run turns one on in a debug build and must go red.
///
/// 128 bits (#1736): the 64 of `UInt64` were taken (bits 60–63 by #1679's mutants). `UInt128`
/// needs macOS 15, the package's floor.
package struct FlowMutations: OptionSet, Sendable, Hashable {
    package let rawValue: UInt128
    package init(rawValue: UInt128) { self.rawValue = rawValue }

    /// `liveCallerCancel`: reads the core's cancel flag, which the cancel hop clears.
    package static let flagOnlyCancel = FlowMutations(rawValue: 1 << 0)
    /// `deliveryEndsCancel`: the delivery boundary applied to a flow too, not only a handler.
    package static let deliveryEndsCancelForFlows = FlowMutations(rawValue: 1 << 1)
    /// `waitKeepsItsOutcome`: a re-filed wait gets its original budget again, from the wake.
    package static let rewaitFullTimeout = FlowMutations(rawValue: 1 << 2)
    /// `oneTerminalPerRequest`: the end's walk retires the request but leaves it in flight, so
    /// its abandonment retires it a second time.
    package static let walkKeepsInFlight = FlowMutations(rawValue: 1 << 3)
    /// `settleClearsEvents`: a settlement leaves a consumed resume's flags on the record.
    package static let settleKeepsResumeFlags = FlowMutations(rawValue: 1 << 4)
    /// `dropStepOwnsInputTurn`: the drop step cleans the instance up but leaves its reply to the end.
    package static let dropCleanupWithoutReply = FlowMutations(rawValue: 1 << 5)
    /// `scopeAtAct`: every act refused.
    package static let refuseEveryAct = FlowMutations(rawValue: 1 << 6)
    /// `scopeAtAct` (should 3 of rev 0.3.4): the act reads the engine's table only.
    package static let actReadsMirrorOnly = FlowMutations(rawValue: 1 << 7)
    /// `wakeThroughSeam`: the wake checks the drain but not the scope's fence.
    package static let wakeSkipsSuperseded = FlowMutations(rawValue: 1 << 8)
    /// `stageUntilCommit`: requests staged, but a gate's wait filed as part 1 asks for it.
    package static let waitsFiledEagerly = FlowMutations(rawValue: 1 << 9)
    /// `resultOrderPerKind`: the failure-first order reads a failure only next to a cancel, so a
    /// lone failure is lost.
    package static let handlerLosesLoneFailure = FlowMutations(rawValue: 1 << 10)
    /// `waitKeepsItsOutcome`: the wake's re-filed waits share one deadline, the earliest.
    package static let rewaitEarliestDeadline = FlowMutations(rawValue: 1 << 11)
    /// `scopeAtAct`: the fence passes for the current seam, but the body never runs, so the
    /// value act answers `nil` and the `Bool` act `false`.
    package static let actSkipsBody = FlowMutations(rawValue: 1 << 12)
    /// `settleOnFailedCheck`: a settlement leaves a consumed input turn on record.
    package static let settleSkipsInputTurns = FlowMutations(rawValue: 1 << 13)
    /// `failStop`: only a queued resume checks the recorded failure.
    package static let failStopResumesOnly = FlowMutations(rawValue: 1 << 14)
    /// `deadlinesBeforeCheck`: a wait's deadline is computed before the check, a request's isn't.
    package static let requestDeadlineInCommit = FlowMutations(rawValue: 1 << 15)
    /// `failStop`: `flowRelease` trusts its final check to fail again and doesn't read the
    /// recorded failure (#954 step 1a).
    package static let releaseTrustsCheck = FlowMutations(rawValue: 1 << 16)
    /// `failStop`: a worker's act doesn't read the recorded failure (Review on #1118, must-fix 1).
    package static let actIgnoresFailure = FlowMutations(rawValue: 1 << 17)
    /// `failStop`: `finishStep` settles or commits by its live check alone, not the recorded
    /// failure.
    package static let finishTrustsCheck = FlowMutations(rawValue: 1 << 18)
    /// `failStop`: a caller's wake doesn't read the recorded failure.
    package static let wakeIgnoresFailure = FlowMutations(rawValue: 1 << 19)
    /// A begin on an ended core runs its links (Review's round 2 on #1118).
    package static let beginRunsAfterEnd = FlowMutations(rawValue: 1 << 20)
    /// `liveCallerCancel`: a begin runs link 0 for a caller that is already cancelled (#1181).
    package static let beginIgnoresCancel = FlowMutations(rawValue: 1 << 21)
    /// `liveCallerCancel`: a worker's act doesn't read its caller's cancel (#1181).
    package static let actIgnoresCancel = FlowMutations(rawValue: 1 << 22)
    /// A `.validate` link stages its scope's claim before its decision, so a refusal still
    /// commits it (#1182).
    package static let claimBeforeDecision = FlowMutations(rawValue: 1 << 23)
    /// A begin on a draining land runs link 0 for a flow that refuses during a drain (#1208).
    package static let beginIgnoresDrain = FlowMutations(rawValue: 1 << 24)
    /// `wakeThroughSeam`: a caller's wake re-files every other wait on its key, a cancelled
    /// caller's included (#1200).
    package static let wakeRefilesCancelled = FlowMutations(rawValue: 1 << 25)
    /// A request whose worker returned no input leaves its live instance as it was: the flow
    /// waits for a result that never comes (#1207).
    package static let noResultIgnored = FlowMutations(rawValue: 1 << 26)
    /// A late nil (a closed request's worker that returned no input) leaves its request in
    /// `retiring` (#1213, Review r1 S1).
    package static let lateNilIgnored = FlowMutations(rawValue: 1 << 27)
    /// A refused wait answers the cancel without the drain and superseded checks (#1213,
    /// Review r1 S2).
    package static let refusalSkipsSeam = FlowMutations(rawValue: 1 << 28)
    /// A worker's act with a value runs its body after the fence refused, and answers its value.
    package static let refusedActRunsBody = FlowMutations(rawValue: 1 << 29)
    /// `flowEnd(where:)` ends every instance, not only the ones its predicate picks.
    package static let flowEndIgnoresMatch = FlowMutations(rawValue: 1 << 30)
    /// `flowEnd(where:)` exits a picked instance without taking its own wait.
    package static let flowEndSkipsOwnWait = FlowMutations(rawValue: 1 << 31)
    /// `failStop`: `flowEnd(where:)` doesn't read the recorded failure.
    package static let flowEndIgnoresFailure = FlowMutations(rawValue: 1 << 32)
    /// `flowEnd(where:)` runs on an ended core (after `endAll`).
    package static let flowEndRunsAfterEnd = FlowMutations(rawValue: 1 << 33)
    /// `supersedeWalk`: the walk runs after the final check, so `onSuperseded` (user code)
    /// runs where D27 allows none.
    package static let supersedeAfterCheck = FlowMutations(rawValue: 1 << 34)
    /// `supersedeWalk`: the walk applies the older instance's ending in part 1, so a failed
    /// final check finds it already ended.
    package static let supersedeEndsInPartOne = FlowMutations(rawValue: 1 << 35)
    /// `supersedeWalk`: the walk skips an instance whose `.inputTurn` result is appended (Q-5b-2's
    /// option B), so its caller waits and its hold stays until check 3 at its input turn.
    package static let supersedeSkipsInputTurn = FlowMutations(rawValue: 1 << 36)
    /// The foundation rule's tripwire (#1239): the engine leaves `deciding` set after a link's
    /// two closures, so the step's end traps.
    package static let decidingLeftSet = FlowMutations(rawValue: 1 << 37)
    /// The foundation rule's tripwire (#1239): the engine sets `deciding` only after the
    /// decision ran, so nothing between `validate` and `apply` is held.
    package static let decidingSetAfterDecision = FlowMutations(rawValue: 1 << 38)
    /// #1637 E1: an exit's abandoned request is filed after its key ended, so the core refuses it
    /// and its worker never launches (P3's red cell).
    package static let abandonedAfterKeyEnd = FlowMutations(rawValue: 1 << 39)
    /// #1637: a step round with a stale answer isn't refused: its `then` still applies.
    package static let staleAnswerKeepsThen = FlowMutations(rawValue: 1 << 40)
    /// #1637: a step round refused for a stale answer still commits its owed effects.
    package static let staleAnswerRunsOwes = FlowMutations(rawValue: 1 << 41)
    /// #1637: the answer token's presence read from the step's start (`callersAtStart`), not the
    /// staged caller, so a run after an answering run in one step gets a token.
    package static let tokenFromCallersAtStart = FlowMutations(rawValue: 1 << 42)
    /// #1637: a step's reply doesn't clear the record's caller.
    package static let replyKeepsCaller = FlowMutations(rawValue: 1 << 43)
    /// #1637: a step's `.wait` with no caller falls to the gate's generic refusal.
    package static let stepWaitWithoutCallerParks = FlowMutations(rawValue: 1 << 44)
    /// #1637: a step's `now` reads the wall clock instead of the core's segment clock.
    package static let stepNowReadsWallClock = FlowMutations(rawValue: 1 << 45)
    /// #1637: a `.wait` round's answer is staged before the wait is checked.
    package static let waitAnswerStagedFirst = FlowMutations(rawValue: 1 << 46)
    /// #1637: a `.keep` round's answer on a result wake is staged before the `.keep` is checked.
    package static let keepAnswerStagedFirst = FlowMutations(rawValue: 1 << 47)
    /// #1637 PR 1b M1: a step's own wake runs before its queued signals.
    package static let ownWakeBeforeQueue = FlowMutations(rawValue: 1 << 48)
    /// #1637 PR 1b M2: a signal that arrives behind a backlog at a step link runs now.
    package static let signalRunsAsOwnWake = FlowMutations(rawValue: 1 << 49)
    /// #1637 PR 1b M3: an own wake a signal run consumed isn't counted.
    package static let consumedWakeUncounted = FlowMutations(rawValue: 1 << 50)
    /// #1637 PR 1b M4: a signal flow's `.wait` round has its answer staged before the refusal.
    package static let waitInSignalFlowStagedFirst = FlowMutations(rawValue: 1 << 51)
    /// #1637 PR 1b M5: the bound ends an instance one signal late.
    package static let signalBoundOffByOne = FlowMutations(rawValue: 1 << 52)
    /// #1637 PR 1b M6: signals dropped with their instance aren't counted.
    package static let droppedSignalsUncounted = FlowMutations(rawValue: 1 << 53)
    /// #1637 PR 1b M7: a group is matched by its definition's name, not its index.
    package static let groupKeyedByName = FlowMutations(rawValue: 1 << 54)
    /// #1637 PR 1b M8: an entry's refusal is checked after the signal is queued.
    package static let refusalAfterEnqueue = FlowMutations(rawValue: 1 << 55)
    /// #1637 PR 1b M9: a run after the answering run of a sequence gets a token.
    package static let tokenAfterAnswer = FlowMutations(rawValue: 1 << 56)
    /// #1637 PR 1b M10: a later run of a sequence reads the supersede seam (an instance that
    /// claimed earlier in the step supersedes itself).
    package static let sequenceReadsSupersede = FlowMutations(rawValue: 1 << 57)
    /// #1637 0c K4: a step after a `.cancelContract` commit link is refused only for a flow that
    /// replies through its host (the begin's check).
    package static let stepAfterCommitHostOnly = FlowMutations(rawValue: 1 << 58)
    /// #546 B3-1c (Review E3): a non-commit link's owes pass the engine's check and are staged.
    package static let owesOutsideCommitStaged = FlowMutations(rawValue: 1 << 59)
    /// #1679: a commit's ended keys are applied one step late, at the next commit.
    package static let endingKeysOneStepLate = FlowMutations(rawValue: 1 << 60)
    /// #1679: a step's ended keys are applied before its final check (a settled step keeps them).
    package static let endingKeysBeforeFinalCheck = FlowMutations(rawValue: 1 << 61)
    /// #1679: a non-commit link's ended keys pass the engine's check and are staged.
    package static let endingKeysOutsideCommitStaged = FlowMutations(rawValue: 1 << 62)
    /// #1679: an ended key the engine owns passes the engine's check.
    package static let endingKeysEngineKeyStaged = FlowMutations(rawValue: 1 << 63)
    /// #1736 §5.4 (Review's must): `replySpent` set when a round stages the reply, not when the
    /// step commits it, so a round whose staged reply is dropped (a refusal, a framework exit)
    /// still reads spent and its exit owes no terminal reply.
    package static let replySpentAtStaging = FlowMutations(rawValue: 1 << 64)
    /// #1736 §5.4 tier 1: an engine-made exit of a callerless instance with an unspent reply
    /// token owes no terminal reply.
    package static let exitSkipsTerminalReply = FlowMutations(rawValue: 1 << 65)
    /// #1741 (Review r0): the commit doesn't persist `replySpent`, so an instance that replied
    /// in one step and ends in a later one owes a second, terminal reply.
    package static let replySpentNotPersisted = FlowMutations(rawValue: 1 << 66)
    /// #1746 §6.2: a conversation's instance gets no minted waiter, so its gate refuses it.
    package static let tokenWaitNotMinted = FlowMutations(rawValue: 1 << 67)
    /// #1746 §6.2: a conversation's instance owes the terminal reply on every exit, never its
    /// own outcome, and is never handed to its host.
    package static let conversationAnswerOff = FlowMutations(rawValue: 1 << 68)
    /// #1746 (Code-1): a caller's flow refuses a conversation's begin (`noCaller`), as before.
    package static let callerFlowRefusesConversation = FlowMutations(rawValue: 1 << 69)
    /// #1746 (Review): the commit keeps a conversation's handoff whose token its owes replied.
    package static let handoffKeepsRepliedToken = FlowMutations(rawValue: 1 << 70)
    /// #1746 (Review): a conversation begins a definition with a step link.
    package static let conversationRunsSteps = FlowMutations(rawValue: 1 << 71)
    /// #1746 (the second model): a wake's re-filing reads `record.caller`, so a conversation's
    /// wait taken by another caller's wake is lost.
    package static let rewaitReadsCaller = FlowMutations(rawValue: 1 << 72)
}

/// How a gate's wait failed to register (§4.5), mapped in the resume's step.
package enum FlowWaitFailure: Sendable, Equatable {
    /// `.refused(_, .cancelled)` or `.refused(_, .noWaiter)`: the caller's cancel.
    case refused
    /// A wake's re-filing refused for a `.cancelsCall` cancel the core saw (#1213): answered
    /// through the seam checks, so a draining land answers the drain.
    case refusedAtRefiling
    case expired
    // `.refused(_, .ended)` (a gate after `endAll`) isn't one: the commit closes that instance
    // with `landClosed` (`closeUnfiled`), since a queued resume would be dropped.
}

/// One instance: plain data, in the host's table.
package struct FlowRecord<M: FlowHost>: Sendable {
    package var definition: Int
    package var generation: Generation?
    /// The link the instance is at.
    package var link: Int
    /// Who the instance answers (#1746 §6.2), said once: a caller, a conversation, or nobody.
    package var answers: ReplyTarget = .nobody
    package var value: any FlowValue
    /// The begin's value, kept as the begin left it (#1266): the release forward
    /// (`flowReleaseAcquired`) and the generation source read it, never the links' value.
    package let call: any FlowValue
    /// The host's generation at the begin (#1266), when the definition declares a source.
    package var beganUnder: UInt64?
    package var scope: FlowScope?
    /// The definition's `passesDrainSeams`, copied at the begin so a seam's drain check reads no
    /// host definition (F5-core).
    package var passesDrainSeams = false
    /// The definition's `isTeardown`, copied at the begin (F5-core).
    package var isTeardown = false
    /// The current gate's runs.
    package var runs: Int = 0
    package var inFlight: RequestID?
    package var waitKey: M.BarrierKey?
    /// The serial of the wait's registration (`BarrierRegistrationID`, with the caller), kept
    /// when the engine files it and cleared when the wait is over. The instance's own wait is
    /// that registration and no other: not another wait of the same caller, key or payload
    /// (#1157, D47).
    package var waitSerial: BarrierSerial?
    /// The wait's original deadline, kept when a wake files it again (MF-2), and its budget (the
    /// `rewaitFullTimeout` mutant's).
    package var waitDeadline: TurnInstant?
    package var waitTimeout: Duration?
    package var resumeQueued = false
    /// The instant the instance's timer fires at (an `.after` link, a gate's `.after`): armed at
    /// the commit, cleared by the timer's step. The timer's input carries it, and a timer input
    /// that names another instant is stale.
    package var timerAt: TurnInstant?
    /// Rev 0.3.3's carried snapshot (`ReleasedWait.cancelled`), read only with MF-1's rule off
    /// (`callerCancelled`).
    package var releasedCancelled = false
    package var waitFailed: FlowWaitFailure?
    package var inputTurn: UInt64?
    package var acquired: [String] = []
    /// A failed final check consumed this instance's only event: the land's end ends it.
    package var awaitingEnd = false
    /// #1637 PR 1b: the signals postponed for the next step link, oldest first (plain, so they
    /// are model state and replay rebuilds them from their senders' inputs).
    package var signals: [any FlowValue] = []
    /// #1637 PR 1b: the instance's signal group, from its definition's `signalGroup` at the begin.
    package var signalGroup: String?
    /// The caller the instance answers, while it hasn't answered it. Writing nil after the
    /// caller's answer leaves nobody to answer; it never clears a conversation.
    package var caller: InputID? {
        get { if case .caller(let caller) = answers { caller } else { nil } }
        set {
            if let newValue { answers = .caller(newValue) } else if case .caller = answers { answers = .nobody }
        }
    }
    /// #1736: the conversation reply a callerless instance owes, by the request's plain token
    /// (the credit itself is in the replier host's `ReplyCreditTable`).
    package var replyToken: UInt64? { if case .conversation(let token) = answers { token } else { nil } }
    /// #1746 §6.2: the barrier waiter a conversation's instance waits as, minted from the core's
    /// input counter at its begin, so it sorts with callers in the barrier's release order.
    package var tokenWaiter: InputID?
    /// Who the instance waits as at the barrier: its caller, or its conversation's minted waiter.
    package var waiter: InputID? { caller ?? tokenWaiter }
    /// #1736: a committed step's owes held the reply for `replyToken`. Written only in the
    /// commit, from the owes it commits (Review's must): a round's staged reply that a refusal
    /// or a settlement drops leaves it false.
    package var replySpent = false
    /// Where the instance is (`FlowPlace`), read from what it waits for (#1278 F-b).
    package var place: FlowPlace {
        let phase: FlowPlace.Phase =
            if inputTurn != nil { .pendingInputTurn }
            else if inFlight != nil { .worker }
            else if waitKey != nil { .wait }
            else if timerAt != nil { .timer }
            else { .running }
        return FlowPlace(link: link, phase: phase)
    }
}

/// The engine's table, held by the host machine as plain data.
package struct FlowTable<M: FlowHost>: Sendable {
    #if DEBUG
    /// The mutation runs' switches: debug builds only (`FlowRules`).
    package var rules: FlowRules = .all
    package var mutations: FlowMutations = []
    /// The `endingKeysOneStepLate` mutant's carried keys (#1679): empty in every real run.
    package var lateEndingKeysForMutant: [M.Key] = []
    #endif
    package var nextInstance: UInt64 = 0
    package var nextFiling: UInt64 = 0
    package var nextInputTurn: UInt64 = 0
    package var records: [FlowInstanceID: FlowRecord<M>] = [:]
    package var inFlight: [RequestID: FlowSeam] = [:]
    /// Requests whose instance ended while their worker still runs, by request: each leaves at
    /// its worker's return, a late result (`flowLateResult`) or a late nil (`flowAbandoned`
    /// with `.noResult`, #1213).
    package var retiring: [RequestID: FlowSeam] = [:]
    package var latest: [FlowScope: FlowInstanceID] = [:]
    package var inputTurns: [UInt64: FlowInstanceID] = [:]
    /// Set by a failed final check: from then on no exit body runs.
    package var landFailure: String?
    /// Whether the last engine entry that took the host's frame settled its step (plan §7.5):
    /// the host drops what that step's links wrote to the frame. Cleared at the start of every
    /// such entry, so an entry that returns before its step (an unmatched result, a stale
    /// resume) never leaves a stale `true`.
    package internal(set) var stepSettled = false
    /// Witnesses the tests read.
    package var endedTwice = 0
    package var waitEndedForAFlow = 0
    package var lateUnmatched = 0
    package var commits = 0
    package var settlements = 0
    /// Commits that took the batch's first clock sample (D27; should be none).
    package var commitClockReads = 0
    /// Waits filed this step, reported to the diagnostic observer after the commit (D27).
    package var waitsToReport = 0
    /// Filings the ended core refused (a begin or a gate after `endAll`), each closed with
    /// `landClosed` in its commit.
    package var unfiledClosed = 0
    /// #1637 E1: abandoned requests the core refused to file (the key or the core had ended).
    package var abandonedUnfiled = 0
    /// #1637: step answers refused because the caller was already answered or absent.
    package var staleAnswers = 0
    /// #1637 PR 1b: own wakes a signal run consumed (its `.request`, `.open` or `.exit` ended the
    /// sequence before the own wake ran).
    package var wakesConsumed = 0
    /// #1637 PR 1b: queued signals dropped because their instance ended before a step link ran them.
    package var signalsDropped = 0
    /// #1637 PR 1b: signals an entry refused (a wrong type, a definition that takes none, a typed
    /// start naming another definition), before anything was delivered or queued.
    package var signalsRefused = 0

    /// Wrong pairings the engine detected: a value of another type than its seam's
    /// (`FlowError.mismatch`), or a caller's flow begun with no caller (`FlowError.noCaller`). A
    /// trigger's flow has nobody to answer, so this count is what says it happened. It counts
    /// detections, in part 1: a step whose final check then fails still counts one, and its
    /// instance is answered the land's failure.
    package var mismatches = 0
    /// Timer inputs that matched no armed timer (no instance, or another instant) and were ignored.
    package var staleTimers = 0
    /// Instances a debug build's check found parked on a wait nobody holds any more, and ended
    /// (`FlowError.waitLost`). A release build doesn't run the check and leaves this at zero.
    package var lostWaits = 0
    /// Flow waits that ended and weren't their instance's own (`flowWaitEnded`'s tripwire: no
    /// instance on record, or another registration than its record names). Only the engine builds
    /// a flow's payload, so this stays at zero unless the engine is wrong, a host waited a
    /// handed payload again, or the host ended the core around the engine:
    /// after a plain `endAll` a flow's own wait has its `.ended` hook queued, and a mail that
    /// steps first (the engine's end) removes the record before the hook finds it.
    package var strayFlowWaits = 0
    /// #1746: conversations' handoffs dropped because the same step's owes replied to their
    /// token (an answer that would have gone twice). Zero on a correct host.
    package var doubleAnswersRefused = 0
    /// Journal entries the debug lost-wait check read (`endLostWaits`): one per removal of a
    /// wait the engine filed, and one more for a removal that waited for its hook or that its
    /// step had in hand. What the check's steps cost, for the tests that pin it to what
    /// changed. A release build leaves it at zero.
    package var lostWaitLooks = 0
    #if DEBUG
    /// String witnesses the tests read: debug builds only, so a release build formats and keeps
    /// none of them (`witness`).
    package var exitLog: [String] = []
    package var acquiresReleased: [String] = []
    /// Which step retired each request: "walk", "exit" or "abandonment" (MF-2). An abandonment
    /// moves the request to `retiring`, except a live `.noResult` (#1207), whose worker has
    /// already returned: that one is witnessed with nothing left to retire.
    package var retiredBy: [String] = []
    /// Each wait's limit as filed with the core ("f1 until 5s", "f1 budget 5s", "f1 none").
    package var waitLimits: [String] = []
    /// Lines not kept because their history was full (#1201): each of the four string
    /// witnesses stops at `witnessCap` entries, as the seam witness does, so a debug server's
    /// tables don't grow with every finished instance.
    package var witnessDropped = 0
    /// Input turns that found no instance (Q-5b-2 = A): a result appended for an instance the
    /// supersede walk ended before its turn is dropped there, with no reply and no hold.
    package var unmatchedInputTurns = 0
    package static var witnessCap: Int { 256 }
    /// The seam witness (plan §6): one entry per run of the seam checks, written by `seamExit`
    /// and nowhere else, for the interleaving driver to learn a flow's seams from. A test
    /// drains it (`takeSeamWitness`); undrained it stops at `seamWitnessCap` entries and counts
    /// the rest in `seamWitnessDropped`. Framework values only (`FlowSeamPassage`), read by no
    /// step, and in no record, reply or output.
    package var seamWitness: [FlowSeamPassage] = []
    /// Passages not recorded because the witness was full.
    package var seamWitnessDropped = 0
    package static var seamWitnessCap: Int { 256 }

    /// Records one run of the seam checks: `seamExit`'s, and nobody else's. Full, the witness
    /// counts the passage instead of keeping it.
    package mutating func noteSeam(_ passage: FlowSeamPassage) {
        if seamWitness.count < Self.seamWitnessCap {
            seamWitness.append(passage)
        } else {
            seamWitnessDropped += 1
        }
    }

    /// Appends `line` to the string witness `kind`, or counts it once that history is full.
    mutating func noteWitness(_ kind: FlowWitness, _ line: String) {
        func keep(_ history: inout [String]) {
            if history.count < Self.witnessCap { history.append(line) } else { witnessDropped += 1 }
        }
        switch kind {
        case .exitLog: keep(&exitLog)
        case .acquiresReleased: keep(&acquiresReleased)
        case .retiredBy: keep(&retiredBy)
        case .waitLimits: keep(&waitLimits)
        }
    }

    /// Takes the seam witness and clears it, with its dropped count.
    package mutating func takeSeamWitness() -> (passages: [FlowSeamPassage], dropped: Int) {
        defer {
            seamWitness = []
            seamWitnessDropped = 0
        }
        return (seamWitness, seamWitnessDropped)
    }
    #endif

    /// `rules` and `mutations` are a debug build's: a release build takes only the defaults, and
    /// stops on any other set rather than run a mutation run's tests on the plain engine.
    package init(rules: FlowRules = .all, mutations: FlowMutations = []) {
        #if DEBUG
        self.rules = rules
        self.mutations = mutations
        #else
        if rules != .all || !mutations.isEmpty {
            fatalError("FlowTable: rule switches and mutations need a debug build")
        }
        #endif
    }

    package var isEmpty: Bool { records.isEmpty && retiring.isEmpty && inFlight.isEmpty }
}

/// What a flow carries across a seam and answers with: plain data, so an instance's record
/// stays plain data in the host's model (plan §4.1). The table holds it as `any FlowValue`; a
/// typed flow (`Flow`) casts it back at each link. The values the host fills (a flow's first
/// value, a request's result) are checked by the engine first (`FlowTypeCheck`).
package protocol FlowValue: PlainData, Sendable {}

extension Bool: FlowValue {}
extension Int: FlowValue {}
extension UInt64: FlowValue {}
extension String: FlowValue {}
extension Optional: FlowValue where Wrapped: FlowValue {}
extension Array: FlowValue where Element: FlowValue {}

/// What a barrier wait of a flow host holds (D36): a flow's wait holds its instance, and a wait
/// of the host's own holds the host's payload.
///
/// Only the engine can build the flow side: the storage and its `flow` factory are internal to
/// this module (an unforgeable token, as a capability or a newtype with a private constructor).
/// A host builds `.host(payload)` and reads either side back (`host`, `flow`). The payload's
/// side classifies a wait: `.host` is the host's, `.flow` the engine's to handle. Which wait is
/// an instance's own is a separate check, by the registration the engine filed
/// (`FlowRecord.waitSerial`): a host can file a flow payload it was handed (a released wait's,
/// the hook's) again, and that wait is a flow's by its side and no instance's own.
package struct FlowWait<HostWait: Sendable>: Sendable {
    enum Side: Sendable {
        case flow(FlowInstanceID)
        case host(HostWait)
    }

    let side: Side

    /// A wait of the host's own, holding `payload`.
    package static func host(_ payload: HostWait) -> Self { .init(side: .host(payload)) }
    /// A flow's wait: the engine's to build.
    static func flow(_ instance: FlowInstanceID) -> Self { .init(side: .flow(instance)) }

    /// The host's payload, or nil for a flow's wait.
    package var host: HostWait? { if case .host(let payload) = side { payload } else { nil } }
    /// The instance whose wait this is, or nil for a wait of the host's own.
    package var flow: FlowInstanceID? { if case .flow(let instance) = side { instance } else { nil } }
}

extension FlowWait.Side: Equatable where HostWait: Equatable {}
extension FlowWait.Side: Hashable where HostWait: Hashable {}
extension FlowWait: Equatable where HostWait: Equatable {}
extension FlowWait: Hashable where HostWait: Hashable {}

/// The frame of a host with nothing to lend a link's body (plan §7.5).
package struct FlowNoFrame: Sendable {
    package init() {}
}

/// A machine that hosts flows. Its barrier payload is `FlowWait<HostWait>`: it may have barrier
/// waits of its own next to the flows' (`.host`, with `HostWait` its own payload type; `Never`
/// for a host with none). The engine takes and ends only the flows' waits, on a shared key too,
/// and the host releases and answers its own. Two rules for a host with waits of its own, each
/// with a guard:
/// - On a key a flow may wait on, the host releases with `flowHostRelease(where:_:)`, never
///   `Turn.release(where:)`, which takes every waiter on the key and would leave a flow's
///   instance parked on nothing.
/// - Its `handleWaitEnded` asks the engine first and handles only what isn't a flow's:
///   `if flowWaitEnded(ended, why, &turn) { return }`, then its own waiter.
///
/// A host that breaks either leaves an instance on record as parked with no waiter. A debug
/// build finds it at the next engine step and ends the instance with `FlowError.waitLost`
/// (counted in `flows.lostWaits`), so the mistake shows as a failed call, not a hung one.
package protocol FlowHost: TurnMachine where BarrierPayload == FlowWait<HostWait> {
    /// What the host's own barrier waits hold; `Never` when every wait is a flow's.
    associatedtype HostWait: Sendable = Never
    /// #1736 §5.4: the conversation reply token `command` carries, when it is a reply the host
    /// posts through its `ReplyCreditTable`. Default: nil (a host that replies to no one).
    static func flowReplyToken(of command: Owed) -> UInt64?
    /// #1736 §5.4 tier 1: the owed terminal reply for `token`, which the engine owes when a
    /// callerless instance carrying the token ends with no reply committed. Default: nil.
    static func flowTerminalReply(token: UInt64, end: ConversationEnd) -> Owed?
    /// #1746 §6.2: the owed answer for `token`, its instance's own outcome: a value, or a
    /// refusal or failure with its reason. Default: nil (the terminal reply stands in).
    static func flowConversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> Owed?
    /// What a worker's value act gets from the host's actor (`FlowFenceHost.Access`, D64): a
    /// non-`Sendable` value with the operations the host allows a worker. `Never` for a host
    /// whose workers only use the plain act.
    associatedtype FlowAccess = Never
    /// What a link's body runs in besides the model (plan §7.5): the host's frame, passed
    /// `inout` to every engine entry that can run a link and on to the link's closures
    /// (`borrowing` before the decision, `inout` to `apply`). `FlowNoFrame` for a host with
    /// nothing to lend; such a host keeps the frameless spelling of every entry and link.
    associatedtype Frame = FlowNoFrame
    var flows: FlowTable<Self> { get set }
    /// The host's flows. The engine calls this several times in a step, so it returns
    /// definitions built once and kept in the behavior; a host that builds its chains here
    /// rebuilds their closures and arrays on every call.
    static func flowDefinitions(_ behavior: Behavior) -> [FlowDefinition<Self>]
    static func flowKey(_ instance: FlowInstanceID) -> Key
    /// The input that resumes `instance` after its wait's release; the host forwards it to
    /// `flowResume`.
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input
    /// The input of `instance`'s timer armed for `at`; the host forwards both to `flowTimer`.
    /// The input carries the instant, so the engine tells its timer by identity, with no clock
    /// read, and refuses a stale one.
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input
    /// The effect that runs a filed request (`FlowCall`): its worker calls the actor's
    /// `flowRun(_:_:behavior:)` and returns the result as the host's input for `flowResult`.
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect
    /// The engine event `input` carries, if any: the inverse of `flowResumeInput`,
    /// `flowTimerInput` and the input `flowEffect`'s worker returns (#1238). A host's `handle`
    /// passes such an input to `flowRoute`, and `handleLateResult` to `flowRouteLate`; an input a
    /// builder maps to something else (`.end`, `.noop`) is the host's own and maps to nil.
    static func flowEvent(of input: Input) -> FlowEvent?
    static func flowReply(_ value: any FlowValue) -> Reply
    /// The drain predicate (seam check 2). It takes the behavior, as `flowCallerFlag` and
    /// `flowFinalCheck` do: a host's drain state may live outside its plain-data model (the
    /// keeper's shared drain flag).
    func flowIsDraining(_ behavior: Behavior) -> Bool
    /// An `.ignoresCancel` caller's set-once flag, written outside the core.
    func flowCallerFlag(_ caller: InputID, _ behavior: Behavior) -> Bool
    /// The final fail-stop check (§4.8, part 2): the land's failure, if it failed.
    func flowFinalCheck(_ behavior: Behavior) -> String?
    /// Called right before the final check in a step's commit (`finishStep`), with the step's
    /// turn: a host whose failure arrives as mail takes it here, so a post from another thread
    /// during the step still stops the commit (#1335 F5-0). Default: nothing.
    static func flowTakeBeforeFinalCheck(_ turn: inout Turn<Self>)
    /// Framework bookkeeping only (§4.8): releases what a link acquired (`acquires:`).
    mutating func flowReleaseAcquired(_ hold: String, of instance: FlowInstanceID, call: any FlowValue)
    /// Appends a `.inputTurn` link's result as the land's input `sequence`.
    mutating func flowAppendInputTurn(_ sequence: UInt64)
    /// Takes the appended inputs not yet taken by their turn: the end drops them (MF-4).
    mutating func flowTakePendingInputTurns() -> [UInt64]
    /// The definition `input` begins and the value it begins it with, or nil (#1266). The core's
    /// admission reads it (`admissionStamp`), so it is pure and model-only, as `inputPolicy` is.
    /// Default: nil, and no input is stamped.
    func flowBeginTarget(for input: Input) -> (definition: Int, value: any FlowValue)?
}

/// What one engine step asked for in part 1, done in part 3 (or settled).
package struct FlowStaging<M: FlowHost> {
    var replies: [(InputID, Result<M.Reply, any Error>)] = []
    /// The commit's replies a `repliesThroughHost` definition hands to its host: returned by
    /// the entry on a commit, dropped by a settlement (plan §7.5, rev 0.5.17).
    var handoffs: [FlowHandoff] = []
    /// Set by the five frame-taking entries, which return `handoffs`. Any other entry's exits
    /// reply as before, so no handoff is staged where nothing would return it.
    var returnsHandoffs = false
    /// The instances whose decision refused in the commit's step (`refuse`): the refusals
    /// `exit` may hand off.
    var commitStepRefusals: Set<FlowInstanceID> = []
    var begun: [FlowInstanceID] = []
    /// The teardown this step began (F5-core): its record is in no table until the commit.
    var teardown: FlowInstanceID?
    var writes: [FlowInstanceID: FlowRecord<M>] = [:]
    /// The instances this step ended, in order, each with its record: written by `remove`
    /// alone.
    private(set) var removed: [(FlowInstanceID, FlowRecord<M>)] = []
    /// The instances in `removed`, once there are two: a step that ends one instance (a begin
    /// that finishes, a result, a timer, a wake) allocates no set, and the end's walk, which
    /// ends every instance, doesn't scan the array once per exit.
    private var removedIDs: Set<FlowInstanceID> = []

    /// Stages `id`'s end with `record`: the one writer of `removed` and its set.
    mutating func remove(_ id: FlowInstanceID, _ record: FlowRecord<M>) {
        if removed.count == 1 { removedIDs.insert(removed[0].0) }
        if !removed.isEmpty { removedIDs.insert(id) }
        removed.append((id, record))
    }

    /// Every instance this step touched (F5-core): what it began, wrote, ended, filed or
    /// consumed. A release's taken waits are registrations, not instances, and a reply names a
    /// caller; neither is here, so rule (a)'s assert guards a host's mistake, not every path.
    var touched: Set<FlowInstanceID> {
        var ids = Set(begun)
        ids.formUnion(writes.keys)
        ids.formUnion(removed.map(\.0))
        ids.formUnion(requests.map(\.0))
        ids.formUnion(abandoned.map(\.0))
        ids.formUnion(retires.map(\.0))
        ids.formUnion(timerClears)
        ids.formUnion(waits.map(\.0))
        ids.formUnion(rewaits)
        ids.formUnion(timers.map(\.0))
        ids.formUnion(consumedTimers)
        ids.formUnion(claims.map(\.1))
        ids.formUnion(provisionalAcquires.map(\.0))
        ids.formUnion(inputTurns.map(\.1))
        ids.formUnion(consumedRequests.map(\.1))
        ids.formUnion(consumedInputTurns.map(\.1))
        ids.formUnion(consumedResumes)
        ids.formUnion(consumedWaits)
        ids.formUnion(droppedInputTurns)
        ids.formUnion(commitStepRefusals)
        if let teardown { ids.insert(teardown) }
        return ids
    }

    /// How many instances the set holds: none until the step's second exit.
    var removedIndexCount: Int { removedIDs.count }

    /// Whether this step has ended `id` (an exit's own guard, the lost-wait check).
    func hasRemoved(_ id: FlowInstanceID) -> Bool {
        removed.count > 1 ? removedIDs.contains(id) : removed.first?.0 == id
    }
    var requests: [(FlowInstanceID, Int, FlowCall, Duration?)] = []
    /// #1637 E1: requests an exit abandons (a step link's `abandons`). Each is filed by the
    /// commit while its instance's key is still live, retired at once (its late result routes
    /// as late, not unmatched), and only then does the key end and the record drop: P20's
    /// Turn order. Never kept in the record.
    var abandoned: [(FlowInstanceID, Int, FlowCall, Duration?)] = []
    /// #1637: requests a step round retired while its instance lives on (a new request, `.idle`,
    /// `.wait`, `.open`): cancelled at the commit, before the step's own filings.
    var retires: [(FlowInstanceID, RequestID)] = []
    /// #1637: instances whose timer a step round disarmed.
    var timerClears: [FlowInstanceID] = []
    /// #1637: the host effects this step's rounds owe, committed with it.
    var owes: [M.Owed] = []
    /// #1679: the core keys this step's commits end, ended with its owes (`Turn.end`).
    var endingKeys: [M.Key] = []
    /// #1736 §5.4 tier 1: the callerless instances with an unspent reply token this step ended,
    /// each with why. The commit owes a terminal reply for each whose token its owes don't reply to.
    var terminalReplies: [(token: UInt64, end: ConversationEnd)] = []
    /// #1746 §6.2: the callerless instances this step ended with an outcome of their own, each
    /// owing that outcome as its token's answer. The commit owes each whose token its owes don't
    /// reply to.
    var conversationAnswers: [(token: UInt64, owed: M.Owed)] = []
    /// #1637 D2: each touched instance's caller as it stood when the step first touched it (the
    /// begin's caller for a begun one). A settled step answers these, whatever a dropped round
    /// staged.
    var callersAtStart: [FlowInstanceID: InputID] = [:]
    /// A gate's wait: its budget, and the limit part 1 computed (nil: computed at the commit).
    var waits: [(FlowInstanceID, InputID, M.BarrierKey, Duration?, WaitLimit?)] = []
    var rewaits: [FlowInstanceID] = []
    /// Timers part 1 asked for, armed at the commit (their instants are from part 1's sample).
    var timers: [(FlowInstanceID, TurnInstant)] = []
    var consumedTimers: [FlowInstanceID] = []
    var claims: [(FlowScope, FlowInstanceID)] = []
    /// With the begin's value, for the forward (#1266): an exit in the begin's step has no record yet.
    var provisionalAcquires: [(FlowInstanceID, String, call: any FlowValue)] = []
    var inputTurns: [(UInt64, FlowInstanceID)] = []
    /// Events this step consumed, for a settlement: a request's result, an input turn.
    var consumedRequests: [(RequestID, FlowInstanceID)] = []
    var consumedInputTurns: [(UInt64, FlowInstanceID)] = []
    var consumedResumes: [FlowInstanceID] = []
    var consumedWaits: [FlowInstanceID] = []
    /// Inputs dropped before their turn in this step: a settlement ends their instances here.
    var droppedInputTurns: [FlowInstanceID] = []
    /// The registrations part 1 picked, taken in part 3 by their IDs alone (D47): the walk's
    /// are every instance's own wait, a wake's the ones on its key, a release's the ones its
    /// predicate matched.
    var takes: [BarrierRegistrationID] = []
    /// A release's step: each wait its commit takes queues its instance's resume.
    var isRelease = false
    /// The exit-log lines of this step's exits (debug builds), appended at the commit: an exit
    /// that a settlement drops leaves no line.
    var exitLog: [String] = []
    var isEndStep = false
}

/// The engine's string witnesses (`FlowTable`, debug builds only).
enum FlowWitness {
    case exitLog, acquiresReleased, retiredBy, waitLimits
}

/// One run of the seam checks, as the debug seam witness records it (plan §6): which instance,
/// at which link, how its step came, and what the checks answered. Framework values only: no
/// key, payload or value of the host's.
package struct FlowSeamPassage: Sendable, Hashable {
    /// How the step that ran the seam came.
    package enum Entry: Sendable, Hashable {
        /// A queued resume (a gate's release).
        case resume
        /// The instance's timer.
        case timer
        /// A request's result.
        case result
        /// A land input turn taking an appended result.
        case inputTurn
        /// An `.ignoresCancel` caller's wake.
        case wake
        /// A request's abandonment (its deadline).
        case abandonment
        /// A gate's wait that timed out, in its hook's step or at the resume that found it. The
        /// checks are handed the timeout at both, so a timeout nothing overrides is `.failure`.
        case waitExpired
        /// #1637 PR 1b: a signal run now at a step link, or a later queued signal of a step's sequence.
        case signal
        /// #1637 PR 1b: a step's own wake after the queued signals of its sequence ran.
        case ownWakeAfterSignals
    }

    /// What the seam checks answered. A failure carries no error: the witness holds no value.
    package enum Verdict: Sendable, Hashable {
        case pass, drain, superseded, cancelled, failure
    }

    package let instance: FlowInstanceID
    package let link: Int
    package let entry: Entry
    package let verdict: Verdict
}

enum FlowExitKind {
    case drain, superseded, cancelled
    case failure(any Error)
    case done
    /// The framework's own answer: no exit body runs.
    case framework(any Error)

    /// The engine's own exit, with no exit body: the flow has no outcome of its own to answer.
    var isFramework: Bool { if case .framework = self { true } else { false } }

    var label: String {
        switch self {
        case .drain: "drain"
        case .superseded: "superseded"
        case .cancelled: "cancelled"
        case .failure(let error): "failure(\(error))"
        case .done: "done"
        case .framework(let error): "framework(\(error))"
        }
    }
}

// MARK: - Entry points: each is one engine step in three parts (§4.8)

extension FlowHost {
    package func flowBeginTarget(for input: Input) -> (definition: Int, value: any FlowValue)? { nil }

    package static func flowReplyToken(of command: Owed) -> UInt64? { nil }

    package static func flowTerminalReply(token: UInt64, end: ConversationEnd) -> Owed? { nil }

    package static func flowConversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> Owed? { nil }

    /// #1736: the reply tokens `owes` carries; empty for a host without conversations.
    static func flowReplyTokens(_ owes: [Owed]) -> Set<UInt64> {
        owes.isEmpty ? [] : Set(owes.compactMap(flowReplyToken(of:)))
    }

    package static func flowTakeBeforeFinalCheck(_ turn: inout Turn<Self>) {}

    /// A flow host's admission stamp (#1266): the generation of the fenced definition `input`
    /// begins, read when the core admits it. The begin compares it with the value in its own
    /// step, so a begin admitted before a bump ends at its begin even when it steps after it
    /// (it was parked, or the bump was a control input that stepped first).
    package func admissionStamp(for input: Input, _ behavior: Behavior) -> AdmissionStamp? {
        guard let target = flowBeginTarget(for: input) else { return nil }
        let definitions = Self.flowDefinitions(behavior)
        guard definitions.indices.contains(target.definition),
              let source = definitions[target.definition].generation else { return nil }
        // The begin's value check first: a value of another type gets no stamp, and its begin
        // answers the mismatch (a typed source would trap on the cast).
        if definitions[target.definition].call?.mismatch(target.value, link: 0) != nil { return nil }
        FlowTripwire.userCode("a flow's generation source")
        return source(self, target.value).map { AdmissionStamp(tag: target.definition, value: $0) }
    }

    #if DEBUG
    /// Whether `rule` is on: always in a release build (`FlowRules`).
    func rule(_ rule: FlowRules) -> Bool { flows.rules.contains(rule) }
    /// Whether the mutation run turned `mutation` on: never in a release build.
    func mutant(_ mutation: FlowMutations) -> Bool { flows.mutations.contains(mutation) }
    #else
    @inline(__always) func rule(_: FlowRules) -> Bool { true }
    @inline(__always) func mutant(_: FlowMutations) -> Bool { false }
    #endif

    /// Appends `text` to the string witness `kind`, in debug builds only: a release build never
    /// formats it.
    @inline(__always) mutating func witness(_ kind: FlowWitness, _ text: @autoclosure () -> String) {
        #if DEBUG
        flows.noteWitness(kind, text())
        #endif
    }

    /// The registration of `record`'s own wait, if it is still registered: its caller's entry
    /// carries the serial the record kept when the engine filed it (D47). Every take the
    /// engine makes picks by it (D36), and the hook and the lost-wait check match on the same
    /// two numbers, so every site agrees (D45) and none compares a key or reads a payload to
    /// decide the owner. A host can't build a flow's payload, but it is handed them (a released
    /// wait's, the hook's) and could wait one again, for the same caller or another, on the same
    /// key or another: that is another registration, so it stays registered through every take,
    /// and the hook's guard ends it.
    func ownWait(_ record: FlowRecord<Self>, _ turn: inout Turn<Self>) -> BarrierRegistrationID? {
        guard let caller = record.waiter, let serial = record.waitSerial,
              turn.core.rt.barrierWaiters[caller]?.serial == serial else { return nil }
        return BarrierRegistrationID(caller: caller, serial: serial)
    }

    /// MF-3: an instance a failed check left waiting for the land's end takes no other event.
    func waitsForEnd(_ record: FlowRecord<Self>) -> Bool {
        record.awaitingEnd && rule(.settleClearsEvents)
    }

    /// Rev 0.3.5 MF-1 (fail-stop): a failure is recorded, so this ordinary entry settles its
    /// event and runs no link. `resume`: the entry is a queued resume (the mutant checks only those).
    /// The teardown's own events aren't halted (F5-core): its steps run on a failed land.
    func halted(resume: Bool, _ record: FlowRecord<Self>) -> Bool {
        !record.isTeardown && halted(resume: resume)
    }

    func halted(resume: Bool) -> Bool {
        guard rule(.failStop), flows.landFailure != nil else { return false }
        return resume || !mutant(.failStopResumesOnly)
    }

    /// Reads the host's check and records a failure it finds (#1263 r2, MF3). A land can fail
    /// outside an entry's final check (the keeper's own `failLand`, a transport's post), and
    /// `flows.landFailure` stays nil until an entry reads it. An exit body and the end's walk
    /// call this first, so no exit callback (host code that a settlement can't undo) runs on a
    /// failed land. Read only while nothing is recorded: a recorded failure is the first cause.
    mutating func noteHostFailure(_ behavior: Behavior) {
        guard rule(.failStop), flows.landFailure == nil, let failure = flowFinalCheck(behavior) else { return }
        recordFailure(failure)
    }

    /// The instance's generation compare (#1266): nil while it's current, or unfenced, or past its
    /// commit link (rule 6: a decided flow's links run under the generation its commit saw).
    /// `pastCommitToo`: an act's compare, which an act makes at any link, since it writes.
    func staleGeneration(_ record: FlowRecord<Self>, _ behavior: Behavior, pastCommitToo: Bool = false) -> FlowError? {
        guard let began = record.beganUnder else { return nil }
        let definition = Self.flowDefinitions(behavior)[record.definition]
        guard let source = definition.generation else { return nil }
        if !pastCommitToo, isPastCommit(record, definition) { return nil }
        FlowTripwire.userCode("a flow's generation source")
        let current = source(self, record.call)
        return current == began ? nil : .generationEnded(began: began, current: current)
    }

    /// Whether `record` is past its flow's commit link (rule 6): from there a compare or an end
    /// before the commit no longer stops its effects. One test for the generation compare, the
    /// caller's cancel and `flowEnd(where:skippingCommitted:)`.
    func isPastCommit(_ record: FlowRecord<Self>, _ definition: FlowDefinition<Self>) -> Bool {
        if let commit = definition.commitLink, record.link > commit { return true }
        return false
    }

    /// Whether `instance` is still in the table: a begin that ended its instance at once leaves
    /// none (#1266).
    package func flowIsLive(_ instance: FlowInstanceID) -> Bool { flows.records[instance] != nil }

    /// The failed land's framework answer; `exit` stamps the record's link into it.
    var landFailedExit: FlowExitKind { .framework(FlowError.landFailed(flows.landFailure ?? "", at: nil)) }

    /// Records the land's failure once: a later check that reads another reason doesn't replace
    /// the first.
    mutating func recordFailure(_ failure: String) {
        if flows.landFailure == nil { flows.landFailure = failure }
    }

    /// Begins `definition` for `caller` (nil: a trigger) with `value`, in the host's step. The erased
    /// entry: a typed flow is begun through its `FlowStart`. A value of another type than the
    /// definition's `call` ends the instance here with `FlowError.mismatch`.
    @discardableResult
    package mutating func flowBegin(_ definition: Int, caller: InputID?, value: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        beginInstance(definition, caller: caller, value: value, teardown: false, &frame, &turn)
    }

    /// Begins the host's teardown (F5-core): `definition` must be the host's one `.teardown()`
    /// flow, and no teardown instance may be live. It has no caller, so only the host begins it.
    /// Unlike `flowBegin`, a recorded land failure doesn't halt it: on a failed land it begins
    /// and its steps commit.
    @discardableResult
    package mutating func flowBeginTeardown(_ definition: Int, value: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        let definitions = Self.flowDefinitions(turn.behavior)
        precondition(definitions.indices.contains(definition) && definitions[definition].isTeardown,
                     "#954 flow engine: flowBeginTeardown(\(definition)) names no teardown flow")
        precondition(definitions.lazy.filter(\.isTeardown).count == 1,
                     "#954 flow engine: a host declares at most one teardown flow")
        precondition(!flows.records.values.contains { $0.isTeardown },
                     "#954 flow engine: a teardown began while another is live")
        return beginInstance(definition, caller: nil, value: value, teardown: true, &frame, &turn)
    }

    fileprivate mutating func beginInstance(_ definition: Int, caller: InputID?, value: any FlowValue, teardown: Bool,
                                        replyToken: UInt64? = nil,
                                        _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        flows.nextInstance += 1
        let id = FlowInstanceID(raw: flows.nextInstance)
        // `fatalError`, not `precondition`: its message prints in release builds too.
        if caller != nil, replyToken != nil { fatalError("#1746 flow engine: an instance answers a caller or a conversation, not both") }
        var record = FlowRecord<Self>(definition: definition, link: 0, value: value, call: value)
        if let caller {
            record.answers = .caller(caller)
        } else if let replyToken {
            record.answers = .conversation(token: replyToken)
            // #1746 §6.2: minted at the begin, as a caller's ID is its arrival, so the barrier's
            // order is the instances' begin order.
            if !mutant(.tokenWaitNotMinted) {
                turn.core.nextInput &+= 1
                record.tokenWaiter = InputID(raw: turn.core.nextInput)
            }
        }
        staging.begun.append(id)
        if let caller { staging.callersAtStart[id] = caller }
        // The input's own begin is the step's first begin of the stamped definition: it takes the
        // core's admission stamp here, once, on every path (an exit below included). A later begin
        // of that definition in the same step reads the source then.
        let admitted = turn.admission?.tag == definition ? turn.admission : nil
        if admitted != nil { turn.admission = nil }
        if teardown {
            // The teardown's begin: no other instance is touched in its step (F5-core, rule a).
            record.isTeardown = true
            staging.teardown = id
        }
        if !teardown, halted(resume: false) {
            exit(record, id, landFailedExit, &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs, begun: id)
        }
        // An ended core (a control input steps after `endAll`): no link runs, so no user code
        // sees the ended land and no model write is made; the framework answers `landClosed`.
        if turn.core.rt.ended, !mutant(.beginRunsAfterEnd) {
            exit(record, id, .framework(FlowError.landClosed(at: record.place)), &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs, begun: id)
        }
        // The value is the host's, paired with the definition by an index: checked before any
        // link reads it.
        let declared = Self.flowDefinitions(turn.behavior)[definition]
        // A teardown is begun only through `flowBeginTeardown`: `flowBegin` would halt it on a failed land
        // and skip the one-instance check. Read here, after the halted and ended exits, which read
        // no definition (D48), so a begin on a failed or ended land answers before this trap.
        // `fatalError`, not `precondition`: its message prints in release builds too.
        if !teardown, declared.isTeardown {
            fatalError("#954 flow engine: flowBegin(\(definition)) names the teardown flow; begin it with flowBeginTeardown")
        }
        record.passesDrainSeams = declared.passesDrainSeams
        var wrong: FlowError? = declared.call?.mismatch(value, link: 0)
        // The origin, next to the value: a caller's flow needs somebody to answer before link 0
        // runs, its caller or a conversation (#1746 §6.2: one flow has both entrances, the call
        // and the mail), and a trigger's flow has no caller.
        if wrong == nil, let hasCaller = declared.hasCaller {
            if hasCaller, record.answers == .nobody || (caller == nil && mutant(.callerFlowRefusesConversation)) {
                wrong = .noCaller(link: 0)
            } else if !hasCaller, caller != nil {
                wrong = .callerOfATrigger
            }
        }
        // #1746 §6.2 (Review, option (b)): a step answers and waits only for a caller, so a
        // conversation doesn't begin a definition that has one. The keeper's join and leave
        // flows have none (gates, requests and commits).
        if wrong == nil, caller == nil, replyToken != nil, !mutant(.conversationRunsSteps),
           let link = declared.links.firstIndex(where: { if case .step = $0 { true } else { false } }) {
            wrong = .conversationThroughStep(link: link)
        }
        if wrong == nil, let refusal = declared.buildRefusal(stepAfterCommit: !mutant(.stepAfterCommitHostOnly)) {
            wrong = .refusedDefinition(refusal)
        }
        if let wrong {
            flows.mismatches += 1
            exit(record, id, .framework(wrong), &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs, begun: id)
        }
        // #1637 PR 1b: the instance's signal group, evaluated once, from the checked value.
        if let group = declared.signalGroup {
            FlowTripwire.userCode("a flow's signal group")
            record.signalGroup = group(value)
        }
        // The stamp (#1266): the host's generation now, in the begin's step, from the call. An
        // input the core stamped at its admission for this definition compares that stamp first:
        // admitted under another generation, it ends here, before link 0.
        if let source = declared.generation {
            FlowTripwire.userCode("a flow's generation source")
            let now = source(self, value)
            if let admitted, admitted.value != now {
                exit(record, id, .framework(FlowError.generationEnded(began: admitted.value, current: now)), &staging, &turn)
                finishStep(&staging, &turn)
                return FlowEntryResult(handoffs: staging.handoffs, begun: id)
            }
            record.beganUnder = now
        }
        // Link 0 makes the flow's first effect, so it is a seam: the drain, then the caller's
        // cancel, in §4.2's order, after a halted or ended land (above). The drain is read for a
        // flow that refuses during one (#1208): by default a trigger, which no host intake
        // check saw; a caller's flow is the host's intake check's to refuse, as before.
        if declared.refusesDuringDrain ?? (caller == nil), flowIsDraining(turn.behavior), !mutant(.beginIgnoresDrain) {
            exit(record, id, .drain, &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs, begun: id)
        }
        // A caller cancelled before its flow begins reaches no link (§4.2 check 4, #1181).
        if callerCancelled(record, &turn), !mutant(.beginIgnoresCancel) {
            exit(record, id, .cancelled, &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs, begun: id)
        }
        if !rule(.stageUntilCommit) {
            // Rev 0.3.3: the key starts now, so part 1 can file at once.
            turn.start(Self.flowKey(id))
            record.generation = turn.generation(of: Self.flowKey(id))
        }
        advance(&record, id, &frame, &staging, &turn)
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs, begun: id)
    }

    /// The host's release of barrier keys: each released flow wait's instance resumes in a later
    /// step (§4.8: what a commit wakes runs in a later step). MF-3: the release is a commit too,
    /// so it is an engine step like the others (#1157): part 1 runs `matches` over the
    /// instances' own waits and stages the registrations it picked, the final check runs, and
    /// the commit takes them by ID and queues the resumes. A failed check releases nothing (the
    /// end takes the waits). A release that matches nothing is still a step: its final check
    /// runs, and a debug build's lost-wait check with it.
    package mutating func flowRelease(where matches: (BarrierKey) -> Bool, _ turn: inout Turn<Self>) {
        // Fail-stop: a recorded failure releases nothing, whatever the check reads now. The
        // teardown parks on no key: it has no caller (`parkAtGate`), so nothing here is its.
        if rule(.failStop), flows.landFailure != nil, !mutant(.releaseTrustsCheck) { return }
        var staging = FlowStaging<Self>()
        staging.isRelease = true
        // The host's code may run here, so the key counts left for later are applied here too.
        turn.core.rt.settleBarrierCounts()
        // Only the flows' own waits: a host's waiter on those keys stays registered. The
        // records are walked, not the core's table, and `matches` runs once per parked instance.
        // With nobody waiting there is nothing to pick; the release is still a step.
        if !turn.core.rt.barrierWaiters.isEmpty {
            for record in flows.records.values {
                guard let key = record.waitKey, let own = ownWait(record, &turn), matches(key) else { continue }
                staging.takes.append(own)
            }
        }
        // Oldest caller first, as the core's release orders them.
        staging.takes.sort { $0.caller.raw < $1.caller.raw }
        finishStep(&staging, &turn)
    }

    /// The host's release of its own waiters on the keys that match: the `.host` waiters there,
    /// for the host to answer or continue. A `.flow` waiter stays registered, whatever its
    /// instance.
    package mutating func flowHostRelease(where matches: (BarrierKey) -> Bool, _ turn: inout Turn<Self>) -> [ReleasedWait<Self>] {
        turn.release(matching: { _, key, payload in
            payload.flow == nil && matches(key)
        })
    }

    /// A queued resume: the seam, then the gate runs again. A resume input the engine didn't
    /// queue (the record has no resume pending) is ignored.
    @discardableResult
    package mutating func flowResume(_ id: FlowInstanceID, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        guard var record = flows.records[id], !waitsForEnd(record), record.resumeQueued else { return FlowEntryResult() }
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        record.resumeQueued = false
        staging.consumedResumes.append(id)
        wakeStep(&record, id, byTimer: false, &frame, &staging, &turn)
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs)
    }

    /// The instance's timer armed for `at`: the seam, then the link after an `.after` link, or
    /// the gate again. The core stepped the input because the timer was due, so no clock is read
    /// here. The instant tells this much: an input for another instant, or one with no timer
    /// armed, is refused (ignored and counted). Two arms for the same instant (a gate's
    /// `.after(.zero)` twice on a clock at rest) can't be told apart by it; that each arm's input
    /// is delivered once is the core's.
    @discardableResult
    package mutating func flowTimer(_ id: FlowInstanceID, at: TurnInstant, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        guard var record = flows.records[id], record.timerAt == at else {
            flows.staleTimers += 1
            return FlowEntryResult()
        }
        guard !waitsForEnd(record) else { return FlowEntryResult() }
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        record.timerAt = nil
        staging.consumedTimers.append(id)
        wakeStep(&record, id, byTimer: true, &frame, &staging, &turn)
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs)
    }

    /// Part 1 of a resume's or a timer's step: the seam, then the links.
    mutating func wakeStep(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, byTimer: Bool,
                           _ frame: inout Frame, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        if halted(resume: true, record) {
            exit(record, id, landFailedExit, &staging, &turn)
        } else if let failed = record.waitFailed {
            record.waitFailed = nil
            exit(record, id, waitFailureExit(record, id, failed, &turn), &staging, &turn)
        } else if let kind = seamExit(record, id, byTimer ? .timer : .resume, failure: nil, &turn) {
            exit(record, id, kind, &staging, &turn)
        } else if byTimer, case .after = Self.flowDefinitions(turn.behavior)[record.definition].links[record.link] {
            // An `.after` link's timer hands its value on. The wake was that link's: the next
            // link, a gate included, runs for the first time.
            record.link += 1
            advance(&record, id, wake: .first, &frame, &staging, &turn)
        } else {
            // The gate the instance is parked in runs again, told why.
            advance(&record, id, wake: byTimer ? .timer : .released, &frame, &staging, &turn)
        }
    }

    /// #1637 PR 1b: a signal to `id`, in the host's step (plan §3.2). The erased entry: a typed
    /// signal flow is signalled through its `FlowSignalStart`. Refused and counted
    /// (`signalsRefused`), before anything is delivered or queued, when the instance's
    /// definition takes no signals or `signal` isn't its type. At a step link with nothing
    /// queued the step's `onSignal` runs now; anywhere else the signal is queued behind the
    /// others (never a run's own wake), and one more than the definition's `signalBound` ends the
    /// instance with `FlowError.signalBound`. An instance that is gone reaches nobody.
    @discardableResult
    package mutating func flowSignal(_ id: FlowInstanceID, _ signal: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flowSignal([id], signal, definition: nil, &frame, &turn)
    }

    /// #1637 PR 1b: a signal to every live instance of `definition` in `group`, in instance
    /// order, in one step. The definition is named by its index, never its name: two definitions
    /// that group by the same string don't share a namespace.
    /// An empty group reaches nobody and counts nothing. An index outside the host's
    /// definitions is refused and counted.
    @discardableResult
    package mutating func flowSignal(definition: Int, group: String, _ signal: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        // Fail-stop and an ended core first: they read no definition (D48).
        if rule(.failStop), flows.landFailure != nil { return FlowEntryResult() }
        if turn.core.rt.ended { return FlowEntryResult() }
        guard Self.flowDefinitions(turn.behavior).indices.contains(definition) else {
            flows.signalsRefused += 1
            return FlowEntryResult()
        }
        return flowSignal(flowInstances(definition: definition, group: group, turn.behavior), signal, definition: definition, &frame, &turn)
    }

    /// #1637 PR 1b: the live instances of `definition` in `group`, in instance order. The host
    /// reads each one's facts from its model.
    package func flowInstances(definition: Int, group: String, _ behavior: Behavior) -> [FlowInstanceID] {
        let definitions = Self.flowDefinitions(behavior)
        guard definitions.indices.contains(definition) else { return [] }
        let name = definitions[definition].name
        return flows.records.filter { id, record in
            guard record.signalGroup == group else { return false }
            if mutant(.groupKeyedByName) { return Self.flowDefinitions(behavior)[record.definition].name == name }
            return record.definition == definition
        }.keys.sorted()
    }

    /// The signal entries' one body: `ids` in instance order, each refused, run now or queued,
    /// all in one step. `definition`: the definition every instance must be of (a typed start's
    /// or a group's), checked with the others before anything is delivered.
    mutating func flowSignal(_ ids: [FlowInstanceID], _ signal: any FlowValue, definition expected: Int?,
                             _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        #if DEBUG
        // A link body signalling another instance would re-enter the engine inside a step.
        if turn.core.rt.flowDeciding { flowDecidingTrap("signalling a flow") }
        #endif
        // Fail-stop and an ended core: the end's walk owns every instance; nothing is delivered.
        if rule(.failStop), flows.landFailure != nil { return FlowEntryResult() }
        if turn.core.rt.ended { return FlowEntryResult() }
        let definitions = Self.flowDefinitions(turn.behavior)
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        var signalled: [FlowInstanceID] = []
        for id in ids.sorted() {
            guard var record = flows.records[id], !waitsForEnd(record) else { continue }
            let definition = definitions[record.definition]
            let refused = (expected.map { $0 != record.definition } ?? false)
                || definition.signal == nil || definition.signal?.mismatch(signal, link: record.link) != nil
            if refused, !mutant(.refusalAfterEnqueue) {
                flows.signalsRefused += 1
                continue
            }
            let atStep = if case .step = definition.links[record.link] { true } else { false }
            let runsNow = atStep && record.waitKey == nil && !record.resumeQueued && record.inputTurn == nil
                && (record.signals.isEmpty || mutant(.signalRunsAsOwnWake))
            if !runsNow {
                let bound = definition.signalBound + (mutant(.signalBoundOffByOne) ? 1 : 0)
                if record.signals.count >= bound {
                    // An instance parked at a gate's wait: its own wait is taken with its end, as
                    // every exit outside the wait's own wake takes it.
                    if let own = ownWait(record, &turn) { staging.takes.append(own) }
                    exit(record, id, .framework(FlowError.signalBound(link: record.link)), &staging, &turn)
                    continue
                }
                record.signals.append(signal)
                staging.writes[id] = record
                signalled.append(id)
                if refused { flows.signalsRefused += 1 }
                continue
            }
            if refused {
                flows.signalsRefused += 1
                continue
            }
            // A signal run is a wake: its seams, as a resume's or a timer's.
            if let kind = seamExit(record, id, .signal, failure: nil, &turn) {
                exit(record, id, kind, &staging, &turn)
                continue
            }
            guard case .step(_, let maxRuns, _, _, _, let body) = definition.links[record.link] else { continue }
            record.runs += 1
            if let maxRuns, record.runs > maxRuns {
                exit(record, id, .failure(FlowError.gateBound(link: record.link)), &staging, &turn)
                continue
            }
            let outcome = runStepRound(&record, id, .signal(signal), body, &frame, &staging, &turn)
            if outcome != .refused { signalled.append(id) }
            if outcome == .opened {
                advance(&record, id, wake: .first, &frame, &staging, &turn)
            }
        }
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs, signalled: signalled)
    }

    /// An `.ignoresCancel` caller's wake, sent after its flag was set (§4.5).
    package mutating func flowCallerWake(_ caller: InputID, _ turn: inout Turn<Self>) {
        // Fail-stop: after a recorded failure the end's walk takes every wait; a wake releases
        // nothing, as `flowRelease`.
        if rule(.failStop), flows.landFailure != nil, !mutant(.wakeIgnoresFailure) { return }
        guard flowCallerFlag(caller, turn.behavior),
              let found = flows.records.first(where: { $0.value.caller == caller && $0.value.waitKey != nil }),
              let key = found.value.waitKey, !waitsForEnd(found.value) else { return }
        let (id, record) = (found.key, found.value)
        var staging = FlowStaging<Self>()
        // The wake releases the key's waits. Each instance whose caller has cancelled ends, the
        // woken one and every other one on the key (§4.5: "ends each one whose caller's flag is
        // set", #1200), each through its own seam checks; the others wait again
        // (the plan's `wakeCancelledCallers`, built as this wake), each with its own deadline (MF-2).
        // The cutoff (#1213): the flags are read here, before the woken instance's exit runs. A
        // host flag set by that exit's own code is the next wake's (the peer waits again, with
        // its deadline); a `.cancelsCall` cancel the core sees at the re-filing refuses it, and
        // the resume answers it through the seam checks (`waitFailureExit`).
        // Picked here, where the key's `==` may run: the instances whose own wait is on the key.
        // The key counts earlier commits left for later are applied here too, as at a gate and
        // at a release, so the list holds one step's changes at most.
        turn.core.rt.settleBarrierCounts()
        var others: [FlowInstanceID] = []
        var cancelledOthers: [FlowInstanceID] = []
        if let own = ownWait(record, &turn) { staging.takes.append(own) }
        for (other, parked) in flows.records where other != id && parked.waitKey == key {
            guard let own = ownWait(parked, &turn) else { continue }
            staging.takes.append(own)
            // The commit-aware cancel (§4.2 check 4): the flag, or the core's live record of a
            // `.cancelsCall` caller.
            // #1266: a peer whose generation moved isn't filed again either; its seam ends it.
            if staleGeneration(parked, turn.behavior) != nil
                || (rule(.wakeThroughSeam) && !mutant(.wakeRefilesCancelled) && callerCancelled(parked, &turn)) {
                cancelledOthers.append(other)
            } else {
                others.append(other)
            }
        }
        others.sort()
        cancelledOthers.sort()
        staging.rewaits = others
        // D27: the re-filings' expiry reads the batch's clock sample; it is taken here, before
        // the check, so the commit reads it cached.
        if rule(.deadlinesBeforeCheck), others.contains(where: { flows.records[$0]?.waitDeadline != nil }) { _ = turn.now }
        let kind: FlowExitKind
        if rule(.wakeThroughSeam), mutant(.wakeSkipsSuperseded) {
            kind = flowIsDraining(turn.behavior) ? .drain : .cancelled
        } else if rule(.wakeThroughSeam) {
            kind = seamExit(record, id, .wake, failure: nil, &turn) ?? .cancelled
        } else {
            kind = .cancelled
        }
        exit(record, id, kind, &staging, &turn)
        // The other cancelled callers' instances, in instance order: the same seam checks as
        // the woken one (drain, superseded, then `onCancelled`).
        for other in cancelledOthers {
            guard let parked = flows.records[other] else { continue }
            exit(parked, other, seamExit(parked, other, .wake, failure: nil, &turn) ?? .cancelled, &staging, &turn)
        }
        finishStep(&staging, &turn)
    }

    /// A `.prepare` link's result, in its completion's step.
    @discardableResult
    package mutating func flowResult(
        _ seam: FlowSeam, _ result: Result<any FlowValue, any Error>, _ frame: inout Frame, _ turn: inout Turn<Self>
    ) -> FlowEntryResult {
        flows.stepSettled = false
        guard var record = flows.records[seam.instance], record.generation == seam.generation,
              let request = record.inFlight, flows.inFlight[request] == seam, !waitsForEnd(record) else {
            flows.lateUnmatched += 1
            return FlowEntryResult()
        }
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        staging.consumedRequests.append((request, seam.instance))
        record.inFlight = nil
        // D48: the event is consumed first; a recorded failure then ends the step before the
        // host's definitions are read.
        if halted(resume: false, record) {
            exit(record, seam.instance, landFailedExit, &staging, &turn, at: FlowPlace(link: record.link, phase: .worker))
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs)
        }
        // #1266: the worker's act was refused for a moved generation (`flowRun`'s
        // `FlowStaleCompletion`, which only the engine makes): the framework's
        // answer at any link, before the definition's order, so no exit body sees it.
        if case .failure(let error) = result, let stale = error as? FlowStaleCompletion {
            exit(record, seam.instance, .framework(FlowError.generationEnded(began: stale.began, current: stale.current)), &staging, &turn)
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs)
        }
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        var failure: (any Error)? = if case .failure(let error) = result { error } else { nil }
        // #1637: a step link declared `failures: true` gets a failed request as its wake.
        var stepFailure: (any Error)?
        if let error = failure, case .step(_, _, _, true, _, _) = definition.links[record.link] {
            stepFailure = error
            failure = nil
        }
        if let kind = seamExit(record, seam.instance, .result, failure: failure, order: order(of: definition), &turn) {
            exit(record, seam.instance, kind, &staging, &turn)
        } else if let stepFailure {
            advance(&record, seam.instance, wake: .failure(stepFailure), &frame, &staging, &turn)
        } else if case .success(let value) = result, case .step = definition.links[record.link],
                  resolves(definition.links[record.link])?.mismatch(value, link: record.link) == nil {
            advance(&record, seam.instance, wake: .result(value), &frame, &staging, &turn)
        } else if case .success(let value) = result,
                  let error = resolves(definition.links[record.link])?.mismatch(value, link: record.link) {
            // The result is the host's worker's, erased on its way here: one of another type
            // than the link resolves ends the instance before the link's closure reads it, and
            // before a `.inputTurn` link's result would be appended as the land's input.
            flows.mismatches += 1
            exit(record, seam.instance, .framework(error), &staging, &turn)
        } else if case .success(let value) = result, case .gate = definition.links[record.link] {
            // A gate's request: the seam checks ran above; the gate runs again with the result.
            advance(&record, seam.instance, wake: .result(value), &frame, &staging, &turn)
        } else if case .success(let value) = result {
            guard case .prepare(_, _, let runsIn, _, _, let decision) = definition.links[record.link] else {
                preconditionFailure("#954 flow engine: a result for a link that files none")
            }
            switch runsIn {
            case .completion:
                if let refusal = decide(&record, seam.instance, value, decision, supersedes: nil, acquires: nil, &frame, &staging, &turn) {
                    refuse(record, seam.instance, refusal, &staging, &turn)
                } else {
                    record.link += 1
                    advance(&record, seam.instance, &frame, &staging, &turn)
                }
            case .inputTurn:
                // Delivered: appended as the land's input. A handler's cancel window ends here.
                record.value = value
                flows.nextInputTurn += 1
                staging.inputTurns.append((flows.nextInputTurn, seam.instance))
                staging.writes[seam.instance] = record
            }
        }
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs)
    }

    /// What `link`'s request resolves to, if the link declares it.
    func resolves(_ link: FlowLink<Self>) -> FlowTypeCheck? {
        switch link {
        case .gate(_, _, let resolves, _, _): resolves
        case .step(_, _, let resolves, _, _, _): resolves
        case .prepare(_, _, _, _, _, let decision): decision.input
        case .apply, .validate, .after: nil
        }
    }

    /// The land's input turn that takes an appended `.inputTurn` result.
    @discardableResult
    package mutating func flowInputTurn(_ sequence: UInt64, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        flows.stepSettled = false
        guard let id = flows.inputTurns[sequence] else {
            // Q-5b-2 = A: the walk ended its instance after the append; the result is dropped,
            // and a debug build counts it.
            #if DEBUG
            flows.unmatchedInputTurns += 1
            #endif
            return FlowEntryResult()
        }
        guard var record = flows.records[id], !waitsForEnd(record) else { return FlowEntryResult() }
        var staging = FlowStaging<Self>()
        staging.returnsHandoffs = true
        staging.consumedInputTurns.append((sequence, id))
        record.inputTurn = nil
        if halted(resume: false, record) {
            exit(record, id, landFailedExit, &staging, &turn, at: FlowPlace(link: record.link, phase: .pendingInputTurn))
            finishStep(&staging, &turn)
            return FlowEntryResult(handoffs: staging.handoffs)
        }
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        // Rev 0.3.4 MF-1: delivery ended a handler's cancel window, so its turn reads none; a
        // flow (the join) still reads it here, before its commit link (§4.2 item 4).
        let delivered = rule(.deliveryEndsCancel)
            && (definition.kind == .handler || mutant(.deliveryEndsCancelForFlows))
        if let kind = seamExit(record, id, .inputTurn, failure: nil, readsCancel: !delivered, &turn) {
            exit(record, id, kind, &staging, &turn)
        } else if case .prepare(_, _, _, _, _, let decision) = definition.links[record.link] {
            if let refusal = decide(&record, id, record.value, decision, supersedes: nil, acquires: nil, &frame, &staging, &turn) {
                refuse(record, id, refusal, &staging, &turn)
            } else {
                record.link += 1
                advance(&record, id, &frame, &staging, &turn)
            }
        }
        finishStep(&staging, &turn)
        return FlowEntryResult(handoffs: staging.handoffs)
    }

    /// The land dropped the appended input `sequence` before its turn (the drain or the end).
    /// MF-4: this step answers `landClosed` and releases the instance; a failed check here
    /// answers the land's failure instead, in this step too.
    package mutating func flowInputDropped(_ sequence: UInt64, _ turn: inout Turn<Self>) {
        guard rule(.dropStepOwnsInputTurn) else { return }
        guard let id = flows.inputTurns[sequence], let record = flows.records[id] else { return }
        var staging = FlowStaging<Self>()
        staging.consumedInputTurns.append((sequence, id))
        staging.droppedInputTurns.append(id)
        exit(record, id, .framework(FlowError.landClosed(at: record.place)), &staging, &turn)
        if mutant(.dropCleanupWithoutReply), let caller = record.caller {
            staging.replies.removeAll { $0.0 == caller }
        }
        finishStep(&staging, &turn)
    }

    /// `handleAbandoned`'s forward. True: the request was a flow's.
    @discardableResult
    package mutating func flowAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) -> Bool {
        // A `.noResult`'s worker has returned: the core's mirror of `retiring` drops it on every
        // path, including a walk that retired the request between its completion and this step
        // (#1213, Review r3: end mail taken at the completion's entry boundary).
        if why == .noResult, !mutant(.lateNilIgnored) { turn.core.rt.flowRetiring.remove(request) }
        guard let seam = flows.inFlight[request] else {
            // A late nil (#1213): the worker of a request already closed returned no input, so
            // no late result will take its retiring entry; it leaves here, and no exit runs.
            // False for a request that isn't a flow's: the host's own.
            if why == .cancelled, flows.retiring[request] != nil { return true }   // #1637: a step's retire
            return why == .noResult && !mutant(.lateNilIgnored) && flows.retiring.removeValue(forKey: request) != nil
        }
        let oneTerminal = rule(.oneTerminalPerRequest)
        guard var record = flows.records[seam.instance], record.inFlight == request, !waitsForEnd(record) else {
            // The instance already ended (the end's walk, an exit): cleanup only. A worker that
            // returned no input has returned: nothing late is to be retired.
            flows.inFlight.removeValue(forKey: request)
            if why != .noResult { retire(request, seam, &turn) }
            witness(.retiredBy, "\(request) abandonment")
            if !oneTerminal, why == .deadline { flows.endedTwice += 1 }
            return true
        }
        if why == .noResult, mutant(.noResultIgnored) { return true }
        guard why == .deadline || why == .noResult else {
            // `.keyEnded`: the instance's own end closed it; `.cancelled` the engine never asks.
            // The record is live here only if the host ended a flow key itself, which §4.6 leaves
            // to the engine: the instance would stay parked with no terminal event.
            assertionFailure("flow engine: \(why) abandoned a live instance's request; flow keys are the engine's")
            flows.inFlight.removeValue(forKey: request)
            retire(request, seam, &turn)
            witness(.retiredBy, "\(request) abandonment")
            return true
        }
        var staging = FlowStaging<Self>()
        staging.consumedRequests.append((request, seam.instance))
        record.inFlight = nil
        flows.inFlight.removeValue(forKey: request)
        if why != .noResult { retire(request, seam, &turn) }
        witness(.retiredBy, "\(request) abandonment")
        // D48: the request is retired and its event consumed; a recorded failure then runs no
        // seam (the drain predicate, the caller's flag) and reads no definition.
        if halted(resume: false, record) {
            exit(record, seam.instance, landFailedExit, &staging, &turn)
            finishStep(&staging, &turn)
            return true
        }
        // A deadline, or a worker that returned no input (#1207): its failure, in the result
        // seam's order (§4.4's table: a handler routes it first; otherwise the drain, a
        // supersede and the caller's cancel answer before it).
        let failure: FlowError = why == .noResult ? .noResult(link: seam.link) : .deadline(link: seam.link)
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        let kind: FlowExitKind = oneTerminal
            ? (seamExit(record, seam.instance, .abandonment, failure: failure, order: order(of: definition), &turn) ?? .failure(failure))
            : .failure(failure)
        exit(record, seam.instance, kind, &staging, &turn)
        finishStep(&staging, &turn)
        return true
    }

    /// Moves a closed request to `retiring` until its worker returns, and tells the core, so a
    /// late nil of it steps (#1213).
    mutating func retire(_ request: RequestID, _ seam: FlowSeam, _ turn: inout Turn<Self>) {
        flows.retiring[request] = seam
        turn.core.rt.flowRetiring.insert(request)
    }

    /// Routes the engine event `input` carries (#1238), with the host's frame: the one call a
    /// host's `handle` makes for its engine inputs, inside its own step wrapper. Returns the
    /// entry's result (a framed host reads its handoffs), or nil for a host input.
    package mutating func flowRoute(_ input: Input, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult? {
        switch Self.flowEvent(of: input) {
        case let .resume(id)?: flowResume(id, &frame, &turn)
        case let .timer(id, at)?: flowTimer(id, at: at, &frame, &turn)
        case let .result(seam, result)?: flowResult(seam, result, &frame, &turn)
        case nil: nil
        }
    }

    /// `handleLateResult`'s route (#1238): a late result's engine part, `flowLateResult`'s only
    /// caller, since it counts an unmatched seam. False for any other input.
    @discardableResult
    package mutating func flowRouteLate(_ input: Input) -> Bool {
        guard case let .result(seam, _)? = Self.flowEvent(of: input) else { return false }
        flowLateResult(seam)
        return true
    }

    /// A worker of a closed request returned. Called only by `flowRouteLate`.
    package mutating func flowLateResult(_ seam: FlowSeam) {
        // By its seam: the result carries no request id. A scan, since late results are rare
        // and the table holds only the requests whose worker hasn't returned.
        if let request = flows.retiring.first(where: { $0.value == seam })?.key {
            flows.retiring.removeValue(forKey: request)
        } else {
            flows.lateUnmatched += 1
        }
    }

    /// `handleWaitEnded`'s forward. A flow's wait ends by its timeout or a withdraw here; the
    /// end's walk takes every flow wait, so `.ended` and `.answered` never come for one (§4.6).
    /// False: the wait is the host's own (`.host`), nothing was done, and the host ends its
    /// waiter. True: a `.flow` wait, which the engine handled. A host's `handleWaitEnded` calls
    /// this first and returns when it is true (`FlowHost`).
    package mutating func flowWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) -> Bool {
        // False is exactly a wait of the host's own: a flow's wait is the engine's, always.
        guard let instance = ended.payload.flow else { return false }
        // The engine's own tripwire. The payload's side classifies the wait; whether it is the
        // instance's own is a separate check: the record names this registration (its caller
        // and serial, the framework's numbers, so nothing of the host's runs here, D47). A
        // flow's wait that isn't (a host waited a handed payload again, an engine bug, or a test
        // that built one) is counted and answered here and never moves the instance: a real
        // branch, not an assertion, since the rule cases run the engine with rules off.
        guard let record = flows.records[instance], record.waiter == ended.caller, record.waitSerial == ended.serial else {
            // Counted, and its caller answered where the hook owes the answer, as the default
            // hook does.
            flows.strayFlowWaits += 1
            if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
            return true
        }
        switch why {
        case .ended, .answered:
            flows.waitEndedForAFlow += 1
            // Only where the hook owes the answer: an `.answered` wait's caller has its reply.
            // Never reached on a correct engine; a conversation's minted waiter has no
            // continuation, so this reply finds nobody, and its token is answered by the
            // replier's teardown.
            if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
        case .withdrawn, .timedOut:
            var parked = record
            parked.waitKey = nil
            parked.waitSerial = nil
            parked.waitDeadline = nil
            if waitsForEnd(record) {
                flows.records[instance] = parked
                return true
            }
            var staging = FlowStaging<Self>()
            staging.consumedWaits.append(instance)
            if halted(resume: false, parked) {
                // D48: the wait is consumed and no seam runs (the drain predicate, the caller's
                // flag and the exit bodies are the host's): the settlement parks the instance
                // for the land's end. A timed-out caller is answered the failure there; a
                // withdrawn one already has its cancellation from the core.
                exit(parked, instance, landFailedExit, &staging, &turn)
            } else {
                let timeout: FlowExitKind = .failure(FlowError.deadline(link: record.link))
                // #1266: a withdrawn wait of a stale instance takes the framework's answer, as
                // every other wake of it does.
                let kind: FlowExitKind = why == .withdrawn ? (staleGeneration(parked, turn.behavior).map { .framework($0) } ?? .cancelled)
                    : (rule(.oneTerminalPerRequest)
                        ? (seamExit(parked, instance, .waitExpired, failure: FlowError.deadline(link: record.link), &turn) ?? timeout)
                        : timeout)
                exit(parked, instance, kind, &staging, &turn)
            }
            finishStep(&staging, &turn)
        }
        return true
    }

    /// Ends the core and walks the table (§4.6): every instance ends in this step. On a host with
    /// waits of its own this is still the one call that ends the core (`turn.endAll()` is in
    /// here, and the host doesn't call it again): the walk takes the flows' waits, and the
    /// driver ends the host's own `.ended` through `handleWaitEnded`, where `flowWaitEnded`
    /// returns false for them. Both end entry
    /// points (an input and a mail) come here; MF-4: the inputs the land still holds for
    /// `.inputTurn` links drop first, each in its own step.
    package mutating func flowEndAll(_ turn: inout Turn<Self>) {
        // F5-core: the land's end follows its teardown. An end with the teardown live would
        // answer it `onDrain` and skip what is left of it (the transport's notice).
        precondition(!flows.records.values.contains { $0.isTeardown },
                     "#954 flow engine: the land ended with its teardown live")
        // The host's check before the walk (Review r1 on #1263, MF3): a land that failed outside
        // an entry's check takes the failed-land exits, so no `onDrain` (host code) runs on it.
        noteHostFailure(turn.behavior)
        if rule(.dropStepOwnsInputTurn) {
            for sequence in flowTakePendingInputTurns() { flowInputDropped(sequence, &turn) }
        }
        turn.endAll()
        var staging = FlowStaging<Self>()
        staging.isEndStep = true
        for id in flows.records.keys.sorted() {
            guard let record = flows.records[id] else { continue }
            // Every instance's own wait, picked while its record is here; the commit or the
            // settlement takes the same list.
            if let own = ownWait(record, &turn) { staging.takes.append(own) }
            if record.inputTurn != nil {
                // Rev 0.3.3: the walk answers a dropped `.inputTurn` input's caller.
                exit(record, id, .framework(FlowError.landClosed(at: record.place)), &staging, &turn)
            } else {
                exit(record, id, .drain, &staging, &turn)
            }
        }
        finishStep(&staging, &turn)
    }

    /// Ends the instances `matches` picks, in this step, without ending the core: `matches` gets
    /// each instance and its flow's name. Each picked instance takes the drain's exit
    /// (`onDrain`), as the end's walk gives it, but nothing else ends: the other instances run
    /// on, and a later begin runs. A picked instance's own wait is taken, and its request in
    /// flight is retired with its key, so its worker's act is refused and its late result finds
    /// no seam. A pending `.inputTurn` result of a picked instance is forgotten: its input turn
    /// finds no record. A host stops a group of flows with it (B2: the lag sync's explicit stop,
    /// the adapter's teardown); `flowEndAll` is the core's end.
    ///
    /// Fail-stop: after a recorded failure it ends nothing and runs no host code (not even
    /// `matches`); the end's walk answers every instance, as for `flowRelease`. On an ended
    /// core (a control input after `endAll`) it is a no-op too, as `flowBegin`'s check.
    ///
    /// Ending an instance past its commit releases its acquires at once and relies on the act
    /// fence (a kept worker's act is refused): a link whose effects aren't acts must not be
    /// picked. With `skippingCommitted`, a picked instance past its commit isn't ended; its ID is
    /// returned, so the host sees every pick it didn't end (#1295).
    @discardableResult
    package mutating func flowEnd(where matches: (FlowInstanceID, String) -> Bool, skippingCommitted: Bool = false,
                                  _ turn: inout Turn<Self>) -> [FlowInstanceID] {
        var skipped: [FlowInstanceID] = []
        if rule(.failStop), flows.landFailure != nil, !mutant(.flowEndIgnoresFailure) { return skipped }
        // An ended core: the end's walk took every instance, and no host code runs after it.
        if turn.core.rt.ended, !mutant(.flowEndRunsAfterEnd) { return skipped }
        // The host's code runs here (`matches`), so the key counts left for later are applied first.
        turn.core.rt.settleBarrierCounts()
        let definitions = Self.flowDefinitions(turn.behavior)
        var staging = FlowStaging<Self>()
        for id in flows.records.keys.sorted() {
            guard let record = flows.records[id],
                  mutant(.flowEndIgnoresMatch) || matches(id, definitions[record.definition].name) else { continue }
            if skippingCommitted, isPastCommit(record, definitions[record.definition]) {
                skipped.append(id)
                continue
            }
            if !mutant(.flowEndSkipsOwnWait), let own = ownWait(record, &turn) { staging.takes.append(own) }
            exit(record, id, .drain, &staging, &turn)
        }
        finishStep(&staging, &turn)
        return skipped
    }

    /// The host's sweep in the step that moves a generation (#1266): every live instance before
    /// its commit whose generation moved ends with `FlowError.generationEnded`, so a parked one
    /// releases its acquires now instead of at its next wake. No exit body runs. Instances past
    /// their commit are untouched (rule 6); the lazy compare at each link and wake stays the
    /// backstop. Fail-stop: on a failed land it ends nothing, as `flowEnd`.
    package mutating func flowEndStale(_ turn: inout Turn<Self>) {
        noteHostFailure(turn.behavior)
        if rule(.failStop), flows.landFailure != nil { return }
        if turn.core.rt.ended { return }
        // The sources are the host's code: the key counts left for later are applied first.
        turn.core.rt.settleBarrierCounts()
        var staging = FlowStaging<Self>()
        for id in flows.records.keys.sorted() {
            guard let record = flows.records[id], !waitsForEnd(record),
                  let stale = staleGeneration(record, turn.behavior) else { continue }
            if let own = ownWait(record, &turn) { staging.takes.append(own) }
            exit(record, id, .framework(stale), &staging, &turn)
        }
        finishStep(&staging, &turn)
    }

    /// `flowEndAll` from a mail's step (a land failure that ends the core).
    package mutating func flowEndAll(_ mail: inout MailTurn<Self>) { flowEndAll(&mail.turn) }

    /// The request `seam` names, if the table still holds it as current and the land hasn't
    /// failed: the instance, its generation and its open request, and the scope's fence (should 2).
    package func flowCurrentRequest(_ seam: FlowSeam) -> RequestID? {
        // Fail-stop: once the failure is recorded, no worker acts on the land (§4.8).
        if rule(.failStop), flows.landFailure != nil, !mutant(.actIgnoresFailure) { return nil }
        if mutant(.refuseEveryAct) { return nil }
        guard let record = flows.records[seam.instance], record.generation == seam.generation,
              let request = record.inFlight, flows.inFlight[request] == seam else { return nil }
        if rule(.scopeAtAct), let scope = record.scope, flows.latest[scope] != seam.instance {
            return nil
        }
        return request
    }
}

// MARK: - Part 1: links, seams and exits (user code runs here)

extension FlowHost {
    func order(of definition: FlowDefinition<Self>) -> FlowResultOrder {
        rule(.resultOrderPerKind) ? definition.resultOrder : .cancelFirst
    }

    /// The caller's cancel, read at the seam that acts on it.
    func callerCancelled(_ record: FlowRecord<Self>, _ turn: inout Turn<Self>) -> Bool {
        callerCancelled(record, core: turn.core)
    }

    /// The caller's cancel (§4.2 check 4), commit-aware: past the commit link it is never read.
    /// The one predicate every seam that makes an effect reads, a worker's act included, which
    /// reads it through `core.read` between steps (#1181).
    func callerCancelled(_ record: FlowRecord<Self>, core: TurnCore<Self>) -> Bool {
        guard let caller = record.caller else { return false }
        if isPastCommit(record, Self.flowDefinitions(core.behavior)[record.definition]) { return false }
        if flowCallerFlag(caller, core.behavior) { return true }
        guard rule(.liveCallerCancel) else { return record.releasedCancelled }
        #if DEBUG
        if mutant(.flagOnlyCancel) { return core.isCancelled(caller) }
        #endif
        return !core.callerWaits(caller)
    }

    /// The seam checks in one order (§4.2): drain, superseded, then the cancel and a failed
    /// result in the definition's order. Nil: the seam passes. `readsCancel` false: past the
    /// handler's delivery (rev 0.3.4 MF-1).
    /// `entry` is how the step came, for a debug build's seam witness.
    mutating func seamExit(_ record: FlowRecord<Self>, _ id: FlowInstanceID, _ entry: FlowSeamPassage.Entry, failure: (any Error)?,
                           order: FlowResultOrder = .cancelFirst, readsCancel: Bool = true, _ turn: inout Turn<Self>) -> FlowExitKind? {
        let kind = seamChecks(record, id, failure: failure, order: order, readsCancel: readsCancel, &turn)
        #if DEBUG
        let verdict: FlowSeamPassage.Verdict = switch kind {
        case nil: .pass
        case .drain: .drain
        case .superseded: .superseded
        case .cancelled: .cancelled
        case .failure, .done, .framework: .failure
        }
        flows.noteSeam(FlowSeamPassage(instance: id, link: record.link, entry: entry, verdict: verdict))
        #endif
        return kind
    }

    func seamChecks(_ record: FlowRecord<Self>, _ id: FlowInstanceID, failure: (any Error)?,
                    order: FlowResultOrder, readsCancel: Bool, _ turn: inout Turn<Self>) -> FlowExitKind? {
        // #1266: a wake of an instance whose generation moved ends it with the framework's
        // answer, before the drain's and the other seams' exit bodies, up to its commit. Past
        // it, a result ends only when its own act was refused (`flowRun`'s completion).
        if let stale = staleGeneration(record, turn.behavior) { return .framework(stale) }
        // F5-core: the flow that carries the drain passes every seam's drain check.
        if !record.passesDrainSeams, flowIsDraining(turn.behavior) { return .drain }
        if let scope = record.scope, flows.latest[scope] != id { return .superseded }
        switch order {
        case .cancelFirst:
            if readsCancel, callerCancelled(record, &turn) { return .cancelled }
            if let failure { return .failure(failure) }
        case .failureFirst:
            if mutant(.handlerLosesLoneFailure) {
                guard readsCancel, callerCancelled(record, &turn) else { return nil }
                return failure.map { .failure($0) } ?? .cancelled
            }
            if let failure { return .failure(failure) }
            if readsCancel, callerCancelled(record, &turn) { return .cancelled }
        }
        return nil
    }

    /// A gate's wait that ended without its release (MF-2's reply order, §4.5): an expiry is the
    /// gate's timeout, a seam like a request's deadline (drain, superseded, cancel, then the
    /// timeout); a refusal is the caller's cancel; a wake's re-filing refused for a
    /// `.cancelsCall` cancel takes the drain and superseded checks first (#1213), so a draining
    /// land answers the drain. Rule off (rev 0.3.3): each is a cancel.
    mutating func waitFailureExit(_ record: FlowRecord<Self>, _ id: FlowInstanceID, _ failed: FlowWaitFailure,
                         _ turn: inout Turn<Self>) -> FlowExitKind {
        let timeout = FlowError.deadline(link: record.link)
        switch failed {
        case .refused:
            // #1266: a stale instance takes the framework's answer before the cancel.
            return staleGeneration(record, turn.behavior).map { .framework($0) } ?? .cancelled
        case .refusedAtRefiling:
            guard !mutant(.refusalSkipsSeam) else { return .cancelled }
            // The cancel is known (the core refused for it), so it isn't read again.
            return seamExit(record, id, .resume, failure: nil, readsCancel: false, &turn) ?? .cancelled
        case .expired:
            guard rule(.waitKeepsItsOutcome) else { return .cancelled }
            return rule(.oneTerminalPerRequest) ? (seamExit(record, id, .waitExpired, failure: timeout, &turn) ?? .failure(timeout)) : .failure(timeout)
        }
    }

    /// The `replySpentAtStaging` mutant's mark: the record reads spent as soon as a round's
    /// owes name its token.
    func markReplySpent(_ record: inout FlowRecord<Self>, _ owes: [Owed]) {
        if let token = record.replyToken, Self.flowReplyTokens(owes).contains(token) { record.replySpent = true }
    }

    /// #546 B3-1c: why `applied`'s owes can't be staged, or nil. Only the commit link owes: the
    /// typed builder enforces it, and this check holds it for a hand-built definition
    /// (`FlowDefinition(…)`, `FlowApplied(_:owes:)`), which bypasses the builder. A link that owes
    /// nothing pays only the emptiness test.
    func owesOutsideCommit(_ applied: FlowApplied<Self>, _ record: FlowRecord<Self>, _ staging: FlowStaging<Self>, _ behavior: Behavior) -> FlowError? {
        if !applied.owes.isEmpty, !mutant(.owesOutsideCommitStaged),
           Self.flowDefinitions(behavior)[record.definition].commitLink != record.link {
            return .owesOutsideCommit(link: record.link)
        }
        guard !applied.endingKeys.isEmpty else { return nil }
        if !mutant(.endingKeysOutsideCommitStaged),
           Self.flowDefinitions(behavior)[record.definition].commitLink != record.link {
            return .endingKeysOutsideCommit(link: record.link)
        }
        return endingEngineKey(applied.endingKeys, record, staging)
    }

    /// #1679: why `keys` can't be ended by a commit, or nil: one of them is the flow key of a
    /// live instance or of one begun in this step. The engine owns those; ending one leaves a
    /// record without its key. A retiring instance's key has ended already (#1733 S3: counting
    /// it made the refusal depend on when its cancelled worker returns), so ending it is a no-op.
    func endingEngineKey(_ keys: [Key], _ record: FlowRecord<Self>, _ staging: FlowStaging<Self>) -> FlowError? {
        guard !keys.isEmpty, !mutant(.endingKeysEngineKeyStaged) else { return nil }
        var owned = Set(flows.records.keys.map(Self.flowKey)) // unordered: into-set-or-dict
        owned.formUnion(staging.begun.map(Self.flowKey))
        guard keys.contains(where: owned.contains) else { return nil }
        return .endingKeysEngineKey(link: record.link)
    }

    /// The one dispatcher for both validated link forms (should 1): the link's `FlowDecision`,
    /// whose `validate` and `apply` run back to back (D32). The closures get no `Turn`, so they
    /// can't file, arm, queue or answer; the engine's own code around them is held by the
    /// `deciding` tripwire (§3.4, #1239), set on the core for the two closures. Returns the
    /// refusal, which the caller routes to the exit; nil: applied.
    mutating func decide(
        _ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ input: any FlowValue,
        _ decision: FlowDecision<Self>,
        supersedes: ((any FlowValue) -> FlowScope)?, acquires: String?,
        _ frame: inout Frame, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>
    ) -> (any Error)? {
        FlowTripwire.userCode("a link's validate")
        // The first claim wins: a link whose instance already has a scope claims nothing. A
        // `.validate` link runs once, and the builder refuses a flow with two claiming links
        // (`flowClaimsError`, D46), so only a hand-built definition with two reaches this a
        // second time, and it keeps the first.
        // The claim is staged only when the link accepts (#1182): a refused link supersedes
        // nobody. Its scope comes from the link's input, read before `apply` replaces the value.
        let claim = record.scope == nil ? supersedes.map { $0(input) } : nil
        if let claim, mutant(.claimBeforeDecision) {
            record.scope = claim
            staging.claims.append((claim, id))
        }
        #if DEBUG
        if !mutant(.decidingSetAfterDecision) { turn.core.rt.flowDeciding = true }
        let probe = turn.core.rt.flowDecidingProbe
        turn.core.rt.flowDecidingProbe = nil
        // The test hook (#1239): an act made between an accepting `validate` and its `apply`.
        let decided = decision.run(&self, &frame, input) { probe?(&turn) }
        if mutant(.decidingSetAfterDecision) { turn.core.rt.flowDeciding = true }
        if !mutant(.decidingLeftSet) { turn.core.rt.flowDeciding = false }
        #else
        let decided = decision.run(&self, &frame, input)
        #endif
        switch decided {
        case .success(let applied):
            if mutant(.replySpentAtStaging) { markReplySpent(&record, applied.owes) }
            // Nothing is staged for a non-commit link that owes: `refuse` ends it with the
            // framework's answer.
            if let misplaced = owesOutsideCommit(applied, record, staging, turn.behavior) { return misplaced }
            record.value = applied.value
            // An owing commit's commands (#546 B3-1c), staged as the `.apply` case stages them.
            staging.owes.append(contentsOf: applied.owes)
            staging.endingKeys.append(contentsOf: applied.endingKeys)
            if let claim, !mutant(.claimBeforeDecision) {
                record.scope = claim
                staging.claims.append((claim, id))
            }
            if let acquires { staging.provisionalAcquires.append((id, acquires, call: record.call)) }
            return nil
        case .failure(let error):
            return error
        }
    }

    /// Runs the instance's links from `record.link` until it parks or ends.
    /// `wake`: what woke the gate at `record.link`, if the instance is parked in one. It is that
    /// link's alone: a gate reached later in this step runs for the first time.
    ///
    /// The seams (the drain, the supersede, the caller's cancel, a recorded failure) are read at
    /// the entry that woke the instance: its begin, resume, result, timer, signal or input turn.
    /// Links opened in one segment share that entry's seams, so a link opened by an earlier link
    /// of the same segment runs its first body even when that link set the drain or the cancel.
    /// Only the generation is read per link (#1266). A link that must not run after its own flow's
    /// earlier link set the drain checks it itself; a host-wide end that must stop links within a
    /// segment moves the generation (#1683; `FlowSameSegmentTests`).
    mutating func advance(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, wake: FlowWakeEvent = .first,
                          _ frame: inout Frame, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        var wake = wake
        while record.link < definition.links.count {
            // #1266: before each link up to the commit, the instance's generation is current.
            if let stale = staleGeneration(record, turn.behavior) {
                exit(record, id, .framework(stale), &staging, &turn)
                return
            }
            switch definition.links[record.link] {
            case .apply(_, let apply):
                FlowTripwire.userCode("an apply link's body")
                let applied = apply(&self, &frame, record.value)
                if mutant(.replySpentAtStaging) { markReplySpent(&record, applied.owes) }
                if let misplaced = owesOutsideCommit(applied, record, staging, turn.behavior) {
                    exit(record, id, .framework(misplaced), &staging, &turn)
                    return
                }
                record.value = applied.value
                // An owing commit's commands (#546 B3-1c) are staged with the step, and committed
                // through `turn.owe` only after the step's final check: a settled step drops them.
                staging.owes.append(contentsOf: applied.owes)
                staging.endingKeys.append(contentsOf: applied.endingKeys)
                record.link += 1
                wake = .first
            case .validate(_, let supersedes, let acquires, let decision):
                if let refusal = decide(&record, id, record.value, decision, supersedes: supersedes, acquires: acquires, &frame, &staging, &turn) {
                    refuse(record, id, refusal, &staging, &turn)
                    return
                }
                record.link += 1
                wake = .first
            case .gate(_, let maxRuns, _, _, let body):
                record.runs += 1
                if record.runs > maxRuns {
                    exit(record, id, .failure(FlowError.gateBound(link: record.link)), &staging, &turn)
                    return
                }
                let woke = wake.gate
                wake = .first
                FlowTripwire.userCode("a gate's body")
                switch body(self, frame, record.value, woke) {
                case .open(let value):
                    // #1266: the next link reads its instance from a stamped value (`Gated`).
                    record.value = (value as? any FlowInstanceStamped)?.stamped(id) ?? value
                    record.runs = 0
                    record.link += 1
                case .wait(let key, let timeout):
                    parkAtGate(&record, id, key, .budget(timeout), &staging, &turn)
                    return
                case .waitUntil(let key, let instant):
                    parkAtGate(&record, id, key, .until(instant), &staging, &turn)
                    return
                case .request(let ask, let deadline):
                    stageRequest(&record, id, ask, nil, deadline, &staging, &turn)
                    return
                case .after(let delay):
                    stageTimer(&record, id, delay, &staging, &turn)
                    return
                }
            case .after(_, let delay):
                stageTimer(&record, id, delay, &staging, &turn)
                return
            case .step(_, let maxRuns, _, _, _, let body):
                record.runs += 1
                if let maxRuns, record.runs > maxRuns {
                    exit(record, id, .failure(FlowError.gateBound(link: record.link)), &staging, &turn)
                    return
                }
                let woke = wake
                wake = .first
                if !runStepSequence(&record, id, woke, body, &frame, &staging, &turn) { return }
            case .prepare(_, let deadline, let runsIn, let files, _, let decision):
                FlowTripwire.userCode("a link's prepare")
                switch files(self, frame, record.value) {
                case .request(let ask, let payload):
                    stageRequest(&record, id, ask, payload, deadline, &staging, &turn)
                    return
                case .resolved(let value):
                    // The builder gives a commit link no `resolvedInTurn`; only a hand-built one gets here.
                    if definition.commitLink == record.link {
                        fatalError("flow \(definition.name): link \(definition.links[record.link].label) is the commit link and can't resolve in the turn; its decision is the commit")
                    }
                    // #1424: the value is known in the turn; no request, no worker, no deadline.
                    // The seams a worker's result would have met that can move inside this segment
                    // run here: the drain (a draining land ends the instance now, not at an input
                    // turn the drain may hold back) and the caller's cancel (its flag is set from
                    // the cancelling thread, outside any turn, so it can flip mid-segment). Supersede
                    // and a stale generation can't move here, because only turn state feeds them: a
                    // claim made by an earlier link is staged, not yet the scope's latest, so the
                    // full seam would wrongly supersede.
                    if !record.passesDrainSeams, flowIsDraining(turn.behavior) {
                        exit(record, id, .drain, &staging, &turn)
                        return
                    }
                    if callerCancelled(record, &turn) {
                        exit(record, id, .cancelled, &staging, &turn)
                        return
                    }
                    // What a result would have brought it to is checked here, as the result path does.
                    if let error = decision.input?.mismatch(value, link: record.link) {
                        flows.mismatches += 1
                        exit(record, id, .framework(error), &staging, &turn)
                        return
                    }
                    switch runsIn {
                    case .completion:
                        // Decided in this segment, so no turn input, supersede or drain lands between
                        // the seam above and the decision.
                        if let refusal = decide(&record, id, value, decision, supersedes: nil, acquires: nil, &frame, &staging, &turn) {
                            refuse(record, id, refusal, &staging, &turn)
                            return
                        }
                        record.link += 1
                        wake = .first
                    case .inputTurn:
                        // Appended as the land's input, as a delivered result is: the decision keeps
                        // its place in the land's input order and its record number (`flowInputTurn`).
                        record.value = value
                        flows.nextInputTurn += 1
                        staging.inputTurns.append((flows.nextInputTurn, id))
                        staging.writes[id] = record
                        return
                    }
                case .passOn(let value):
                    // The builder gives a commit link no `passingOn`; only a hand-built one gets here.
                    if definition.commitLink == record.link {
                        fatalError("flow \(definition.name): link \(definition.links[record.link].label) is the commit link and can't pass on; its decision is the commit")
                    }
                    // #1417: nothing to resolve this time. The next link runs in this entry's
                    // segment, so no seam check, supersede or drain lands between the two; its
                    // generation check is the loop's own, before each link.
                    record.value = value
                    record.link += 1
                    wake = .first
                }
            }
        }
        exit(record, id, .done, &staging, &turn)
    }

    /// A link's or a gate's request: filed at the commit (MF-3), its deadline from part 1's sample.
    mutating func stageRequest(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ ask: any FlowValue,
                               _ payload: (any Sendable)?, _ deadline: Duration?, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        // The filed request is data (5d-pre item 4): which link of which definition, and its
        // ask. The worker finds the link's `run` in the host's definitions. Its payload (#1321)
        // rides in the call, never in the record.
        let declared = Self.flowDefinitions(turn.behavior)[record.definition]
        let request = FlowCall(definition: record.definition, link: record.link, ask: ask, payload: payload,
                               owner: declared.owner, name: declared.name)
        if rule(.stageUntilCommit) {
            // D27: the deadline's base is the batch's clock sample, taken here, before
            // the check; the commit's `request` reads it cached.
            if deadline != nil, rule(.deadlinesBeforeCheck),
               !mutant(.requestDeadlineInCommit) {
                _ = turn.now
            }
            staging.requests.append((id, record.link, request, deadline))
        } else {
            _ = fileRequest(&record, id, record.link, request, deadline, &turn)
        }
        staging.writes[id] = record
    }

    /// An `.after` link's or a gate's timer: its instant from part 1's sample (D27), armed at the
    /// commit (MF-3).
    mutating func stageTimer(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ delay: Duration,
                             _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        let at = TurnInstant(nanoseconds: TurnCore<Self>.saturatingDeadline(turn.now.nanoseconds, delay))
        record.timerAt = at
        staging.timers.append((id, at))
        staging.writes[id] = record
    }

    /// #1637 PR 1b: a step link's sequence of runs in one step (plan §3.2): the queued signals,
    /// oldest first, then the own wake. A run that returns `.keep` or `.idle` lets the next one
    /// run; one that returns `.request`, `.open` or `.exit` ends the sequence and consumes the
    /// own wake (counted), and the signals still queued stay for `.request` and `.open` (an exit
    /// drops them, counted at the record's removal). True when the step opened.
    mutating func runStepSequence(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ woke: FlowWakeEvent,
                                  _ body: FlowStepBody<Self>, _ frame: inout Frame,
                                  _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) -> Bool {
        // The sequence's first run is charged by the loop (`advance`) and passed its seams in the
        // entry; every later run is charged and passes them here, as a wake of its own would.
        var ran = 0
        if mutant(.ownWakeBeforeQueue) {
            let outcome = runStepRound(&record, id, woke, body, &frame, &staging, &turn)
            ran = 1
            guard outcome == .continues else { return outcome == .opened }
            return runQueuedSignals(&record, id, body, &ran, &frame, &staging, &turn) == .opened
        }
        let queued = runQueuedSignals(&record, id, body, &ran, &frame, &staging, &turn)
        guard queued == .continues else {
            // A run that requested, opened or exited consumed the own wake; a refusal ended the instance.
            if queued != .refused, !mutant(.consumedWakeUncounted) { flows.wakesConsumed += 1 }
            return queued == .opened
        }
        // The own wake's body runs with an empty queue (a signal is never the own wake).
        assert(record.signals.isEmpty, "#1637 flow engine: a step's own wake ran with \(record.signals.count) signal(s) queued")
        if ran > 0, !nextRunPasses(&record, id, .ownWakeAfterSignals, charges: true, &staging, &turn) { return false }
        return runStepRound(&record, id, woke, body, &frame, &staging, &turn) == .opened
    }

    /// The queued signals' runs, oldest first, until one doesn't continue or the queue is empty.
    mutating func runQueuedSignals(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID,
                                   _ body: FlowStepBody<Self>, _ ran: inout Int, _ frame: inout Frame,
                                   _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) -> FlowRoundOutcome {
        while !record.signals.isEmpty {
            // Every queued run passes its seams: the first one too, since a run on the link
            // before (an `.open` that carried the queue) may have moved them in this segment.
            if !nextRunPasses(&record, id, .signal, charges: ran > 0, &staging, &turn) { return .refused }
            let signal = record.signals.removeFirst()
            ran += 1
            let outcome = runStepRound(&record, id, .signal(signal), body, &frame, &staging, &turn)
            if outcome != .continues { return outcome }
        }
        return .continues
    }

    /// A run of a sequence after the step's entry: the seams an earlier run in this segment can
    /// move read again (a moved generation and the drain, which the model it wrote holds; the
    /// caller's cancel, set from another thread), and, with `charges`, one more run against the
    /// step's `maxRuns` (the sequence's first run is charged by the loop). No supersede: only
    /// another instance's claim moves it, at that instance's commit, never within this step's
    /// sequence (and a claim this instance staged earlier in the step isn't on the table yet).
    /// False: the instance ended here.
    mutating func nextRunPasses(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ entry: FlowSeamPassage.Entry,
                                charges: Bool, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) -> Bool {
        let kind: FlowExitKind?
        if let stale = staleGeneration(record, turn.behavior) {
            kind = .framework(stale)
        } else if !record.passesDrainSeams, flowIsDraining(turn.behavior) {
            kind = .drain
        } else if mutant(.sequenceReadsSupersede), let scope = record.scope, flows.latest[scope] != id {
            kind = .superseded
        } else if callerCancelled(record, &turn) {
            kind = .cancelled
        } else {
            kind = nil
        }
        #if DEBUG
        let verdict: FlowSeamPassage.Verdict = switch kind {
        case nil: .pass
        case .drain: .drain
        case .superseded: .superseded
        case .cancelled: .cancelled
        case .failure, .done, .framework: .failure
        }
        flows.noteSeam(FlowSeamPassage(instance: id, link: record.link, entry: entry, verdict: verdict))
        #endif
        if let kind {
            exit(record, id, kind, &staging, &turn)
            return false
        }
        guard charges else { return true }
        guard case .step(_, let maxRuns, _, _, _, _) = Self.flowDefinitions(turn.behavior)[record.definition].links[record.link] else { return true }
        record.runs += 1
        if let maxRuns, record.runs > maxRuns {
            exit(record, id, .failure(FlowError.gateBound(link: record.link)), &staging, &turn)
            return false
        }
        return true
    }

    /// #1637: one round of a step link: the body, then its answer, its owed effects and its
    /// `then`. `.opened`: the step opened (the loop runs the next link); `.continues`: the round
    /// returned `.keep` or `.idle`, so the next wake of a sequence may run; `.ended`: the round
    /// requested, parked, exited or was refused.
    mutating func runStepRound(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ woke: FlowWakeEvent,
                               _ body: FlowStepBody<Self>, _ frame: inout Frame,
                               _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) -> FlowRoundOutcome {
        let link = record.link
        // Presence from the staged record (Review's pin 1): a run after an answering run in this
        // step finds the caller cleared.
        let unanswered = mutant(.tokenFromCallersAtStart) ? staging.callersAtStart[id] != nil || record.caller != nil
            // M9: a run after this step's answering run gets a token.
            : record.caller != nil || (mutant(.tokenAfterAnswer) && !staging.replies.isEmpty)
        let token: FlowAnswerToken? = unanswered ? FlowAnswerToken(instance: id) : nil
        // A switch statement, not a switch expression: an asserts compiler crashes in the
        // MoveOnlyChecker on the expression form of this noncopyable enum (#1660).
        let stepWake: FlowStepWake<any FlowValue, any FlowValue>
        switch woke {
        case .first: stepWake = .first(payload: .empty)
        case .result(let value): stepWake = .result(value, payload: .empty)
        case .failure(let error): stepWake = .failure(error)
        case .timer: stepWake = .timer
        case .released: stepWake = .released
        case .signal(let value): stepWake = .signal(value)
        }
        // `now` is read lazily: a body that never reads it samples no clock (D27).
        let step = mutant(.stepNowReadsWallClock)
            ? FlowStep(instance: id, call: record.call, clock: { TurnInstant(nanoseconds: Int64(DispatchTime.now().uptimeNanoseconds % 1_000_000_000)) })
            : FlowStep(instance: id, call: record.call, clock: { [core = turn.core] in core.segmentNow() })
        FlowTripwire.userCode("a step's body")
        #if DEBUG
        turn.core.rt.flowDeciding = true
        var next = body(&self, &frame, step, stepWake, token)
        turn.core.rt.flowDeciding = false
        #else
        var next = body(&self, &frame, step, stepWake, token)
        #endif
        // Every `then` this round's switch refuses is refused here, before the answer is staged,
        // so the caller gets the refusal, never a success for a round that didn't happen
        // (Review's G1 and fold 3 on #1650). The switch keeps its own checks, which only the
        // mutants below reach.
        let shape = next.then.shape
        let signalFlow = Self.flowDefinitions(turn.behavior)[record.definition].signal != nil
        let refusal: FlowError? =
            if shape == .wait, signalFlow, !mutant(.waitInSignalFlowStagedFirst) { .waitInSignalFlow(link: link) }
            else if shape == .wait, next.hasAnswer, !mutant(.waitAnswerStagedFirst) { .stepWaitWithAnswer(link: link) }
            else if shape == .keep, woke.endsRequest, !mutant(.keepAnswerStagedFirst) { .stepKeepAfterResult(link: link) }
            else if shape == .wait, record.caller == nil, !mutant(.stepWaitWithoutCallerParks) { .stepWaitWithoutCaller(link: link) }
            // #1679 (#1733 MF1): a key the engine owns refuses the round before its answer is
            // staged, like the shapes above. A step round's ends, like its owes, aren't tied to a
            // commit link (a step link is none): they commit with the round's step.
            else if let engineKey = endingEngineKey(next.endingKeys, record, staging) { engineKey }
            else { nil }
        if let refusal {
            // The answer, the owed effects and `then` are dropped; the model writes stay.
            _ = next.answer.take()
            exit(record, id, .framework(refusal), &staging, &turn)
            return .refused
        }
        // The answer: staged with the caller's clear, as one write of the round (X4).
        if let reply = next.answer.take() {
            if reply.instance != id {
                // Its owed effects and `then` are dropped and the instance ends; its model writes
                // stay (no rollback, as for a stale answer).
                assertionFailure("#1637 flow engine: a step's answer names instance \(reply.instance), not \(id)")
                exit(record, id, .framework(FlowError.stepAnswerForAnotherInstance(link: link)), &staging, &turn)
                return .refused
            }
            if let caller = record.caller {
                staging.replies.append((caller, .success(Self.flowReply(reply.value))))
                if !mutant(.replyKeepsCaller) { record.caller = nil }
            } else if !mutant(.staleAnswerKeepsThen) {
                // A stale answer (a token kept past its round): its owed effects and its `then`
                // are dropped and the instance ends. Its model and frame writes stay, as a failed
                // final check's do (no rollback: a snapshot per round would copy every touched
                // collection); § Limits.
                if mutant(.staleAnswerRunsOwes) { staging.owes.append(contentsOf: next.owes) }
                flows.staleAnswers += 1
                exit(record, id, .framework(FlowError.stepAnswerWithoutCaller(link: link)), &staging, &turn)
                return .refused
            }
        }
        // Committed only by a round that isn't refused.
        let owes = next.owes
        let endingKeys = next.endingKeys
        // Retires the request still in flight (its worker cancelled at the commit, its result late).
        func retireInFlight(_ record: inout FlowRecord<Self>, _ staging: inout FlowStaging<Self>) {
            if let request = record.inFlight {
                staging.retires.append((id, request))
                record.inFlight = nil
            }
        }
        func applyTimer(_ change: FlowTimerChange, _ record: inout FlowRecord<Self>, _ staging: inout FlowStaging<Self>) {
            // A later run of the same step replaces what an earlier one staged (#1637 PR 1b: a
            // sequence's runs share one step).
            if change != .keep { staging.timers.removeAll { $0.0 == id } }
            switch change {
            case .keep: break
            case .rearm(let at):
                record.timerAt = at
                staging.timers.append((id, at))
            case .clear:
                if record.timerAt != nil {
                    record.timerAt = nil
                    staging.timerClears.append(id)
                }
            }
        }
        switch consume next.then {
        case .request(let ask, let payload, let deadline, let timer):
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            retireInFlight(&record, &staging)
            applyTimer(timer, &record, &staging)
            stageRequest(&record, id, ask, payload.value, deadline, &staging, &turn)
            return .ended
        case .keep(let timer):
            // Refused before the answer is staged, above; reached here only by the mutants.
            if woke.endsRequest {
                exit(record, id, .framework(FlowError.stepKeepAfterResult(link: link)), &staging, &turn)
                return .ended
            }
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            applyTimer(timer, &record, &staging)
            staging.writes[id] = record
            return .continues
        case .idle(let timer):
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            retireInFlight(&record, &staging)
            applyTimer(timer, &record, &staging)
            staging.writes[id] = record
            return .continues
        case .wait(let key, let timeout):
            // `.wait` parks the caller: with none (answered mid-flow, or a trigger's flow) it is
            // refused, as a stale answer is, not left to the gate's generic refusal. Refused before
            // the answer is staged, above; reached here only by the mutants.
            if record.caller == nil, !mutant(.stepWaitWithoutCallerParks) {
                exit(record, id, .framework(FlowError.stepWaitWithoutCaller(link: link)), &staging, &turn)
                return .ended
            }
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            // A signal flow's `.wait`: refused before the answer and the owed effects are staged,
            // above; reached here only by `waitInSignalFlowStagedFirst`, after them.
            if signalFlow {
                exit(record, id, .framework(FlowError.waitInSignalFlow(link: link)), &staging, &turn)
                return .refused
            }
            retireInFlight(&record, &staging)
            applyTimer(.clear, &record, &staging)
            parkAtGate(&record, id, key, .budget(timeout), &staging, &turn)
            return .ended
        case .open(let value):
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            retireInFlight(&record, &staging)
            applyTimer(.clear, &record, &staging)
            record.value = (value as? any FlowInstanceStamped)?.stamped(id) ?? value
            record.runs = 0
            record.link += 1
            return .opened
        case .exit(let end):
            // The removal retires the request in flight with the key (the commit's removed loop).
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            endStep(&record, id, end, &staging, &turn)
            return .ended
        case .exitAbandoning(let end, let ask, let payload, let deadline):
            staging.owes.append(contentsOf: owes)
            staging.endingKeys.append(contentsOf: endingKeys)
            let declared = Self.flowDefinitions(turn.behavior)[record.definition]
            if deadline != nil, rule(.deadlinesBeforeCheck) { _ = turn.now }
            staging.abandoned.append((id, link, FlowCall(definition: record.definition, link: link, ask: ask, payload: payload.value,
                                                         owner: declared.owner, name: declared.name), deadline))
            endStep(&record, id, end, &staging, &turn)
            return .ended
        }
    }

    /// A step's exit: `.done` answers a still-unanswered caller with the value; `.failed` takes
    /// `onFailure`. A timer still armed is dropped with the key.
    mutating func endStep(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ end: FlowStepEnd,
                          _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        switch end {
        case .done(let value):
            record.value = value
            exit(record, id, .done, &staging, &turn)
        case .failed(let error):
            exit(record, id, .failure(error), &staging, &turn)
        }
    }

    /// A link's decision refused: the instance exits with `onFailure`. A refusal in the commit's
    /// step (at `commitStepStart` or later) is one a `repliesThroughHost` flow hands to its host.
    mutating func refuse(_ record: FlowRecord<Self>, _ id: FlowInstanceID, _ refusal: any Error,
                         _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        // `decide`'s checks on a link's owes and ended keys (#1679, #1733 MF2): the framework's
        // answer, not a refusal, so neither `onFailure` nor the commit step's refusals see it.
        if let framework = refusal as? FlowError {
            switch framework {
            case .owesOutsideCommit, .endingKeysOutsideCommit, .endingKeysEngineKey:
                exit(record, id, .framework(framework), &staging, &turn)
                return
            default:
                break
            }
        }
        if let start = Self.flowDefinitions(turn.behavior)[record.definition].commitStepStart, record.link >= start {
            staging.commitStepRefusals.insert(id)
        }
        exit(record, id, .failure(refusal), &staging, &turn)
    }

    /// An instance ends: its exit's answer, its holds, its fence and its key (§4.6).
    /// `place`: where the instance was, when the caller consumed its event before the exit
    /// (the record no longer shows it); nil reads it from the record.
    mutating func exit(_ record: FlowRecord<Self>, _ id: FlowInstanceID, _ kind: FlowExitKind,
                       _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>, at place: FlowPlace? = nil) {
        if staging.hasRemoved(id) {
            flows.endedTwice += 1
            return
        }
        // The host's definitions are read only by an exit that runs one of their bodies: a
        // recorded failure, a framework answer and a finished flow have their answer already (D48).
        // Before a body, the host's check (#1263 r2, MF3): an entry on a land that failed outside
        // its check still runs its links (the final check settles them, D27), but no exit
        // callback, which a settlement can't take back.
        switch kind {
        case .drain, .superseded, .cancelled, .failure: noteHostFailure(turn.behavior)
        case .done, .framework: break
        }
        let answer: FlowExit<any FlowValue>
        if let failure = flows.landFailure {
            answer = .failed(FlowError.landFailed(failure, at: place ?? record.place))
        } else {
            switch kind {
            case .done: answer = .done(record.value)
            case .framework(FlowError.landFailed(let failure, nil)):
                // `landFailedExit` is built before the record is at hand: the place goes in here.
                answer = .failed(FlowError.landFailed(failure, at: place ?? record.place))
            case .framework(let error): answer = .failed(error)
            case .drain, .superseded, .cancelled, .failure:
                let definition = Self.flowDefinitions(turn.behavior)[record.definition]
                FlowTripwire.userCode("an exit body")
                switch kind {
                case .drain: answer = definition.onDrain(self, record.link)
                case .superseded: answer = definition.onSuperseded(self, record.link)
                case .cancelled: answer = definition.onCancelled(self, record.link)
                case .failure(let error): answer = definition.onFailure(self, record.link, error)
                case .done, .framework: preconditionFailure("#954 flow engine: an exit with its answer reached the bodies")
                }
            }
        }
        #if DEBUG
        // Staged: the line is the commit's, so an exit that a settlement drops leaves none.
        staging.exitLog.append("\(id) \(flows.landFailure == nil ? kind.label : "framework(landFailed)")")
        #endif
        // Only the commit step's answers go to the host (Review r1 on #1260): the flow's `.done`,
        // and a decision's refusal in the entry that runs the commit (`commitStepStart`). A
        // worker's failure, a gate's bound and every other exit are sent as before, whatever
        // `onFailure` maps them to.
        let commitStepAnswer: Bool = switch kind {
        case .done: true
        case .failure: staging.commitStepRefusals.contains(id)
        case .drain, .superseded, .cancelled, .framework: false
        }
        if let caller = record.caller, staging.returnsHandoffs, flows.landFailure == nil, commitStepAnswer,
           Self.flowDefinitions(turn.behavior)[record.definition].repliesThroughHost {
            // The host answers it after its drain, in this step (plan §7.5).
            staging.handoffs.append(FlowHandoff(caller: caller, reply: answer))
        } else if let caller = record.caller {
            switch answer {
            case .done(let value): staging.replies.append((caller, .success(Self.flowReply(value))))
            case .refused(let error), .failed(let error): staging.replies.append((caller, .failure(error)))
            }
        }
        // #1736 §5.4 tier 1: a callerless instance owing a reply that no committed step has
        // sent. Whether this step's own owes reply to it is the commit's to read (Review's must).
        if record.caller == nil, let token = record.replyToken, !record.replySpent, !mutant(.exitSkipsTerminalReply) {
            if staging.returnsHandoffs, flows.landFailure == nil, commitStepAnswer, !mutant(.conversationAnswerOff),
               Self.flowDefinitions(turn.behavior)[record.definition].repliesThroughHost {
                // #1746 §6.2: the host answers after its drain (the join admits between the
                // commit and the answer), as it answers a caller. Handed over: the engine owes
                // nothing more for the token.
                staging.handoffs.append(FlowHandoff(conversation: token, reply: answer))
            } else if !kind.isFramework, !mutant(.conversationAnswerOff),
                      let owe = Self.flowConversationAnswer(token: token, flow: Self.flowDefinitions(turn.behavior)[record.definition].name, answer) {
                // The instance's own outcome answers it: a value, or a refusal with its reason.
                staging.conversationAnswers.append((token, owe))
            } else {
                // The engine's own exits, which run no exit body, keep the terminal reply.
                staging.terminalReplies.append((token, Self.conversationEnd(kind)))
            }
        }
        staging.writes.removeValue(forKey: id)
        staging.remove(id, record)
    }

    /// Why an exit ended a conversation's replier without its reply.
    static func conversationEnd(_ kind: FlowExitKind) -> ConversationEnd {
        switch kind {
        // A done exit answers with its value (#1746 §6.2) unless the host has no answer to owe.
        case .done: .ended
        case .drain: .drained
        case .failure: .failed
        case .superseded, .cancelled, .framework: .ended
        }
    }

    /// The supersede walk's part 1 (Q-5b-1, plan rev 0.5.3 §4.3): for each claim this step
    /// stages, the older live instance its fence names exits through `onSuperseded`, with its
    /// own wait picked for the commit to take. The commit ends it as any staged exit: the claim
    /// moves the fence, the removal retires its request, ends its key and releases its holds. A
    /// failed final check drops the staging, so the older instance stays parked as it was. An
    /// instance whose `.inputTurn` result is appended ends here too (Q-5b-2 = A, 2026-12-10).
    mutating func endSupersededByClaims(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        guard rule(.supersedeWalk), !staging.isEndStep else { return }
        for (scope, id) in staging.claims {
            guard let older = flows.latest[scope], older != id,
                  // An instance this step already ends (its own exit, or a claim before this one).
                  !staging.hasRemoved(older),
                  let record = staging.writes[older] ?? flows.records[older],
                  // Q-5b-2 = A (2026-12-10): an appended `.inputTurn` result is ended here too;
                  // its input turn finds no record (`unmatchedInputTurns`).
                  record.inputTurn == nil || !mutant(.supersedeSkipsInputTurn) else { continue }
            if let own = ownWait(record, &turn) { staging.takes.append(own) }
            exit(record, older, .superseded, &staging, &turn)
            if mutant(.supersedeEndsInPartOne) {
                for hold in record.acquired { flowReleaseAcquired(hold, of: older, call: record.call) }
                flows.records.removeValue(forKey: older)
                turn.end(Self.flowKey(older))
            }
        }
    }
}

// MARK: - Parts 2 and 3: the final check, then the commit or the settlement

extension FlowHost {
    mutating func finishStep(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        assert(staging.returnsHandoffs || staging.handoffs.isEmpty, "#954 F: a handoff staged by an entry that returns none")
        // Fail-stop: a recorded failure settles the step, whatever the check reads now, and it
        // is read first: nothing else of the step runs after it (D48).
        let trustsCheck = mutant(.finishTrustsCheck) || (staging.isRelease && mutant(.releaseTrustsCheck))
        let recorded = rule(.failStop) && !trustsCheck ? flows.landFailure : nil
        #if DEBUG
        // Part 1: the lost-wait check stages a framework exit, so it runs before the final
        // check. Not after a recorded failure: the end's walk owns every instance from then on,
        // and what the journal holds is dropped.
        // (The settlement that follows a recorded failure stops the check: `settle`.)
        if recorded == nil { endLostWaits(&staging, &turn) }
        #endif
        // Part 1: the supersede walk stages `onSuperseded`, user code, so it runs before the
        // final check; the commit ends the instance. Not after a recorded failure (D48).
        if recorded == nil, !mutant(.supersedeAfterCheck) { endSupersededByClaims(&staging, &turn) }
        // Rule off (rev 0.3.3): a release commits without a check.
        let checks = !staging.isRelease || rule(.settleClearsEvents)
        // Read again after part 1: the walk's exit reads the host's check before its body and
        // may have recorded a failure (#1263 r3), which settles the step whatever the check
        // reads now.
        let recordedAfterWalk = rule(.failStop) && !trustsCheck ? flows.landFailure : nil
        if recordedAfterWalk == nil, checks { Self.flowTakeBeforeFinalCheck(&turn) }
        if mutant(.endingKeysBeforeFinalCheck) {
            for key in staging.endingKeys where turn.isLive(key) { turn.end(key) }
        }
        let failure = recordedAfterWalk ?? (checks ? flowFinalCheck(turn.behavior) : nil)
        // D48's one exception (F5-core): on a failed land, a step whose staging touched the
        // host's teardown instance and no other commits instead of settling, whatever its entry
        // (a release that takes the teardown's wait is a host input's step). The failure is
        // still recorded, first cause kept, and every other step's writes still drop. A step
        // that touched the teardown and another instance is a host's mistake.
        let teardownCommits = failure != nil && teardownStepCommits(staging)
        // The host reads it after the entry returns (plan §7.5): a settled step's links wrote
        // the host's frame too, and the host drops those writes. Each entry runs one
        // `finishStep`, and every entry that takes a frame clears it first. A teardown's step
        // isn't settled, so its frame's outputs (its requests) leave the step.
        flows.stepSettled = failure != nil && !teardownCommits
        // Part 3, from the check to the end of the commit or the settlement: user code traps
        // (D27's tripwire, #1239).
        FlowTripwire.committing {
            if let failure, !teardownCommits {
                settle(&staging, failure, &turn)
            } else {
                if let failure {
                    recordFailure(failure)
                    #if DEBUG
                    stopLostWaitCheck(&turn)
                    #endif
                }
                // D27: the commit runs no injected code. It files its waits without their
                // diagnostic and reads no clock (part 1 took the sample); the witness counts a
                // commit that did.
                let sampled = turn.core.hasSampledClock
                if mutant(.supersedeAfterCheck) { endSupersededByClaims(&staging, &turn) }
                commit(&staging, &turn)
                if !sampled, turn.core.hasSampledClock { flows.commitClockReads += 1 }
            }
        }
        // The waits this step filed, reported once the commit is done.
        let reports = flows.waitsToReport
        flows.waitsToReport = 0
        for _ in 0..<reports { turn.core.onDiagnostic?(.barrierWait) }
    }

    /// Whether a step on a failed land commits (F5-core): it touched the teardown instance and
    /// no other. Stops the process when it touched both.
    func teardownStepCommits(_ staging: FlowStaging<Self>) -> Bool {
        let touched = staging.touched
        let teardowns = touched.filter { id in
            if let record = staging.writes[id] ?? flows.records[id] { return record.isTeardown }
            return staging.removed.contains { $0.0 == id && $0.1.isTeardown }
        }
        guard !teardowns.isEmpty else { return false }
        precondition(teardowns.count == touched.count,
                     "#954 flow engine: a step on a failed land touched the teardown and \(touched.count - teardowns.count) other instance(s) (F5-core, rule a)")
        return true
    }

    #if DEBUG
    /// The lost-wait check stops for good (the end's step, a recorded failure): nothing is
    /// watched from here on, and nothing it journaled is kept.
    func stopLostWaitCheck(_ turn: inout Turn<Self>) {
        turn.core.rt.watchedBarriers.removeAll()
        turn.core.rt.barrierRemovals.removeAll()
        turn.core.rt.barrierRemovalsHeld.removeAll()
    }

    /// D36's tripwire, debug builds only, in part 1 of every engine step: an instance on record
    /// as parked whose registration left the core's table, and that no step of the engine took
    /// or ended, lost its wait outside the engine (a host's `Turn.release(where:)` on a shared
    /// key, or a `handleWaitEnded` that didn't forward). A released wait steps no hook, so
    /// nothing else can see it. The instance ends here with `FlowError.waitLost`, a framework
    /// exit staged in part 1; in a step that settles the exit is dropped and the instance waits
    /// for the land's end, counted once.
    ///
    /// It reads the core's journal of removed registrations instead of walking the table. The
    /// engine watches each wait it files, so only a flow's wait is journaled (a host's own
    /// removals leave nothing), and each removal is read by its ID when it is journaled and
    /// not again while it is held for its hook: a step costs what changed since the last one,
    /// and nothing when nothing did. It compares the
    /// framework's numbers only.
    mutating func endLostWaits(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        // The end's walk ends every instance: nothing is lost from here on, and the check
        // stops for good.
        if staging.isEndStep {
            stopLostWaitCheck(&turn)
            return
        }
        if turn.core.rt.barrierRemovals.isEmpty { return }
        var removals: [(BarrierRegistrationID, BarrierPayload)] = []
        swap(&removals, &turn.core.rt.barrierRemovals)
        guard flows.rules == .all, flows.mutations.isEmpty else {
            turn.core.rt.barrierRemovalsHeld.removeAll()
            return
        }
        flows.lostWaitLooks += removals.count
        var lost: [FlowInstanceID] = []
        for (registration, payload) in removals {
            // Only a removal of the registration a record still names can be a loss: a wait the
            // engine took or ended has its serial cleared or its record removed, and a wait
            // filed again has another serial.
            guard let id = payload.flow, let record = flows.records[id],
                  record.waiter == registration.caller, record.waitSerial == registration.serial,
                  !record.awaitingEnd, !record.resumeQueued else { continue }
            // Not decided yet. Its hook hasn't returned (the hook comes, and `flowWaitEnded`
            // ends the wait there): held aside, and the hook's step hands it back, so no step
            // before that reads it again. Or this step has the instance in hand: read again at
            // the next step.
            if turn.core.rt.settling[registration.caller] != nil {
                turn.core.rt.barrierRemovalsHeld[registration.caller, default: []].append((registration, payload))
                continue
            }
            // (`consumedWaits` holds this step's own event at most here: the losses found by
            // this loop are appended after it.)
            if staging.writes[id] != nil || staging.hasRemoved(id) || staging.consumedWaits.contains(id) {
                turn.core.rt.barrierRemovals.append((registration, payload))
                continue
            }
            lost.append(id)
        }
        // Empty on a correct host; only what was found is ordered.
        for id in lost.sorted() {
            guard var record = flows.records[id] else { continue }
            flows.lostWaits += 1
            // Its wait is consumed: a step that settles clears it and marks the instance
            // `awaitingEnd`, so it is counted once and the end's walk answers it.
            staging.consumedWaits.append(id)
            record.waitKey = nil
            record.waitSerial = nil
            record.waitDeadline = nil
            exit(record, id, .framework(FlowError.waitLost(link: record.link)), &staging, &turn)
        }
    }
    #endif

    /// A gate's `.wait` or `.wait(until:)`: the caller parks on `key`, filed in the commit
    /// (D27: the deadline taken from the batch's sample, before the check), or in part 1 with
    /// the rule off.
    mutating func parkAtGate(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ key: BarrierKey,
                             _ gateLimit: FlowGateWaitLimit, _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        guard let caller = record.waiter else {
            // A flow with nobody to answer (no caller and no reply token, the erased
            // `flowBegin`): nobody can be parked, so the instance ends (#1746 §6.2).
            flows.mismatches += 1
            exit(record, id, .framework(FlowError.noCaller(link: record.link)), &staging, &turn)
            return
        }
        record.waitKey = key
        // The gate's body just ran, so the host's code may: the key counts the commits left for
        // later are applied here, and stay bounded by a step's.
        turn.core.rt.settleBarrierCounts()
        let timeout: Duration?
        let absolute: WaitLimit?
        switch gateLimit {
        case .budget(let budget):
            timeout = budget
            absolute = nil
        case .until(let instant):
            // The instant is the deadline at every park: no budget, so a re-park keeps it.
            timeout = nil
            absolute = .until(instant)
            record.waitTimeout = nil
            record.waitDeadline = instant
        }
        if rule(.stageUntilCommit), !mutant(.waitsFiledEagerly) {
            // D27: the filing's expiry check (`deadline <= now`) reads the batch's clock sample,
            // so it is taken here, before the check, for an absolute wait too (`freshLimit` takes
            // it for a budget); the commit then reads it cached.
            if absolute != nil, rule(.deadlinesBeforeCheck) { _ = turn.now }
            let staged = absolute ?? (rule(.deadlinesBeforeCheck) ? freshLimit(&record, timeout, &turn) : nil)
            staging.waits.append((id, caller, key, timeout, staged))
        } else {
            // Rule off or mutant: filed in part 1 (an ended core's refusal isn't handled here).
            let filed = absolute ?? freshLimit(&record, timeout, &turn)
            _ = fileWait(&record, id, caller, key, filed, &turn)
        }
        staging.writes[id] = record
    }

    /// A gate's fresh wait: its budget, and its absolute deadline from the batch's `now`.
    mutating func freshLimit(_ record: inout FlowRecord<Self>, _ timeout: Duration?, _ turn: inout Turn<Self>) -> WaitLimit? {
        record.waitTimeout = timeout
        guard let timeout else {
            record.waitDeadline = nil
            return nil
        }
        let deadline = TurnInstant(nanoseconds: TurnCore<Self>.saturatingDeadline(turn.now.nanoseconds, timeout))
        record.waitDeadline = deadline
        return .until(deadline)
    }

    /// Files `request` for the instance's key. False: the core refused it, because the key
    /// never started or is gone (a begin that stepped after `endAll`).
    mutating func fileRequest(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ link: Int,
                              _ request: FlowCall, _ deadline: Duration?, _ turn: inout Turn<Self>) -> Bool {
        guard let generation = record.generation else { return false }
        flows.nextFiling += 1
        let seam = FlowSeam(instance: id, generation: generation, link: link, filing: flows.nextFiling)
        guard let filed = turn.request(Self.flowEffect(seam, request), for: Self.flowKey(id), deadline: deadline) else { return false }
        record.inFlight = filed
        flows.inFlight[filed] = seam
        return true
    }

    /// A filing the ended core refused: the instance can neither park nor resume, so it ends
    /// here, in the commit, with the framework's `landClosed` and no exit body, and its holds and
    /// fence are released. A backstop: `flowBegin` answers a begin on an ended core before any
    /// link runs, and the end's walk ends every other instance, so no filing reaches an ended
    /// core today.
    /// #1637 E1: files the requests `id`'s exit abandoned and retires each at once. A filing the
    /// core refuses (an ended key, an ended core) drops it: nobody waits on an abandoned request,
    /// and the exit answered the instance's caller.
    mutating func fileAbandoned(_ id: FlowInstanceID, _ record: FlowRecord<Self>,
                                _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        guard staging.abandoned.contains(where: { $0.0 == id }) else { return }
        var filing = record
        // A begun instance's removed record has no generation yet (the commit stamps only the
        // staged writes): its key's, started earlier in this commit.
        if filing.generation == nil { filing.generation = turn.generation(of: Self.flowKey(id)) }
        for (owner, link, request, deadline) in staging.abandoned where owner == id {
            filing.inFlight = nil
            guard fileRequest(&filing, id, link, request, deadline, &turn), let filed = filing.inFlight,
                  let seam = flows.inFlight.removeValue(forKey: filed) else {
                flows.abandonedUnfiled += 1
                continue
            }
            retire(filed, seam, &turn)
            witness(.retiredBy, "\(filed) abandoned")
        }
    }

    /// #1637 PR 1b: an instance leaves the table with its queued signals unrun: dropped and
    /// counted, once, where its record is removed.
    mutating func noteDroppedSignals(_ record: FlowRecord<Self>) {
        if !mutant(.droppedSignalsUncounted) { flows.signalsDropped += record.signals.count }
    }

    mutating func closeUnfiled(_ record: FlowRecord<Self>, _ id: FlowInstanceID,
                               _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        flows.unfiledClosed += 1
        for hold in record.acquired {
            flowReleaseAcquired(hold, of: id, call: record.call)
            witness(.acquiresReleased, "\(id) \(hold)")
        }
        if let scope = record.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
        noteDroppedSignals(record)
        flows.records.removeValue(forKey: id)
        witness(.exitLog, "\(id) framework(landClosed)")
        if let caller = record.caller { staging.replies.append((caller, .failure(FlowError.landClosed(at: record.place)))) }
        // #1736 §5.4 tier 1: this runs in the commit, after its owes went to the core, and the
        // record is the committed one, so its `replySpent` already counts this step's replies.
        if record.caller == nil, let token = record.replyToken, !record.replySpent, !mutant(.exitSkipsTerminalReply),
           let owe = Self.flowTerminalReply(token: token, end: .ended) {
            turn.owe(owe)
        }
    }

    /// Files a gate's wait with `limit`, through the core's path that reports nothing (D27: the
    /// engine reports it after the commit). A wake's re-filing passes the deadline the wait had.
    /// False: the ended core refused the wait (`.refused(_, .ended)`), and the caller closes the
    /// instance (`closeUnfiled`).
    mutating func fileWait(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ caller: InputID,
                           _ key: BarrierKey, _ limit: WaitLimit?, refiling: Bool = false, _ turn: inout Turn<Self>) -> Bool {
        switch limit {
        case .until(let deadline): witness(.waitLimits, "\(id) until \(deadline.nanoseconds / 1_000_000_000)s")
        case .budget(let budget): witness(.waitLimits, "\(id) budget \(budget.components.seconds)s")
        case nil: witness(.waitLimits, "\(id) none")
        }
        let failed: FlowWaitFailure
        // `countsLater`: the commit files here, and the key's count would hash the host's key (D47).
        switch turn.registerWait(caller, on: key, holding: FlowWait.flow(id), limit: limit, countsLater: true,
                                 mintedWaiter: record.caller == nil) {
        case .waiting:
            // The registration just made: the record names it from here on.
            record.waitSerial = turn.core.rt.lastBarrierSerial
            #if DEBUG
            // The lost-wait check watches this registration: its removal is journaled, whoever
            // removes it (`endLostWaits`).
            if flows.rules == .all, flows.mutations.isEmpty { turn.core.rt.watchedBarriers.insert(turn.core.rt.lastBarrierSerial) }
            #endif
            flows.waitsToReport += 1
            return true
        case .refused(_, .ended):
            return false
        case .refused(_, .cancelled) where refiling && rule(.waitKeepsItsOutcome) && rule(.oneTerminalPerRequest):
            failed = .refusedAtRefiling
        case .refused:
            failed = .refused
        case .expired:
            failed = .expired
        }
        // Mapped in the resume's step (§4.5's table): the exit is user code.
        record.waitFailed = failed
        record.waitKey = nil
        record.waitSerial = nil
        record.waitDeadline = nil
        record.resumeQueued = true
        turn.queue(Self.flowResumeInput(id), behind: Self.flowKey(id))
        return true
    }

    /// Part 3: framework code only.
    mutating func commit(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        flows.commits += 1
        for id in staging.begun where rule(.stageUntilCommit) {
            turn.start(Self.flowKey(id))
        }
        // #1736: the replies this step commits (Review's must: `replySpent` is written here,
        // from what commits, never from what a round staged).
        let repliedTokens = Self.flowReplyTokens(staging.owes)
        for (id, var record) in staging.writes {
            if record.generation == nil { record.generation = turn.generation(of: Self.flowKey(id)) }
            if let token = record.replyToken, repliedTokens.contains(token), !mutant(.replySpentNotPersisted) { record.replySpent = true }
            staging.writes[id] = record
        }
        // #1736 §5.4 tier 1: the ended instances whose reply this step doesn't commit owe the
        // terminal one, after the step's own owes.
        for (token, owe) in staging.conversationAnswers where !repliedTokens.contains(token) {
            staging.owes.append(owe)
        }
        // #1746 (Review): a conversation handed to its host whose token this step's own owes
        // already reply to would be answered twice. The owes stand; the handoff is dropped and
        // counted (`doubleAnswersRefused`), a host bug the count makes visible.
        if !repliedTokens.isEmpty, !mutant(.handoffKeepsRepliedToken) {
            let before = staging.handoffs.count
            staging.handoffs.removeAll { handoff in
                if case .conversation(let token) = handoff.target { repliedTokens.contains(token) } else { false }
            }
            flows.doubleAnswersRefused += before - staging.handoffs.count
        }
        for (token, end) in staging.terminalReplies where !repliedTokens.contains(token) {
            if let owe = Self.flowTerminalReply(token: token, end: end) {
                staging.owes.append(owe)
            } else {
                // Only a `ConversationReplier` begins with a token, and its terminal reply isn't optional.
                assertionFailure("#1741 flow engine: a token-bearing instance on a host with no terminal reply")
            }
        }
        for (scope, id) in staging.claims { flows.latest[scope] = id }
        for (id, hold, _) in staging.provisionalAcquires where staging.writes[id] != nil {
            staging.writes[id]?.acquired.append(hold)
        }
        for (request, _) in staging.consumedRequests { flows.inFlight.removeValue(forKey: request) }
        for (sequence, _) in staging.consumedInputTurns { flows.inputTurns.removeValue(forKey: sequence) }
        #if DEBUG
        for line in staging.exitLog { flows.noteWitness(.exitLog, line) }
        #endif
        // The waits part 1 picked, taken by their registrations alone (D47): the walk's are
        // every instance's own, a wake's the ones on its key (the others are parked again
        // below), a release's the ones its predicate matched. The flows' waits only (D36): a
        // host's own waiter stays, on a wake's key for the host to release, and at the end for
        // the driver to end `.ended` through `handleWaitEnded`.
        let taken = turn.take(staging.takes)
        if staging.isRelease {
            for wait in taken {
                guard let id = wait.payload.flow, var record = flows.records[id] else { continue }
                record.waitKey = nil
                record.waitSerial = nil
                record.waitDeadline = nil
                // (An instance that waits for the land's end has no wait to take: the
                // settlement that marked it consumed its wait.)
                record.resumeQueued = true
                record.releasedCancelled = wait.cancelled
                flows.records[id] = record
                turn.queue(Self.flowResumeInput(id), behind: Self.flowKey(id))
            }
        }
        for (id, record) in staging.removed {
            // Holds: the record's, and the ones this step's applies took for it.
            for hold in record.acquired + staging.provisionalAcquires.filter({ $0.0 == id }).map(\.1) {
                flowReleaseAcquired(hold, of: id, call: record.call)
                witness(.acquiresReleased, "\(id) \(hold)")
            }
            if let scope = record.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
            // MF-2: the walk is the request's terminal transition. Rev 0.3.3 left the request
            // in flight for its `.keyEnded` abandonment to move.
            let walkRetires = rule(.oneTerminalPerRequest)
            if let request = record.inFlight, walkRetires || !staging.isEndStep {
                let keeps = staging.isEndStep && mutant(.walkKeepsInFlight)
                if let seam = keeps ? flows.inFlight[request] : flows.inFlight.removeValue(forKey: request) {
                    retire(request, seam, &turn)
                    witness(.retiredBy, "\(request) \(staging.isEndStep ? "walk" : "exit")")
                }
            }
            if let sequence = record.inputTurn { flows.inputTurns.removeValue(forKey: sequence) }
            // #1637 E1: file, retire, end the key, drop the record. An abandoned request needs
            // the live key to file; the key's end then launches its worker cancelled (P20).
            if !mutant(.abandonedAfterKeyEnd) { fileAbandoned(id, record, &staging, &turn) }
            noteDroppedSignals(record)
            flows.records.removeValue(forKey: id)
            turn.end(Self.flowKey(id))
            if mutant(.abandonedAfterKeyEnd) { fileAbandoned(id, record, &staging, &turn) }
        }
        for (id, record) in staging.writes { flows.records[id] = record }
        // #1637: the requests a step round retired: moved to `retiring` and cancelled before this
        // step's own filings (its worker is cancelled; its result comes back late).
        for (id, request) in staging.retires {
            guard let seam = flows.inFlight.removeValue(forKey: request) else { continue }
            retire(request, seam, &turn)
            turn.cancel(request)
            witness(.retiredBy, "\(request) step \(id)")
        }
        for id in staging.timerClears where flows.records[id]?.timerAt == nil {
            turn.core.rt.dropTimer(of: Self.flowKey(id))
        }
        // #1637, #546 B3-1c 0a: what the committed rounds owe joins the core's owed list, in
        // commit order; the entry's end hands it to the host's `runOwed`. A settled or
        // fail-stopped step never reaches here, so its rounds' commands are dropped.
        // #1679: the keys the committed rounds end, here with the owes, before this step's own
        // filings below, so an end can't cancel what the same commit files. A key a walk or
        // another end already closed is skipped: `Turn.end` on a dead key would still note a
        // scope end. A settled step never reaches here, so its ends are dropped.
        #if DEBUG
        if mutant(.endingKeysOneStepLate) {
            let late = flows.lateEndingKeysForMutant
            flows.lateEndingKeysForMutant = staging.endingKeys
            for key in late where turn.isLive(key) { turn.end(key) }
        } else if !mutant(.endingKeysBeforeFinalCheck) {
            for key in staging.endingKeys where turn.isLive(key) { turn.end(key) }
        }
        #else
        for key in staging.endingKeys where turn.isLive(key) { turn.end(key) }
        #endif
        for command in staging.owes { turn.owe(command) }
        for (id, link, request, deadline) in staging.requests {
            guard var record = flows.records[id] else { continue }
            if fileRequest(&record, id, link, request, deadline, &turn) {
                flows.records[id] = record
            } else {
                closeUnfiled(record, id, &staging, &turn)
            }
        }
        for (id, at) in staging.timers {
            guard let record = flows.records[id] else { continue }
            // `Turn.timer` does nothing on a key that isn't live, and the instance would stay
            // parked: one whose key never started ends here, as a refused filing does. The end's
            // walk ends the key, which drops the timer.
            if turn.isLive(Self.flowKey(id)) {
                turn.timer(at: at, for: Self.flowKey(id), Self.flowTimerInput(id, at: at))
            } else {
                closeUnfiled(record, id, &staging, &turn)
            }
        }
        for (id, caller, key, timeout, limit) in staging.waits {
            guard var record = flows.records[id] else { continue }
            // Rule off: the deadline is computed here, which reads the clock in the commit.
            let filed = limit ?? freshLimit(&record, timeout, &turn)
            if fileWait(&record, id, caller, key, filed, &turn) {
                flows.records[id] = record
            } else {
                closeUnfiled(record, id, &staging, &turn)
            }
        }
        // Only a wait this commit took is filed again.
        let takenCallers = staging.rewaits.isEmpty ? [] : Set(taken.map(\.caller))
        for id in staging.rewaits {
            guard var record = flows.records[id], let caller = mutant(.rewaitReadsCaller) ? record.caller : record.waiter,
                  let key = record.waitKey,
                  takenCallers.contains(caller) else { continue }
            // MF-2: the original absolute deadline, with no remaining-time subtraction.
            let limit: WaitLimit?
            if !rule(.waitKeepsItsOutcome) {
                limit = nil
            } else if mutant(.rewaitFullTimeout) {
                limit = record.waitTimeout.map { .budget($0) }
            } else if mutant(.rewaitEarliestDeadline) {
                limit = staging.rewaits.compactMap { flows.records[$0]?.waitDeadline }.min().map { .until($0) }
            } else {
                limit = record.waitDeadline.map { .until($0) }
            }
            if fileWait(&record, id, caller, key, limit, refiling: true, &turn) {
                flows.records[id] = record
            } else {
                closeUnfiled(record, id, &staging, &turn)
            }
        }
        for (sequence, id) in staging.inputTurns {
            flows.inputTurns[sequence] = id
            flows.records[id]?.inputTurn = sequence
            flowAppendInputTurn(sequence)
        }
        for (caller, answer) in staging.replies { turn.reply(to: caller, answer) }
    }

    /// A failed final check (§4.8): nothing commits, and no exit body runs from here on.
    /// It drops the step's handoffs and staging only: a link body's writes to the model stay.
    /// So the host owns dropping work a link owed it in that step (rule 6; #1413, #1414).
    mutating func settle(_ staging: inout FlowStaging<Self>, _ failure: String, _ turn: inout Turn<Self>) {
        flows.settlements += 1
        staging.handoffs.removeAll()
        recordFailure(failure)
        #if DEBUG
        // The lost-wait check doesn't run after a recorded failure: its watches and its lists
        // go here, so what ends between this step and the land's end leaves nothing behind.
        stopLostWaitCheck(&turn)
        #endif
        // The provisional holds reached no record: released here.
        for (id, hold, call) in staging.provisionalAcquires {
            flowReleaseAcquired(hold, of: id, call: call)
            witness(.acquiresReleased, "\(id) \(hold)")
        }
        guard rule(.settleOnFailedCheck) else { return }
        // MF-3: the events this step consumed won't come again, so each instance waits for the
        // land's end, with no request, input turn, resume or wait left on record.
        let clears = rule(.settleClearsEvents)
        for (request, id) in staging.consumedRequests {
            flows.inFlight.removeValue(forKey: request)
            flows.records[id]?.inFlight = nil
            flows.records[id]?.awaitingEnd = true
        }
        for (sequence, id) in staging.consumedInputTurns where !mutant(.settleSkipsInputTurns) {
            flows.inputTurns.removeValue(forKey: sequence)
            flows.records[id]?.inputTurn = nil
            flows.records[id]?.awaitingEnd = true
        }
        for id in staging.consumedResumes {
            if clears, !mutant(.settleKeepsResumeFlags) {
                flows.records[id]?.resumeQueued = false
                flows.records[id]?.waitFailed = nil
            }
            flows.records[id]?.awaitingEnd = true
        }
        for id in staging.consumedTimers {
            flows.records[id]?.timerAt = nil
            flows.records[id]?.awaitingEnd = true
        }
        // #1637 PR 1b: the signals the step ran are consumed and the ones it queued stay queued,
        // as the step's other events are consumed: the land's end then drops (and counts) only
        // what never ran. Its other writes drop.
        for (id, staged) in staging.writes where flows.records[id] != nil { flows.records[id]?.signals = staged.signals }
        for (id, staged) in staging.removed where flows.records[id] != nil { flows.records[id]?.signals = staged.signals }
        for id in staging.consumedWaits {
            if clears {
                flows.records[id]?.waitKey = nil
                flows.records[id]?.waitSerial = nil
                flows.records[id]?.waitDeadline = nil
            }
            flows.records[id]?.awaitingEnd = true
        }
        // A wake's release is part 3's, so a failed wake leaves every wait on its key in place
        // for the end to take; nothing of it is consumed.
        // An instance begun in this step has no record to wait in, and one whose input this
        // step dropped has no event left: each ends here, with the framework's answer (MF-4:
        // the land's failure wins over `landClosed` when the drop's check fails).
        var endsHere = staging.begun.filter { flows.records[$0] == nil }
        if rule(.dropStepOwnsInputTurn) { endsHere += staging.droppedInputTurns }
        for id in endsHere {
            let record = flows.records.removeValue(forKey: id)
            if let record { noteDroppedSignals(record) }
            // D2 (#1637): the caller as it stood at the step's start, so a round that answered
            // and was settled still has it answered here.
            let caller = staging.callersAtStart[id] ?? record?.caller ?? staging.writes[id]?.caller
                ?? staging.removed.first(where: { $0.0 == id })?.1.caller
            // A dropped input turn was at it; a begun instance is where its write left it.
            let place: FlowPlace? = if staging.droppedInputTurns.contains(id), let link = (record ?? staging.writes[id])?.link {
                FlowPlace(link: link, phase: .pendingInputTurn)
            } else {
                (record ?? staging.writes[id])?.place
            }
            if let caller { turn.reply(to: caller, .failure(FlowError.landFailed(failure, at: place))) }
            witness(.exitLog, "\(id) framework(landFailed)")
            for hold in record?.acquired ?? [] {
                if let record { flowReleaseAcquired(hold, of: id, call: record.call) }
                witness(.acquiresReleased, "\(id) \(hold)")
            }
            if let scope = record?.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
            turn.end(Self.flowKey(id))
        }
        guard staging.isEndStep else { return }
        // The end step itself: every instance ends with the framework's answer, its waits are
        // taken (the list part 1 picked, by ID: D47), so the driver ends none of them `.ended`.
        // A host's own waiter isn't the engine's to take (D36): the driver ends it.
        _ = turn.take(staging.takes)
        for id in flows.records.keys.sorted() {
            guard let record = flows.records.removeValue(forKey: id) else { continue }
            noteDroppedSignals(record)
            witness(.exitLog, "\(id) framework(landFailed)")
            if let caller = record.caller { turn.reply(to: caller, .failure(FlowError.landFailed(failure, at: record.place))) }
            for hold in record.acquired {
                flowReleaseAcquired(hold, of: id, call: record.call)
                witness(.acquiresReleased, "\(id) \(hold)")
            }
            if let scope = record.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
            if let request = record.inFlight, let seam = flows.inFlight.removeValue(forKey: request) {
                retire(request, seam, &turn)
                witness(.retiredBy, "\(request) walk")
            }
            if let sequence = record.inputTurn { flows.inputTurns.removeValue(forKey: sequence) }
        }
    }
}

// The table and its record are plain data when the host's barrier key is: the carried value is
// (`FlowValue`). Written by hand, as this module's other conformances are, with the field
// checks `@PlainData` would write, one per stored field: a field added to either is added here.
extension FlowInstanceID: PlainData { package static func _plainDataCheck() {} }
// A flow host's `Key` (#1169): its one field is a `UInt64`, and its `==` and `hash` are synthesized.
extension FlowInstanceID: TurnKey { package static func _turnKeyCheck() {} }
extension FlowScope: PlainData { package static func _plainDataCheck() {} }
extension FlowSeam: PlainData { package static func _plainDataCheck() {} }
// The engine's failure and its place (#546 B3-3d 1c-2c): plain, so a host's model can hold a
// join's failure as data (`JoinEndFailure`). Their cases carry `Int`, `String` and the place.
extension FlowPlace.Phase: PlainData { package static func _plainDataCheck() {} }
extension FlowPlace: PlainData {
    package static func _plainDataCheck() {
        func fields(_ place: FlowPlace) {
            PlainDataCheck.field(place.link)
            PlainDataCheck.field(place.phase)
        }
    }
}
extension FlowError: PlainData { package static func _plainDataCheck() {} }
extension FlowSeamPassage.Entry: PlainData { package static func _plainDataCheck() {} }
extension FlowSeamPassage.Verdict: PlainData { package static func _plainDataCheck() {} }
extension FlowSeamPassage: PlainData {
    package static func _plainDataCheck() {
        func fields(_ passage: FlowSeamPassage) {
            PlainDataCheck.field(passage.instance)
            PlainDataCheck.field(passage.link)
            PlainDataCheck.field(passage.entry)
            PlainDataCheck.field(passage.verdict)
        }
    }
}
extension BarrierSerial: PlainData { @usableFromInline package static func _plainDataCheck() {} }
extension FlowWaitFailure: PlainData { package static func _plainDataCheck() {} }
extension FlowRules: PlainData { package static func _plainDataCheck() {} }
extension FlowMutations: PlainData { package static func _plainDataCheck() {} }

extension FlowRecord: PlainData where M.BarrierKey: PlainData {
    package static func _plainDataCheck() {
        func fields(_ record: FlowRecord<M>) {
            PlainDataCheck.field(record.definition)
            PlainDataCheck.field(record.generation)
            PlainDataCheck.field(record.link)
            PlainDataCheck.field(record.answers)
            PlainDataCheck.existential(record.value)
            PlainDataCheck.existential(record.call)
            PlainDataCheck.field(record.beganUnder)
            PlainDataCheck.field(record.scope)
            PlainDataCheck.field(record.runs)
            PlainDataCheck.field(record.inFlight)
            PlainDataCheck.field(record.waitKey)
            PlainDataCheck.field(record.waitSerial)
            PlainDataCheck.field(record.waitDeadline)
            PlainDataCheck.field(record.waitTimeout)
            PlainDataCheck.field(record.resumeQueued)
            PlainDataCheck.field(record.timerAt)
            PlainDataCheck.field(record.releasedCancelled)
            PlainDataCheck.field(record.waitFailed)
            PlainDataCheck.field(record.inputTurn)
            PlainDataCheck.field(record.acquired)
            PlainDataCheck.field(record.awaitingEnd)
            for signal in record.signals { PlainDataCheck.existential(signal) }
            PlainDataCheck.field(record.signalGroup)
            PlainDataCheck.field(record.tokenWaiter)
            PlainDataCheck.field(record.replySpent)
        }
    }
}

extension FlowTable: PlainData where M.BarrierKey: PlainData {
    package static func _plainDataCheck() {
        func fields(_ table: FlowTable<M>) {
            #if DEBUG
            PlainDataCheck.field(table.rules)
            PlainDataCheck.field(table.mutations)
            PlainDataCheck.field(table.lateEndingKeysForMutant)
            PlainDataCheck.field(table.exitLog)
            PlainDataCheck.field(table.acquiresReleased)
            PlainDataCheck.field(table.retiredBy)
            PlainDataCheck.field(table.waitLimits)
            PlainDataCheck.field(table.seamWitness)
            PlainDataCheck.field(table.seamWitnessDropped)
            PlainDataCheck.field(table.witnessDropped)
            PlainDataCheck.field(table.unmatchedInputTurns)
            #endif
            PlainDataCheck.field(table.mismatches)
            PlainDataCheck.field(table.stepSettled)
            PlainDataCheck.field(table.staleTimers)
            PlainDataCheck.field(table.lostWaits)
            PlainDataCheck.field(table.strayFlowWaits)
            PlainDataCheck.field(table.doubleAnswersRefused)
            PlainDataCheck.field(table.lostWaitLooks)
            PlainDataCheck.field(table.nextInstance)
            PlainDataCheck.field(table.nextFiling)
            PlainDataCheck.field(table.nextInputTurn)
            PlainDataCheck.field(table.records)
            PlainDataCheck.field(table.inFlight)
            PlainDataCheck.field(table.retiring)
            PlainDataCheck.field(table.latest)
            PlainDataCheck.field(table.inputTurns)
            PlainDataCheck.field(table.landFailure)
            PlainDataCheck.field(table.endedTwice)
            PlainDataCheck.field(table.waitEndedForAFlow)
            PlainDataCheck.field(table.lateUnmatched)
            PlainDataCheck.field(table.commits)
            PlainDataCheck.field(table.settlements)
            PlainDataCheck.field(table.commitClockReads)
            PlainDataCheck.field(table.waitsToReport)
            PlainDataCheck.field(table.unfiledClosed)
            PlainDataCheck.field(table.abandonedUnfiled)
            PlainDataCheck.field(table.staleAnswers)
            PlainDataCheck.field(table.wakesConsumed)
            PlainDataCheck.field(table.signalsDropped)
            PlainDataCheck.field(table.signalsRefused)
        }
    }
}

extension TurnActor where M: FlowHost, Self: FlowFenceHost, Self.Access == M.FlowAccess {
    /// Runs a filed request (5d-pre item 4): the `run` of the link `call` names, with its ask and
    /// a `FlowWorker` for `seam`. The host's `perform` calls it for its `flowEffect` and returns
    /// the result as its input for `flowResult`. A throw is a failed result. `behavior` is the
    /// host's, the one its core was made with.
    package nonisolated func flowRun(_ seam: FlowSeam, _ call: FlowCall, behavior: M.Behavior) async -> Result<any FlowValue, any Error> {
        let definitions = M.flowDefinitions(behavior)
        // `fatalError`, so the message names the flow in a release build too.
        guard definitions.indices.contains(call.definition), definitions[call.definition].owner === call.owner,
              definitions[call.definition].name == call.name else {
            let found = definitions.indices.contains(call.definition) ? "flow \(definitions[call.definition].name)" : "no flow"
            fatalError("flowRun: flow \(call.name)'s request was filed by another host's flows (another add); this host has \(found) at index \(call.definition): a call runs only on the host that filed it")
        }
        guard let run = definitions[call.definition].run(at: call.link) else {
            fatalError("flowRun: flow \(call.name) has no request at link \(call.link)")
        }
        let worker = FlowWorker<M>(behavior: behavior, payload: call.payload, fence: FlowFence(host: self, seam: seam))
        let result: Result<any FlowValue, any Error>
        do { result = .success(try await run(call.ask, worker)) } catch { result = .failure(error) }
        // #1266: an act refused for a moved generation makes the completion that refusal, so the
        // result's step ends the instance (an effect not made isn't reported as made), and an
        // act that ran reports its result as usual.
        if let stale = worker.fence.stale.value { return .failure(stale) }
        return result
    }
}

extension TurnActor where M: FlowHost, Self: FlowFenceHost {
    /// `FlowFenceHost`'s fenced act: `flowAct` whose body gets the host's access
    /// (`withAccess`) and answers a value, the check and the body in one segment. `nil`:
    /// refused, or no body ran (a mutant).
    package func flowActIsolated<T: Sendable>(_ seam: FlowSeam, stale: FlowStaleNote?, _ body: @Sendable (borrowing Access) -> T) -> T? {
        var value: T?
        if flowAct(seam, stale: stale, { value = withAccess(body) }) { return value }
        if core.read({ $0.mutant(.refusedActRunsBody) }) { return withAccess(body) }
        return nil
    }

    /// `FlowFenceHost`'s plain act: `flowAct`, with no access. `false`: refused (the body ran
    /// only under a mutant).
    package func flowActPlain(_ seam: FlowSeam, stale: FlowStaleNote?, _ body: @Sendable () -> Void) -> Bool {
        if flowAct(seam, stale: stale, body) { return true }
        if core.read({ $0.mutant(.refusedActRunsBody) }) { body(); return true }
        return false
    }

    #if DEBUG
    /// `flowActIsolated` behind a test's hold: the hold is awaited, then the fence is read.
    package func flowActIsolated<T: Sendable>(_ seam: FlowSeam, stale: FlowStaleNote?, before hold: @Sendable () async -> Void,
                                              _ body: @Sendable (borrowing Access) -> T) async -> T? {
        await hold()
        return flowActIsolated(seam, stale: stale, body)
    }

    /// `flowActPlain` behind a test's hold: the hold is awaited, then the fence is read.
    package func flowActPlain(_ seam: FlowSeam, stale: FlowStaleNote?, before hold: @Sendable () async -> Void, _ body: @Sendable () -> Void) async -> Bool {
        await hold()
        return flowActPlain(seam, stale: stale, body)
    }
    #endif
}

extension TurnActor where M: FlowHost {
    /// A worker's act on this actor for `seam` (D20): the body runs only while the seam is current,
    /// read from the engine's table and from the core's live record (the request still open, the
    /// key still at the seam's generation), since the core closes a request before the step
    /// that updates the table, and a caller between steps can see that gap; and, before the
    /// commit link, only while the caller hasn't cancelled (§4.2 check 4, #1181).
    ///
    /// The worker's contract on `false`: it doesn't act and doesn't retry, and it returns the
    /// request's result input as usual, whose step's seam ends the flow. A refusal leaves an
    /// open request open (the cancel, a superseded scope, a recorded failure), but a stale act
    /// can find its request already closed (a deadline, the key's end). A nil completion is the
    /// engine's backstop on a flow host: `.noResult` ends a live instance in the result seam's
    /// order (#1207), and a closed request's late nil leaves `retiring` (#1213).
    package func flowAct(_ seam: FlowSeam, stale note: FlowStaleNote? = nil, _ body: () -> Void) -> Bool {
        let core = core
        // The cancel is read only for a current seam: after a recorded failure (fail-stop, D48)
        // or once the seam moved on, nothing of the host's (`flowCallerFlag`) runs for the act.
        // #1266: an act writes, so a current seam reads its instance's generation next, at any
        // link, past the commit too (after the fail-stop read, rule 8).
        let (current, stale, cancelled, mirrorOnly, skipsBody) = core.read { machine in
            let request = machine.flowCurrentRequest(seam)
            let stale = request == nil ? nil
                : machine.flows.records[seam.instance].flatMap { machine.staleGeneration($0, core.behavior, pastCommitToo: true) }
            let cancelled = request != nil && stale == nil
                && (machine.flows.records[seam.instance].map { machine.callerCancelled($0, core: core) } ?? false)
            return (request, stale, cancelled, machine.mutant(.actReadsMirrorOnly), machine.mutant(.actSkipsBody))
        }
        guard let request = current else {
            core.staleActsRefused += 1
            return false
        }
        // The act makes the request's effect, so it reads the caller's cancel too (§4.2 check
        // 4, #1181): nothing acts for a cancelled caller. Its request stays open, and the
        // result's seam ends the flow; that seam isn't what answers the caller (a `.cancelsCall`
        // caller's hop may have answered it already). Past the commit link the cancel isn't read.
        if cancelled, !core.read({ $0.mutant(.actIgnoresCancel) }) {
            core.staleActsRefused += 1
            return false
        }
        guard mirrorOnly || (core.rt.open[request] != nil && core.rt.live[M.flowKey(seam.instance)] == seam.generation) else {
            core.staleActsRefused += 1
            return false
        }
        if let stale {
            // The worker's completion carries it (`flowRun`): its result's step ends the instance
            // with the framework's answer, past the commit too, and an accepted act's doesn't.
            // Noted only for a live request: a closed one's completion is late anyway.
            note?.set(stale)
            core.staleActsRefused += 1
            return false
        }
        if skipsBody { return true }
        body()
        return true
    }

    #if DEBUG
    /// `flowAct` behind a test's hold (plan §4.4): the hold is awaited first, and the fence is
    /// read after it, in the same segment as the body. A wait goes before the check it would
    /// otherwise outlive: what lands during the hold (a superseding begin, the land's end) is
    /// read by the fence, and so is a caller's cancel (#1181): its request stays open until the
    /// result's seam, which answers the cancel, but the act doesn't run. Debug builds only:
    /// production acts have no hold.
    package func flowAct(_ seam: FlowSeam, before hold: @Sendable () async -> Void, _ body: @Sendable () -> Void) async -> Bool {
        await hold()
        return flowAct(seam, body)
    }
    #endif
}

/// An engine event a host's input carries (#1238): a parked instance's resume, a flow timer, or
/// a filed request's result. `FlowHost.flowEvent(of:)` reads it; `flowRoute` runs it.
package enum FlowEvent: Sendable {
    case resume(FlowInstanceID)
    case timer(FlowInstanceID, at: TurnInstant)
    case result(FlowSeam, Result<any FlowValue, any Error>)
}

/// A frameless host's entries (plan §7.5): today's spelling, each passing the empty frame on.
extension FlowHost where Frame == FlowNoFrame {
    /// `flowRoute(_:_:_:)` for a frameless host: the entry's result (its handoffs), or nil when
    /// `input` wasn't the engine's (#1637: a frameless host reads what the entry returns, as a
    /// framed one does; the owed commands reach the host's `runOwed`, #546 B3-1c 0a).
    @discardableResult
    package mutating func flowRoute(_ input: Input, _ turn: inout Turn<Self>) -> FlowEntryResult? {
        var frame = FlowNoFrame()
        return flowRoute(input, &frame, &turn)
    }

    @discardableResult
    package mutating func flowBegin(_ definition: Int, caller: InputID?, value: any FlowValue, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(definition, caller: caller, value: value, &frame, &turn)
    }

    @discardableResult
    package mutating func flowBeginTeardown(_ definition: Int, value: any FlowValue, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBeginTeardown(definition, value: value, &frame, &turn)
    }

    package mutating func flowInputTurn(_ sequence: UInt64, _ turn: inout Turn<Self>) {
        var frame = FlowNoFrame()
        flowInputTurn(sequence, &frame, &turn)
    }

    /// #1637 PR 1b: `flowSignal(_:_:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowSignal(_ id: FlowInstanceID, _ signal: any FlowValue, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowSignal(id, signal, &frame, &turn)
    }

    /// #1637 PR 1b: `flowSignal(definition:group:_:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowSignal(definition: Int, group: String, _ signal: any FlowValue, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowSignal(definition: definition, group: group, signal, &frame, &turn)
    }
}

// MARK: - Conversations' repliers (#1736 §5.4, #1741 S3)

/// A flow host that replies in conversations: only such a host begins an instance with a reply
/// token (`flowBegin(_:replyToken:value:…)`), and its terminal reply isn't optional, so every
/// exit the engine makes of a token-bearing instance has a reply to owe (#1741 S3: a default
/// host's nil would have dropped it silently).
package protocol ConversationReplier: FlowHost {
    /// The conversation reply token `command` carries, when it is a reply the host posts through
    /// its `ReplyCreditTable`.
    static func conversationReplyToken(of command: Owed) -> UInt64?
    /// The owed terminal reply for `token` (§5.4 tier 1).
    static func conversationTerminalReply(token: UInt64, end: ConversationEnd) -> Owed
    /// The owed answer for `token`, its instance's own outcome: a value, or a refusal or failure
    /// with its reason (#1746 §6.2). The engine's own exits owe the terminal reply instead.
    /// `flow` is the ended instance's definition, by its name (`FlowDefinition.name`): a host
    /// whose flows answer conversations with one reply type tells them apart by it, not by the
    /// answer's error, which two flows can share (#1767). The engine allows two definitions with
    /// one name, so a host that answers by the name gives its answering flows distinct names.
    static func conversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> Owed
}

extension ConversationReplier {
    package static func flowReplyToken(of command: Owed) -> UInt64? { conversationReplyToken(of: command) }

    package static func flowTerminalReply(token: UInt64, end: ConversationEnd) -> Owed? {
        conversationTerminalReply(token: token, end: end)
    }

    package static func flowConversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> Owed? {
        conversationAnswer(token: token, flow: flow, answer)
    }

    /// Begins `definition` with no caller for a conversation's request (#1736 §5.4): the
    /// instance owes the reply for `replyToken`. Its own commit's owes reply; any other exit the
    /// engine makes owes `flowTerminalReply(token:end:)` instead, once.
    @discardableResult
    package mutating func flowBegin(_ definition: Int, replyToken: UInt64, value: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult {
        beginInstance(definition, caller: nil, value: value, teardown: false, replyToken: replyToken, &frame, &turn)
    }
}

extension ConversationReplier where Frame == FlowNoFrame {
    /// `flowBegin(_:replyToken:value:_:_:)` for a frameless host.
    @discardableResult
    package mutating func flowBegin(_ definition: Int, replyToken: UInt64, value: any FlowValue, _ turn: inout Turn<Self>) -> FlowEntryResult {
        var frame = FlowNoFrame()
        return flowBegin(definition, replyToken: replyToken, value: value, &frame, &turn)
    }
}
