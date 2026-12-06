// #954 P9 (plan 2026-12-05-chain-api.md, rev 0.3): the chain's spelling, as the maintainer decided it
// on 2026-12-06. Process is a method chain, structure is the result-builder DSL, and one thing has
// one spelling. A link is named by its first stage: `.prepare(...) { } validate: { } apply: { }`
// (four stages, `resolve` being the request) and `.apply(...) { }` (rev 0.2's `then`). A finished
// flow (`.end()`) is a component of a land's `Rules { }`; a single action is a one-link chain,
// `HandleAction(X.self, resolving: R.self).prepare { } validate: { } apply: { }`, whose exits are
// the framework's. The names (`Verdict`, the stage labels) stay placeholders until #1097 rev 3.
// Run: swiftc -typecheck -swift-version 6 <this file>
// Negative cases, one -D each:
//   P1's six, standalone: PHASE_ORDER_WRONG, MISSING_DRAIN, MISSING_SUPERSEDED, WRONG_SEAM_TYPE,
//     DUPLICATE_EXIT, AWAIT_IN_LINK;
//   inside Land { Rules { } }: RULES_WRONG_SEAM, RULES_MISSING_EXIT, RULES_INCOMPLETE (no .end()),
//     RULES_AWAIT_IN_LINK;
//   the stages: STAGE_ORDER (apply: before validate:), MISSING_APPLY;
//   the single action: ACTION_EXIT (an exit written on a HandleAction), ACTION_MISSING_APPLY;
//   a gate's caller wait (Review on rev 0.2, MF-2): WAIT_WITHOUT_CALLER (a flow with no caller),
//     WAIT_AFTER_COMMIT (a gate past the commit link), ONCANCELLED_WITHOUT_CALLER,
//     UNCANCELLABLE_WITH_CALLER.

// MARK: - Stand-ins (the probe checks the spelling's typing, not the engine)

protocol StateNode {}
struct Ctx {}
enum Effect: Sendable { case resolvers(Int), kick(Int), admit(Int) }
enum WaitKey: Sendable { case leaveEnd(Int) }
enum EventKey: Sendable { case inputTurn(Int64) }
enum FlowScope: Hashable, Sendable { case player(Int) }
/// #1097's verdict stand-in: `validate` accepts or refuses, and never writes.
enum Verdict: Sendable { case accept, refuse(String) }
/// Whether a gate may park a caller on the barrier: only a flow with a caller, before its commit
/// link. Elsewhere the wait's key is `Never`, so `.wait` can't be built.
protocol WaitPolicy { associatedtype Key: Sendable }
enum CallerWaits: WaitPolicy { typealias Key = WaitKey }
enum NoCallerWaits: WaitPolicy { typealias Key = Never }
enum GateStep<Next: Sendable, Waits: WaitPolicy>: Sendable { case open(Next), wait(Waits.Key), request(Effect), after(Duration) }
/// A flow's input: a caller's call (it can be cancelled and wait), or a trigger with no caller.
protocol FlowCaller: Sendable {}
protocol FlowTrigger: Sendable {}
enum Reply: Sendable { case done, refused(String), none }

/// The flow's phases: one case per link, the stable names a record and a log use (D2, D4).
protocol FlowPhase: Hashable, Sendable, CaseIterable, Comparable {}

/// One marker pair per exit, so a missing exit's error names it.
enum NoDrainExit {}; enum DrainExit {}
enum NoSupersededExit {}; enum SupersededExit {}
enum NoCancelledExit {}; enum CancelledExit {}
enum NoFailureExit {}; enum FailureExit {}

// MARK: - The chain

struct Flow<State, Phase: FlowPhase, Call: Sendable, Carried: Sendable, Waits: WaitPolicy, Drain, Superseded, Cancelled, Failure> {
    var links: [Phase] = []
}
extension Flow where Carried == Call, Call: FlowCaller, Waits == CallerWaits, Drain == NoDrainExit,
                     Superseded == NoSupersededExit, Cancelled == NoCancelledExit, Failure == NoFailureExit {
    init(_ phase: Phase.Type, call: Call.Type, scope: @escaping (Call) -> FlowScope) {}
    init(_ phase: Phase.Type, call: Call.Type) {}
}
extension Flow where Carried == Call, Call: FlowTrigger, Waits == NoCallerWaits, Drain == NoDrainExit,
                     Superseded == NoSupersededExit, Cancelled == NoCancelledExit, Failure == NoFailureExit {
    init(_ phase: Phase.Type, trigger: Call.Type) {}
}

