// #954 P1 (plan 2026-12-05-chain-api.md): a method-chained flow whose seams are typed and whose exits are forced at compile
// time (typestate). Run: swiftc -typecheck -swift-version 6 p1-chain-typestate.swift
// Negative cases: -DMISSING_DRAIN, -DMISSING_SUPERSEDED, -DWRONG_SEAM_TYPE, -DDUPLICATE_EXIT,
// -DAWAIT_IN_LINK (an await inside a link's body).

/// Stand-ins for the core's types (the probe checks the chain's typing, not the engine).
struct Model { var players: [Int: String] = [:]; var reserved: Set<Int> = [] }
struct Turn {}
enum Effect: Sendable { case canJoin(Int), onJoin(Int), admit(Int) }
struct ResolverOutputs: Sendable { var ok: Bool }
struct Decision: Sendable { var player: Int }
struct RecordTaken: Sendable {}
enum JoinReply: Sendable { case joined, refused(String) }
enum Gate<Value: Sendable>: Sendable { case wait(String), request(Effect), open(Value) }
enum Step<Next: Sendable> { case request(Effect, expecting: Any.Type), proceed(Next), done(JoinReply), fail(String) }

/// The flow's phases: one case per link, the stable names a record and a log use (D2, D4).
protocol FlowPhase: Hashable, Sendable, CaseIterable, Comparable {}
enum JoinLink: FlowPhase { case canJoin, decide, slot, insert, append, done }

/// Exit markers, one pair per exit, so a missing exit's error names it: each `on…` sets one;
/// `end()` exists only when all are set.
#if SHARED_MARKERS
enum Missing {}
enum Given {}
typealias NoDrainExit = Missing; typealias DrainExit = Given
typealias NoSupersededExit = Missing; typealias SupersededExit = Given
typealias NoFailureExit = Missing; typealias FailureExit = Given
#else
enum NoDrainExit {}; enum DrainExit {}
enum NoSupersededExit {}; enum SupersededExit {}
enum NoFailureExit {}; enum FailureExit {}
#endif

struct Flow<Phase: FlowPhase, Call: Sendable, Carried: Sendable, Drain, Superseded, Failure> {
    var links: [Phase] = []
    var exits: [String] = []
}

func flow<Phase: FlowPhase, Call: Sendable>(_ phase: Phase.Type, call: Call.Type)
    -> Flow<Phase, Call, Call, NoDrainExit, NoSupersededExit, NoFailureExit> { Flow() }

extension Flow {
    /// An async link: the effect goes out under the instance's ticket; its result comes back as
    /// `Result`, and the next link receives it against the current model.
    func request<Result: Sendable>(_ name: Phase, expecting: Result.Type,
                                   _ body: @escaping (inout Model, Carried, inout Turn) -> Effect)
        -> Flow<Phase, Call, Result, Drain, Superseded, Failure> {
        Flow<Phase, Call, Result, Drain, Superseded, Failure>(links: links + [name], exits: exits)
    }
    /// A synchronous link: runs in the same step as the seam's result.
    func then<Next: Sendable>(_ name: Phase, yields: Next.Type,
                              _ body: @escaping (inout Model, Carried, inout Turn) throws -> Next)
        -> Flow<Phase, Call, Next, Drain, Superseded, Failure> {
        Flow<Phase, Call, Next, Drain, Superseded, Failure>(links: links + [name], exits: exits)
    }
    /// A gate: re-run after each wait or effect until it opens.
    func gate<Next: Sendable>(_ name: Phase, yields: Next.Type,
                              _ body: @escaping (inout Model, Carried, inout Turn) -> Gate<Next>)
        -> Flow<Phase, Call, Next, Drain, Superseded, Failure> {
        Flow<Phase, Call, Next, Drain, Superseded, Failure>(links: links + [name], exits: exits)
    }
}
extension Flow where Drain == NoDrainExit {
    func onDrain(_ body: @escaping (inout Model, Phase) -> JoinReply)
        -> Flow<Phase, Call, Carried, DrainExit, Superseded, Failure> { .init(links: links, exits: exits + ["drain"]) }
}
extension Flow where Superseded == NoSupersededExit {
    func onSuperseded(_ body: @escaping (inout Model, Phase) -> JoinReply)
        -> Flow<Phase, Call, Carried, Drain, SupersededExit, Failure> { .init(links: links, exits: exits + ["superseded"]) }
}
extension Flow where Failure == NoFailureExit {
    func onFailure(_ body: @escaping (inout Model, Phase, any Error) -> JoinReply)
        -> Flow<Phase, Call, Carried, Drain, Superseded, FailureExit> { .init(links: links, exits: exits + ["failure"]) }
}
/// A finished flow: the only thing a machine's flow table accepts.
struct CompleteFlow<Phase: FlowPhase> { let links: [Phase] }
extension Flow where Drain == DrainExit, Superseded == SupersededExit, Failure == FailureExit, Carried == JoinReply {
    func end() -> CompleteFlow<Phase> { CompleteFlow(links: links) }
}

struct JoinCall: Sendable { var player: Int }

let join: CompleteFlow<JoinLink> = flow(JoinLink.self, call: JoinCall.self)
    .request(.canJoin, expecting: ResolverOutputs.self) { model, call, turn in .canJoin(call.player) }
    .then(.decide, yields: Decision.self) { model, outputs, turn in
        guard outputs.ok else { throw CancellationError() }
#if AWAIT_IN_LINK
        await Task.yield()
#endif
        return Decision(player: 1)
    }
    .gate(.slot, yields: Decision.self) { model, decision, turn in
        model.players[decision.player] == nil ? .open(decision) : .wait("leaveEnd")
    }
#if WRONG_SEAM_TYPE
    .then(.insert, yields: ResolverOutputs.self) { model, outputs, turn in outputs }
#else
    .request(.insert, expecting: ResolverOutputs.self) { model, decision, turn in .onJoin(decision.player) }
#endif
    .request(.append, expecting: RecordTaken.self) { model, outputs, turn in .admit(1) }
    .then(.done, yields: JoinReply.self) { model, _, turn in .joined }
#if !MISSING_DRAIN
    .onDrain { model, phase in .refused("landShuttingDown") }
#endif
#if !MISSING_SUPERSEDED
    .onSuperseded { model, phase in .refused("superseded") }
#endif
    .onFailure { model, phase, error in .refused("\(error)") }
#if DUPLICATE_EXIT
    .onFailure { model, phase, error in .refused("again") }
#endif
    .end()

/// An exit splits by how far the flow got: a phase enum compares in its declared order (§3.3).
let drainedBeforeInsert: Bool = JoinLink.slot < .insert
#if PHASE_ORDER_WRONG
let wrong: Bool = JoinLink.insert < 3
#endif