extension Flow {
    /// A four-stage link, named by its first stage. `prepare` and `validate` read the model as a
    /// value; the effect `prepare` returns is the link's request (`resolve`, the only stage that
    /// throws, run out of the core); the seam checks run on its result, then `validate`, then
    /// `apply`, which writes and can't throw.
    func prepare<Resolved: Sendable, Next: Sendable>(
        _ name: Phase, resolving: Resolved.Type, yields: Next.Type, supersedes: Bool = false,
        _ prepare: @escaping (State, Carried, Ctx) -> Effect,
        validate: @escaping (State, Resolved, Ctx) -> Verdict,
        apply: @escaping (inout State, Resolved, Ctx) -> Next
    ) -> Flow<State, Phase, Call, Next, Waits, Drain, Superseded, Cancelled, Failure> { .init(links: links + [name]) }

    /// A link with no request: its `apply` runs in the step that delivered its input (rev 0.2's
    /// `then`).
    func apply<Next: Sendable>(
        _ name: Phase, yields: Next.Type,
        _ apply: @escaping (inout State, Carried, Ctx) -> Next
    ) -> Flow<State, Phase, Call, Next, Waits, Drain, Superseded, Cancelled, Failure> { .init(links: links + [name]) }

    /// The commit link (D6): past it no gate parks the caller, since a cancel no longer ends
    /// the flow. `commits:` is the marker; `end()`'s load check refuses `false`.
    func apply<Next: Sendable>(
        _ name: Phase, yields: Next.Type, commits: Bool,
        _ apply: @escaping (inout State, Carried, Ctx) -> Next
    ) -> Flow<State, Phase, Call, Next, NoCallerWaits, Drain, Superseded, Cancelled, Failure> { .init(links: links + [name]) }

    /// A gate: re-run after each wait, result or timer until it opens.
    func gate<Next: Sendable>(
        _ name: Phase, yields: Next.Type, maxRuns: Int = 8,
        _ body: @escaping (State, Carried, Ctx) -> GateStep<Next, Waits>
    ) -> Flow<State, Phase, Call, Next, Waits, Drain, Superseded, Cancelled, Failure> { .init(links: links + [name]) }

    /// An event wait: parks the instance under the key its body names (§4.5).
    func awaitEvent<Next: Sendable>(
        _ name: Phase, yields: Next.Type,
        _ key: @escaping (State, Carried, Ctx) -> EventKey
    ) -> Flow<State, Phase, Call, Next, Waits, Drain, Superseded, Cancelled, Failure> { .init(links: links + [name]) }

    /// A delay: the next link gets the same value after the timer's seam.
    func after(_ name: Phase, delay: Duration) -> Flow<State, Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, Failure> {
        .init(links: links + [name])
    }
}

extension Flow where Drain == NoDrainExit {
    func onDrain(_ body: @escaping (inout State, Phase, Ctx) -> Reply)
        -> Flow<State, Phase, Call, Carried, Waits, DrainExit, Superseded, Cancelled, Failure> { .init(links: links) }
}
extension Flow where Superseded == NoSupersededExit {
    func onSuperseded(_ body: @escaping (inout State, Phase, Ctx) -> Reply)
        -> Flow<State, Phase, Call, Carried, Waits, Drain, SupersededExit, Cancelled, Failure> { .init(links: links) }
    /// A flow without a scope says so (§3.3).
    func unsuperseded() -> Flow<State, Phase, Call, Carried, Waits, Drain, SupersededExit, Cancelled, Failure> { .init(links: links) }
}
extension Flow where Cancelled == NoCancelledExit, Call: FlowCaller {
    func onCancelled(_ body: @escaping (inout State, Phase, Ctx) -> Reply)
        -> Flow<State, Phase, Call, Carried, Waits, Drain, Superseded, CancelledExit, Failure> { .init(links: links) }
}
extension Flow where Cancelled == NoCancelledExit, Call: FlowTrigger {
    /// A flow without a caller says so (§3.3).
    func uncancellable() -> Flow<State, Phase, Call, Carried, Waits, Drain, Superseded, CancelledExit, Failure> { .init(links: links) }
}
extension Flow where Failure == NoFailureExit {
    func onFailure(_ body: @escaping (inout State, Phase, any Error, Ctx) -> Reply)
        -> Flow<State, Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, FailureExit> { .init(links: links) }
}

/// A finished flow: the only flow a machine's table and a land's `Rules` accept.
struct CompletedFlow<State, Phase: FlowPhase>: RuleNode { let links: [Phase] }
extension Flow where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit,
                     Failure == FailureExit, Carried == Reply {
    func end() -> CompletedFlow<State, Phase> { CompletedFlow(links: links) }
}

// MARK: - The single action: a one-link chain with the framework's exits

/// `HandleAction` starts a one-link chain. It has no exit methods: a draining land refuses the
/// action (`landClosed`) and a refusal or a resolver's error answers the action's error, as the
/// DSL does today. So an action's exits have one spelling: none.
struct ActionChain<State, Action: Sendable, Resolved: Sendable> {}
struct ActionRule<State>: RuleNode {}
/// A one-link chain's one phase.
enum ActionPhase: FlowPhase { case only }
/// An action's exits are the framework's: writing one is refused with its reason.
extension ActionRule {
    @available(*, unavailable, message: "an action's exits are the framework's: a draining land refuses it (landClosed); a refusal or a resolver's error answers the action's error. A flow writes its own exits.")
    func onDrain(_ body: (inout State, ActionPhase, Ctx) -> Reply) -> ActionRule<State> { fatalError() }
    @available(*, unavailable, message: "an action's exits are the framework's: a draining land refuses it (landClosed); a refusal or a resolver's error answers the action's error. A flow writes its own exits.")
    func onFailure(_ body: (inout State, ActionPhase, any Error, Ctx) -> Reply) -> ActionRule<State> { fatalError() }
}
func HandleAction<State, Action: Sendable, Resolved: Sendable>(_ type: Action.Type, resolving: Resolved.Type)
    -> ActionChain<State, Action, Resolved> { .init() }
func HandleAction<State, Action: Sendable>(_ type: Action.Type) -> ActionChain<State, Action, Never> { .init() }
extension ActionChain {
    func prepare(_ prepare: @escaping (State, Action, Ctx) -> Effect,
                 validate: @escaping (State, Resolved, Ctx) -> Verdict,
                 apply: @escaping (inout State, Resolved, Ctx) -> Reply) -> ActionRule<State> { .init() }
}
extension ActionChain where Resolved == Never {
    func apply(_ apply: @escaping (inout State, Action, Ctx) -> Reply) -> ActionRule<State> { .init() }
}

// MARK: - The DSL: one builder for Land and Rules, as `LandDSL` is today

protocol RuleNode {}
struct LandRules<State>: RuleNode { let nodes: [any RuleNode] }
struct LandDefinition<State> { let nodes: [any RuleNode] }

@resultBuilder
enum LandDSL<State> {
    static func buildExpression<Phase: FlowPhase>(_ flow: CompletedFlow<State, Phase>) -> [any RuleNode] { [flow] }
    static func buildExpression(_ action: ActionRule<State>) -> [any RuleNode] { [action] }
    /// An unfinished flow: refused with its own message, at the flow, not by inference failing.
    @available(*, unavailable, message: "a flow in Rules ends with .end(), after onDrain, onSuperseded (or unsuperseded()), onCancelled (or uncancellable()) and onFailure")
    static func buildExpression<Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, Failure>(
        _ flow: Flow<State, Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, Failure>
    ) -> [any RuleNode] { fatalError() }
    static func buildExpression(_ rules: LandRules<State>) -> [any RuleNode] { rules.nodes }
    static func buildBlock(_ components: [any RuleNode]...) -> [any RuleNode] { components.flatMap { $0 } }
}
func Rules<State>(@LandDSL<State> _ content: () -> [any RuleNode]) -> LandRules<State> { LandRules(nodes: content()) }
func Land<State: StateNode>(_ id: String, using: State.Type, @LandDSL<State> _ content: () -> [any RuleNode]) -> LandDefinition<State> {
    LandDefinition(nodes: content())
}

// MARK: - The keeper's join, standalone (v1: internal, declared on the model)

struct KeeperModel { var players: [Int: String] = [:]; var reserved: Set<Int> = []; var leaving: [Int: Int] = [:] }
struct JoinCall: FlowCaller { var player: Int }
struct ResolverOutputs: Sendable { var ok: Bool }
struct Decided: Sendable { var player: Int }
struct Capture: Sendable { var player: Int }
enum JoinLink: FlowPhase { case canJoin, slot, insert, afterInsert, append, recorded }

let join: CompletedFlow<KeeperModel, JoinLink> = Flow(JoinLink.self, call: JoinCall.self, scope: { .player($0.player) })
    .prepare(.canJoin, resolving: ResolverOutputs.self, yields: Decided.self, supersedes: true) { model, call, ctx in
        .resolvers(call.player)
    } validate: { model, outputs, ctx in
        outputs.ok ? .accept : .refuse("denied")
    } apply: { model, outputs, ctx in
        model.reserved.insert(1); return Decided(player: 1)
    }
    .gate(.slot, yields: Decided.self) { model, decided, ctx in
        if let leaving = model.leaving[decided.player] { return .wait(.leaveEnd(leaving)) }
        if model.players[decided.player] != nil { return .request(.kick(decided.player)) }
        return .open(decided)
    }
#if WRONG_SEAM_TYPE
    .apply(.insert, yields: Capture.self, commits: true) { model, decided, ctx in
        decided
    }
#else
    .apply(.insert, yields: Capture.self, commits: true) { model, decided, ctx in
        model.players[decided.player] = "p"; return Capture(player: decided.player)
    }
#endif
#if WAIT_AFTER_COMMIT
    .gate(.afterInsert, yields: Capture.self) { model, capture, ctx in .wait(.leaveEnd(capture.player)) }
#endif
    .prepare(.append, resolving: ResolverOutputs.self, yields: Int64.self) { model, capture, ctx in
        .resolvers(capture.player)
    } validate: { model, outputs, ctx in
        model.players[1] != nil ? .accept : .refuse("superseded")
    } apply: { model, outputs, ctx in
#if AWAIT_IN_LINK
        await Task.yield()
#endif
        return 7
    }
    .awaitEvent(.recorded, yields: Reply.self) { model, sequence, ctx in .inputTurn(sequence) }
#if !MISSING_DRAIN
    .onDrain { model, phase, ctx in .refused("landShuttingDown") }
#endif
#if !MISSING_SUPERSEDED
    .onSuperseded { model, phase, ctx in .refused("superseded") }
#endif
#if UNCANCELLABLE_WITH_CALLER
    .uncancellable()
#else
    .onCancelled { model, phase, ctx in .none }
#endif
    .onFailure { model, phase, error, ctx in .refused("\(error)") }
#if DUPLICATE_EXIT
    .onFailure { model, phase, error, ctx in .refused("again") }
#endif
    .end()

/// An exit splits by how far the flow got: a phase enum compares in its declared order (§3.3).
let drainedBeforeInsert: Bool = JoinLink.slot < .insert
#if PHASE_ORDER_WRONG
let wrong: Bool = JoinLink.insert < 3
#endif

// MARK: - The adapter's repair: a flow with no caller (B2's shape)

struct AdapterModel { var ticket = 0; var holds = 0 }
struct RepairTrigger: FlowTrigger { var n: Int }
enum RepairLink: FlowPhase { case ticket, delay, sync }

let repair: CompletedFlow<AdapterModel, RepairLink> = Flow(RepairLink.self, trigger: RepairTrigger.self)
    .gate(.ticket, yields: RepairTrigger.self) { model, trigger, ctx in
#if WAIT_WITHOUT_CALLER
        .wait(.leaveEnd(trigger.n))
#else
        model.ticket == 0 ? .request(.kick(trigger.n)) : .open(trigger)
#endif
    }
    .after(.delay, delay: .milliseconds(50))
    .prepare(.sync, resolving: Int.self, yields: Reply.self) { model, trigger, ctx in
        .admit(trigger.n)
    } validate: { model, synced, ctx in
        .accept
    } apply: { model, synced, ctx in
        model.holds -= 1; return .done
    }
    .onDrain { model, phase, ctx in .none }
    .unsuperseded()
#if ONCANCELLED_WITHOUT_CALLER
    .onCancelled { model, phase, ctx in .none }
#else
    .uncancellable()
#endif
    .onFailure { model, phase, error, ctx in .none }
    .end()

// MARK: - A game land: a Flow and two single actions in one Rules, five levels deep

struct Shop: StateNode { var gold: [Int: Int] = [:]; var items: [Int: [Int]] = [:]; var held: Set<Int> = [] }
struct BuyItem: FlowCaller { var player: Int; var item: Int }
struct Price: Sendable { var amount: Int }
struct Granted: Sendable { var item: Int }
struct Wave: Sendable {}
enum BuyLink: FlowPhase { case price, grant, receipt }

let shop = Land("shop", using: Shop.self) {
    Rules {
        Flow(BuyLink.self, call: BuyItem.self, scope: { .player($0.player) })
#if STAGE_ORDER
            .prepare(.price, resolving: Price.self, yields: Price.self) { state, call, ctx in
                .resolvers(call.item)
            } apply: { state, price, ctx in
                state.held.insert(1); return price
            } validate: { state, price, ctx in
                (state.gold[1] ?? 0) >= price.amount ? .accept : .refuse("noGold")
            }
#elseif MISSING_APPLY
            .prepare(.price, resolving: Price.self, yields: Price.self) { state, call, ctx in
                .resolvers(call.item)
            } validate: { state, price, ctx in
                (state.gold[1] ?? 0) >= price.amount ? .accept : .refuse("noGold")
            }
#else
            .prepare(.price, resolving: Price.self, yields: Price.self) { state, call, ctx in
                .resolvers(call.item)
            } validate: { state, price, ctx in
                (state.gold[1] ?? 0) >= price.amount ? .accept : .refuse("noGold")
            } apply: { state, price, ctx in
                state.held.insert(1); return price
            }
#endif
#if RULES_WRONG_SEAM
            .apply(.grant, yields: Granted.self, commits: true) { state, price, ctx in
                price
            }
#else
            .apply(.grant, yields: Granted.self, commits: true) { state, price, ctx in
                state.gold[1, default: 0] -= price.amount; return Granted(item: 2)
            }
#endif
            .prepare(.receipt, resolving: Int.self, yields: Reply.self) { state, granted, ctx in
                .admit(granted.item)
            } validate: { state, receipt, ctx in
                .accept
            } apply: { state, receipt, ctx in
#if RULES_AWAIT_IN_LINK
                await Task.yield()
#endif
                state.held.remove(1); return .done
            }
#if !RULES_MISSING_EXIT
            .onDrain { state, phase, ctx in .refused(phase < .grant ? "landClosed" : "completed") }
#endif
            .onSuperseded { state, phase, ctx in .refused("superseded") }
            .onCancelled { state, phase, ctx in .none }
            .onFailure { state, phase, error, ctx in .refused("\(error)") }
#if !RULES_INCOMPLETE
            .end()
#endif

        HandleAction(BuyItem.self, resolving: Price.self)
#if ACTION_MISSING_APPLY
            .prepare { state, action, ctx in
                .resolvers(action.item)
            } validate: { state, price, ctx in
                (state.gold[1] ?? 0) >= price.amount ? .accept : .refuse("noGold")
            }
#else
            .prepare { state, action, ctx in
                .resolvers(action.item)
            } validate: { state, price, ctx in
                (state.gold[1] ?? 0) >= price.amount ? .accept : .refuse("noGold")
            } apply: { state, price, ctx in
                state.gold[1, default: 0] -= price.amount; return .done
            }
#endif
#if ACTION_EXIT
            .onDrain { state, phase, ctx in .refused("landClosed") }
#endif

        HandleAction(Wave.self).apply { state, wave, ctx in .done }
    }
}
