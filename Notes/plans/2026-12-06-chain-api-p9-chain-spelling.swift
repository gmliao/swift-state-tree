// #954 P9 (plan 2026-12-05-chain-api.md, rev 0.3.1): the chain's spelling, as the maintainer decided
// it on 2026-12-06. Process is a method chain, structure is the result-builder DSL, and one thing has
// one spelling. A link is named by its first stage: `.prepare(...) { } validate: { } apply: { }`
// and `.apply(...) { }`. A finished flow (`.end()`) is a component of a land's `Rules { }`. A single
// action is #1097 rev 3.1's one-link chain (§4.3 there, its P13): `HandleAction(X.self).prepare { }
// validate: { } apply: { }`, or the closure-only shorthand, with the framework's exits. The verdict
// is #1097's `Verdict<Plan>`, and `apply` gets the plan.
// Run: swiftc -typecheck -swift-version 6 <this file>
// Negative cases, one -D each:
//   P1's six, standalone: PHASE_ORDER_WRONG, MISSING_DRAIN, MISSING_SUPERSEDED, WRONG_SEAM_TYPE,
//     DUPLICATE_EXIT, AWAIT_IN_LINK;
//   inside Land { Rules { } }: RULES_WRONG_SEAM, RULES_MISSING_EXIT, RULES_INCOMPLETE (no .end()),
//     RULES_INCOMPLETE_IN_IF (inside an `if`), RULES_AWAIT_IN_LINK, WRONG_SERVICES (a resolver of
//     another service set);
//   the stages: STAGE_ORDER (apply: before validate:), MISSING_APPLY, PLAN_MISMATCH (apply's plan
//     isn't validate's);
//   the single action: ACTION_EXIT (an exit written on a HandleAction), ACTION_MISSING_APPLY;
//   a gate's caller wait (Review on rev 0.2, MF-2): WAIT_WITHOUT_CALLER, WAIT_AFTER_COMMIT,
//     ONCANCELLED_WITHOUT_CALLER, UNCANCELLABLE_WITH_CALLER, CALL_WITH_TRIGGER (a trigger passed
//     as a call);
//   the commit link (Codex on rev 0.3): COMMIT_TWICE, COMMIT_WITHOUT_CALLER;
//   a validate that writes: WRITE_IN_VALIDATE;
//   a known diagnostic gap (6.4.2): WRONG_SEAM_RETURNS_PLAN, a one-expression `apply` that returns
//     its plan where the seam wants another type: refused, but as "failed to produce diagnostic".
// The join follows #1097 rev 3.3.1 §4.6: intake starts the takeover (the old entry's leave,
// submitted as a leave) and claims the fence; a gate waits for that leave's end, applied or
// dropped; then every resolver, and validate and apply in the join input's turn, one segment.

// MARK: - Stand-ins (the probe checks the spelling's typing, not the engine)

protocol StateNodeProtocol: Sendable {}
struct PlayerID: Hashable, Sendable { var raw: Int }
struct LandContext: Sendable {}
struct ValidateContext: Sendable {}
protocol ActionPayload: Sendable { associatedtype Response: Sendable }
protocol Resolver: Sendable { associatedtype Output: Sendable; associatedtype Dependencies }
enum Effect: Sendable { case resolvers(Int), kick(Int), admit(Int) }
enum WaitKey: Sendable { case leaveEnd(Int) }
enum FlowScope: Hashable, Sendable { case player(PlayerID) }

/// #1097 rev 3.1's verdict (§4.2 there).
enum Verdict<Plan> { case accept(Plan), refuse(any Error) }
extension Verdict: Sendable where Plan: Sendable {}
extension Verdict where Plan == Void { static var accept: Verdict<Void> { .accept(()) } }
struct Refused: Error { var reason: String }

/// What a gate hands on: its value, and whether it waited (a release, a result or a timer came
/// between its first run and its opening), so a later link knows to re-run a decision.
struct Gated<Value: Sendable>: Sendable { var value: Value; var waited: Bool }
/// The cancel contract's commit point (D6): one per flow with a caller, and none in a flow without.
enum CommitMark: Sendable { case cancelContract }
/// Where a link's seam checks, `validate` and `apply` run, one segment either way: the step its
/// result came back in, or the land's input turn its result is appended as (a tick turn on a tick
/// land), in input order.
enum LinkTurn: Sendable { case completion, inputTurn }

/// The flow's phases: one case per link, the stable names a record and a log use (D2, D4).
protocol FlowPhase: Hashable, Sendable, CaseIterable, Comparable {}

/// One marker pair per exit, so a missing exit's error names it.
enum NoDrainExit {}; enum DrainExit {}
enum NoSupersededExit {}; enum SupersededExit {}
enum NoCancelledExit {}; enum CancelledExit {}
enum NoFailureExit {}; enum FailureExit {}

/// A flow's input has one origin, as an associated type, so no type is both: a caller's call (it
/// can be cancelled and can wait on the barrier) or a trigger with no caller (B2's chains).
enum Caller {}; enum Trigger {}
protocol FlowInput: Sendable { associatedtype Origin }

/// Whether a gate may park a caller on the barrier: only a flow with a caller, before its commit
/// link. Elsewhere the wait's key is `Never`, so `.wait` can't be built.
protocol WaitPolicy { associatedtype Key: Sendable }
enum CallerWaits: WaitPolicy { typealias Key = WaitKey }
enum NoCallerWaits: WaitPolicy { typealias Key = Never }
enum GateStep<Next: Sendable, Waits: WaitPolicy>: Sendable { case open(Next), wait(Waits.Key), request(Effect), after(Duration) }
enum Reply: Sendable { case done, refused(String), failed(any Error), none }

// MARK: - The chain

struct Flow<State, Services, Phase: FlowPhase, Call: FlowInput, Carried: Sendable, Waits: WaitPolicy, Drain, Superseded, Cancelled, Failure> {
    var links: [Phase] = []
}
extension Flow where Carried == Call, Call.Origin == Caller, Waits == CallerWaits, Drain == NoDrainExit,
                     Superseded == NoSupersededExit, Cancelled == NoCancelledExit, Failure == NoFailureExit {
    init(_ phase: Phase.Type, call: Call.Type) {}
}
extension Flow where Carried == Call, Call.Origin == Trigger, Waits == NoCallerWaits, Drain == NoDrainExit,
                     Superseded == NoSupersededExit, Cancelled == NoCancelledExit, Failure == NoFailureExit {
    init(_ phase: Phase.Type, trigger: Call.Type) {}
}

extension Flow {
    typealias Then<Next: Sendable> = Flow<State, Services, Phase, Call, Next, Waits, Drain, Superseded, Cancelled, Failure>

    /// A four-stage link whose request is a host effect (the keeper's and the adapter's flows):
    /// `resolving:` names the effect's result. `supersedes:` reads the scope from the link's output,
    /// so the fence is keyed by the decision (CanJoin's resolved player), not the incoming call.
    func prepare<Resolved: Sendable, Plan, Next: Sendable>(
        _ name: Phase, resolving: Resolved.Type, yields: Next.Type, supersedes: ((Next) -> FlowScope)? = nil,
        _ prepare: @escaping (State, Carried, ValidateContext) -> Effect,
        validate: @escaping (State, Resolved, ValidateContext) -> Verdict<Plan>,
        apply: @escaping (inout State, Resolved, Plan, LandContext) -> Next
    ) -> Then<Next> { .init(links: links + [name]) }

    /// The same with no plan (`Verdict<Void>`).
    func prepare<Resolved: Sendable, Next: Sendable>(
        _ name: Phase, resolving: Resolved.Type, yields: Next.Type, supersedes: ((Next) -> FlowScope)? = nil,
        _ prepare: @escaping (State, Carried, ValidateContext) -> Effect,
        validate: @escaping (State, Resolved, ValidateContext) -> Verdict<Void>,
        apply: @escaping (inout State, Resolved, LandContext) -> Next
    ) -> Then<Next> { .init(links: links + [name]) }

    /// A four-stage link in a land: its request is the land's resolvers, typed by the land's
    /// services, as #1097's `prepare` forms are.
    func prepare<R1: Resolver, Plan, Next: Sendable>(
        _ name: Phase, yields: Next.Type,
        _ prepare: @escaping (State, Carried, ValidateContext) -> R1?,
        validate: @escaping (State, R1.Output?, ValidateContext) -> Verdict<Plan>,
        apply: @escaping (inout State, R1.Output?, Plan, LandContext) -> Next
    ) -> Then<Next> where R1.Dependencies == Services { .init(links: links + [name]) }

    /// A link with no request: its `apply` runs in the step that delivered its input (rev 0.2's
    /// `then`).
    func apply<Next: Sendable>(
        _ name: Phase, yields: Next.Type,
        _ apply: @escaping (inout State, Carried, LandContext) -> Next
    ) -> Then<Next> { .init(links: links + [name]) }

    /// A link with no request that decides before it writes: `validate` and `apply` run back to
    /// back in one segment, as #1097's handler stages do.
    func validate<Plan, Next: Sendable>(
        _ name: Phase, yields: Next.Type, supersedes: ((Carried) -> FlowScope)? = nil,
        _ validate: @escaping (State, Carried, ValidateContext) -> Verdict<Plan>,
        apply: @escaping (inout State, Carried, Plan, LandContext) -> Next
    ) -> Then<Next> { .init(links: links + [name]) }

    /// A gate: re-run after each wait, result or timer until it opens. The next link gets the
    /// opened value and whether the gate waited.
    func gate<Next: Sendable>(
        _ name: Phase, yields: Next.Type, maxRuns: Int = 8, supersedes: ((Carried) -> FlowScope)? = nil,
        _ body: @escaping (State, Carried, ValidateContext) -> GateStep<Next, Waits>
    ) -> Then<Gated<Next>> { .init(links: links + [name]) }

    /// A delay: the next link gets the same value after the timer's seam.
    func after(_ name: Phase, delay: Duration) -> Self { .init(links: links + [name]) }
}

/// The commit link (D6): only in a flow with a caller, once. Past it the wait key is `Never`, so
/// no gate parks the caller and no second commit link exists.
extension Flow where Waits == CallerWaits {
    typealias Committed<Next: Sendable> = Flow<State, Services, Phase, Call, Next, NoCallerWaits, Drain, Superseded, Cancelled, Failure>
    func apply<Next: Sendable>(
        _ name: Phase, yields: Next.Type, commits: CommitMark,
        _ apply: @escaping (inout State, Carried, LandContext) -> Next
    ) -> Committed<Next> { .init(links: links + [name]) }
    func validate<Plan, Next: Sendable>(
        _ name: Phase, yields: Next.Type, commits: CommitMark,
        _ validate: @escaping (State, Carried, ValidateContext) -> Verdict<Plan>,
        apply: @escaping (inout State, Carried, Plan, LandContext) -> Next
    ) -> Committed<Next> { .init(links: links + [name]) }
    func prepare<Resolved: Sendable, Plan, Next: Sendable>(
        _ name: Phase, resolving: Resolved.Type, yields: Next.Type, commits: CommitMark, runsIn: LinkTurn = .completion,
        _ prepare: @escaping (State, Carried, ValidateContext) -> Effect,
        validate: @escaping (State, Resolved, ValidateContext) -> Verdict<Plan>,
        apply: @escaping (inout State, Resolved, Plan, LandContext) -> Next
    ) -> Committed<Next> { .init(links: links + [name]) }
}

extension Flow where Drain == NoDrainExit {
    func onDrain(_ body: @escaping (inout State, Phase, LandContext) -> Reply)
        -> Flow<State, Services, Phase, Call, Carried, Waits, DrainExit, Superseded, Cancelled, Failure> { .init(links: links) }
}
extension Flow where Superseded == NoSupersededExit {
    func onSuperseded(_ body: @escaping (inout State, Phase, LandContext) -> Reply)
        -> Flow<State, Services, Phase, Call, Carried, Waits, Drain, SupersededExit, Cancelled, Failure> { .init(links: links) }
    /// A flow without a scope says so (§3.3).
    func unsuperseded() -> Flow<State, Services, Phase, Call, Carried, Waits, Drain, SupersededExit, Cancelled, Failure> { .init(links: links) }
}
extension Flow where Cancelled == NoCancelledExit, Call.Origin == Caller {
    func onCancelled(_ body: @escaping (inout State, Phase, LandContext) -> Reply)
        -> Flow<State, Services, Phase, Call, Carried, Waits, Drain, Superseded, CancelledExit, Failure> { .init(links: links) }
}
extension Flow where Cancelled == NoCancelledExit, Call.Origin == Trigger {
    /// A flow without a caller says so (§3.3).
    func uncancellable() -> Flow<State, Services, Phase, Call, Carried, Waits, Drain, Superseded, CancelledExit, Failure> { .init(links: links) }
}
extension Flow where Failure == NoFailureExit {
    func onFailure(_ body: @escaping (inout State, Phase, any Error, LandContext) -> Reply)
        -> Flow<State, Services, Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, FailureExit> { .init(links: links) }
}

/// A finished flow: the only flow a machine's table and a land's `Rules` accept.
struct CompletedFlow<State, Services, Phase: FlowPhase>: LandNode { let links: [Phase] }
extension Flow where Drain == DrainExit, Superseded == SupersededExit, Cancelled == CancelledExit,
                     Failure == FailureExit, Carried == Reply {
    func end() -> CompletedFlow<State, Services, Phase> { CompletedFlow(links: links) }
}

// MARK: - The single action: #1097 rev 3.1's one-link chain (k = 1 shown), with the framework's exits

struct AnyActionHandler<State>: LandNode {}
struct ResolvingNode<Node, Services>: LandNode { let node: Node }
/// One action's one phase.
enum ActionPhase: FlowPhase { case only }
/// An action's exits are the framework's: writing one is refused with its reason.
extension ResolvingNode {
    @available(*, unavailable, message: "an action's exits are the framework's, as today's: a closing land refuses it, a refusal or a resolver's error answers it, a caller cancelled before delivery gets CancellationError. A flow writes its own exits.")
    func onDrain<S>(_ body: (inout S, ActionPhase, LandContext) -> Reply) -> Self { fatalError() }
}
struct ActionChain<A: ActionPayload> { let site: String }
func HandleAction<A: ActionPayload>(_ type: A.Type, fileID: String = #fileID, line: Int = #line) -> ActionChain<A> {
    ActionChain(site: "\(fileID):\(line)")
}
/// The apply-only shorthand, today's form unchanged.
func HandleAction<State: StateNodeProtocol, A: ActionPayload>(
    _ type: A.Type, fileID: String = #fileID, line: Int = #line,
    _ body: @escaping @Sendable (inout State, A, LandContext) -> A.Response
) -> AnyActionHandler<State> { .init() }
extension ActionChain {
    func prepare<State: StateNodeProtocol, Services, R1: Resolver, Plan>(
        _ prepare: @escaping @Sendable (State, A, ValidateContext) -> R1?,
        validate: @escaping @Sendable (State, A, R1.Output?, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout State, A, R1.Output?, Plan, LandContext) -> A.Response
    ) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services { .init(node: .init()) }
}

// MARK: - The DSL: one builder for Land and Rules, as `LandDSL` is today (conditionals included)

protocol LandNode {}
struct LandRules<State, Services>: LandNode { let nodes: [any LandNode] }
struct LandDefinition<State, Services> { let nodes: [any LandNode] }

@resultBuilder
enum LandDSL<State: StateNodeProtocol, Services> {
    static func buildExpression<Phase: FlowPhase>(_ flow: CompletedFlow<State, Services, Phase>) -> [any LandNode] { [flow] }
    static func buildExpression(_ action: AnyActionHandler<State>) -> [any LandNode] { [action] }
    static func buildExpression(_ action: ResolvingNode<AnyActionHandler<State>, Services>) -> [any LandNode] { [action.node] }
    static func buildExpression(_ rules: LandRules<State, Services>) -> [any LandNode] { rules.nodes }
    /// An unfinished flow: refused with its own message, at the flow, not by inference failing.
    @available(*, unavailable, message: "a flow in Rules ends with .end(), after onDrain, onSuperseded (or unsuperseded()), onCancelled (or uncancellable()) and onFailure")
    static func buildExpression<Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, Failure>(
        _ flow: Flow<State, Services, Phase, Call, Carried, Waits, Drain, Superseded, Cancelled, Failure>
    ) -> [any LandNode] { fatalError() }
    static func buildBlock(_ components: [any LandNode]...) -> [any LandNode] { components.flatMap { $0 } }
    static func buildArray(_ components: [[any LandNode]]) -> [any LandNode] { components.flatMap { $0 } }
    static func buildOptional(_ component: [any LandNode]?) -> [any LandNode] { component ?? [] }
    static func buildEither(first component: [any LandNode]) -> [any LandNode] { component }
    static func buildEither(second component: [any LandNode]) -> [any LandNode] { component }
}
func Rules<State: StateNodeProtocol, Services>(@LandDSL<State, Services> _ content: () -> [any LandNode]) -> LandRules<State, Services> {
    LandRules(nodes: content())
}
func Land<State: StateNodeProtocol, Services>(_ id: String, using: State.Type, services: Services.Type,
                                              @LandDSL<State, Services> _ content: () -> [any LandNode]) -> LandDefinition<State, Services> {
    LandDefinition(nodes: content())
}

// MARK: - The keeper's join, standalone (v1: internal, declared on the model)

struct KeeperModel { var players: [PlayerID: Int] = [:]; var reserved: Set<PlayerID> = []; var leaving: [PlayerID: Int] = [:]; var leaveEnded: [PlayerID: TakeoverOutcome] = [:] }
enum NoServices {}
struct JoinCall: FlowInput { typealias Origin = Caller; var player: PlayerID; var verified: Bool; var requested: Int }
/// Every join resolver's output, today's CanJoin's and OnJoin's together (#1097 §4.6).
struct JoinOutputs: Sendable { var resolved: PlayerID?; var banned: Bool }
/// The takeover the intake started, if any; the gate's release says whether its leave applied.
/// How the takeover's old leave ended (`ValidateContext.takeover`, #1097 §4.6): a dropped leave's
/// write didn't run, and the join proceeds; the land's validate decides.
enum TakeoverOutcome: Sendable { case applied, dropped }
/// The leave the intake found in flight or started: the one leave the gate waits for.
struct Admitted: Sendable { var call: JoinCall; var leave: Int?; var takeover: TakeoverOutcome? }
enum JoinLink: FlowPhase { case intake, takeover, join, afterJoin }
/// The land's join validate (pure), then the framework's checks in the same segment: the accepted
/// player's slot (`alreadyJoined`) and the limit.
func joinVerdict(_ model: KeeperModel, _ outputs: JoinOutputs) -> Verdict<PlayerID> {
    guard !outputs.banned, let player = outputs.resolved else { return .refuse(Refused(reason: "denied")) }
    guard model.players[player] == nil, model.leaving[player] == nil else { return .refuse(Refused(reason: "alreadyJoined")) }
    return .accept(player)
}

let join: CompletedFlow<KeeperModel, NoServices, JoinLink> = Flow(JoinLink.self, call: JoinCall.self)
    // Intake: the arrival fence on the session's player; an unverified rejoin of a live entry is
    // refused; a live entry's leave is submitted (the takeover) and the place reserved.
    .validate(.intake, yields: Admitted.self, supersedes: { call in .player(call.player) }) { model, call, ctx -> Verdict<Bool> in
        if model.players[call.player] != nil, !call.verified { return .refuse(Refused(reason: "alreadyJoined")) }
        return .accept(model.players[call.player] != nil)
    } apply: { model, call, takesOver, ctx in
        if takesOver { model.players[call.player] = nil; model.leaving[call.player] = 1 }
        model.reserved.insert(call.player); return Admitted(call: call, leave: model.leaving[call.player], takeover: nil)
    }
    // The wait for that leave's end, applied or dropped: never a kick. Two runs at most: it waits for
    // one leave, named at intake; a later entry or leave of the player is the commit link's check.
    .gate(.takeover, yields: Admitted.self, maxRuns: 2) { model, admitted, ctx in
        if let leave = admitted.leave, model.leaving[admitted.call.player] == leave { return .wait(.leaveEnd(leave)) }
        return .open(Admitted(call: admitted.call, leave: admitted.leave, takeover: admitted.leave.flatMap { _ in model.leaveEnded[admitted.call.player] }))
    }
#if WRONG_SEAM_TYPE || WRONG_SEAM_RETURNS_PLAN
    .prepare(.join, resolving: JoinOutputs.self, yields: Reply.self, commits: .cancelContract) { model, gated, ctx in
        .resolvers(gated.value.call.requested)
    } validate: { model, outputs, ctx -> Verdict<PlayerID> in
        joinVerdict(model, outputs)
    } apply: { model, outputs, player, ctx in
#if WRONG_SEAM_RETURNS_PLAN
        player
#else
        outputs
#endif
    }
#elseif WRITE_IN_VALIDATE
    .prepare(.join, resolving: JoinOutputs.self, yields: Reply.self, commits: .cancelContract) { model, gated, ctx in
        .resolvers(gated.value.call.requested)
    } validate: { model, outputs, ctx -> Verdict<PlayerID> in
        model.reserved.insert(PlayerID(raw: 0)); return joinVerdict(model, outputs)
    } apply: { model, outputs, player, ctx in
        model.players[player] = 1; return .done
    }
#elseif WAIT_AFTER_COMMIT || COMMIT_TWICE
    .prepare(.join, resolving: JoinOutputs.self, yields: PlayerID.self, commits: .cancelContract) { model, gated, ctx in
        .resolvers(gated.value.call.requested)
    } validate: { model, outputs, ctx -> Verdict<PlayerID> in
        joinVerdict(model, outputs)
    } apply: { model, outputs, player, ctx in
        model.players[player] = 1; return player
    }
#if WAIT_AFTER_COMMIT
    .gate(.afterJoin, yields: Reply.self) { model, player, ctx in .wait(.leaveEnd(player.raw)) }
    .apply(.afterJoin, yields: Reply.self) { model, gated, ctx in gated.value }
#else
    .apply(.afterJoin, yields: Reply.self, commits: .cancelContract) { model, player, ctx in .done }
#endif
#else
    // Every resolver; the result is appended as the join input, and its seam checks, validate and
    // apply (the insert and the land's write) run back to back in that input's turn (a tick turn on
    // a tick land), which answers the caller as today's input-turn wait does.
    .prepare(.join, resolving: JoinOutputs.self, yields: Reply.self, commits: .cancelContract, runsIn: .inputTurn) { model, gated, ctx in
        .resolvers(gated.value.call.requested)
    } validate: { model, outputs, ctx -> Verdict<PlayerID> in
        joinVerdict(model, outputs)
    } apply: { model, outputs, player, ctx in
#if AWAIT_IN_LINK
        await Task.yield()
#endif
        model.players[player] = 1; return .done
    }
#endif
#if !MISSING_DRAIN
    .onDrain { model, phase, ctx in .refused("landShuttingDown") }
#endif
#if !MISSING_SUPERSEDED
    .onSuperseded { model, phase, ctx in .refused("superseded") }
#endif
#if UNCANCELLABLE_WITH_CALLER
    .uncancellable()
#else
    .onCancelled { model, phase, ctx in .failed(CancellationError()) }
#endif
    .onFailure { model, phase, error, ctx in .failed(error) }
#if DUPLICATE_EXIT
    .onFailure { model, phase, error, ctx in .refused("again") }
#endif
    .end()

/// An exit splits by how far the flow got: a phase enum compares in its declared order (§3.3).
let drainedBeforeJoin: Bool = JoinLink.takeover < .join
#if PHASE_ORDER_WRONG
let wrong: Bool = JoinLink.join < 3
#endif

// MARK: - The adapter's repair: a flow with no caller (B2's shape)

struct AdapterModel { var ticket = 0; var holds = 0 }
struct RepairTrigger: FlowInput { typealias Origin = Trigger; var n: Int }
enum RepairLink: FlowPhase { case ticket, delay, sync }

#if CALL_WITH_TRIGGER
let wrongStart = Flow<AdapterModel, NoServices, RepairLink, RepairTrigger, RepairTrigger, CallerWaits, NoDrainExit, NoSupersededExit, NoCancelledExit, NoFailureExit>(RepairLink.self, call: RepairTrigger.self)
#endif

let repair: CompletedFlow<AdapterModel, NoServices, RepairLink> = Flow(RepairLink.self, trigger: RepairTrigger.self)
    .gate(.ticket, yields: RepairTrigger.self) { model, trigger, ctx in
#if WAIT_WITHOUT_CALLER
        .wait(.leaveEnd(trigger.n))
#else
        model.ticket == 0 ? .request(.kick(trigger.n)) : .open(trigger)
#endif
    }
    .after(.delay, delay: .milliseconds(50))
    .prepare(.sync, resolving: Int.self, yields: Reply.self) { model, gated, ctx in
        .admit(gated.value.n)
    } validate: { model, synced, ctx in
        .accept
    } apply: { model, synced, ctx in
        model.holds -= 1; return .done
    }
    .onDrain { model, phase, ctx in .none }
    .unsuperseded()
#if COMMIT_WITHOUT_CALLER
    .apply(.sync, yields: Reply.self, commits: .cancelContract) { model, reply, ctx in reply }
#endif
#if ONCANCELLED_WITHOUT_CALLER
    .onCancelled { model, phase, ctx in .none }
#else
    .uncancellable()
#endif
    .onFailure { model, phase, error, ctx in .none }
    .end()

// MARK: - A game land: a Flow and two single actions in one Rules, five levels deep

struct ShopServices {}
struct OtherServices {}
struct Shop: StateNodeProtocol { var gold: [Int: Int] = [:]; var held: Set<Int> = [] }
struct BuyItem: FlowInput, ActionPayload { typealias Origin = Caller; typealias Response = Int; var player: Int; var item: Int }
struct Wave: ActionPayload { typealias Response = Int }
struct Price: Sendable { var amount: Int }
struct PriceResolver: Resolver { typealias Output = Price; typealias Dependencies = ShopServices; var item: Int }
struct OtherResolver: Resolver { typealias Output = Price; typealias Dependencies = OtherServices; var item: Int }
struct Granted: Sendable { var item: Int }
enum BuyLink: FlowPhase { case price, grant }
let flag = true

let shop = Land("shop", using: Shop.self, services: ShopServices.self) {
    Rules {
        Flow(BuyLink.self, call: BuyItem.self)
#if STAGE_ORDER
            .prepare(.price, yields: Int.self) { state, call, ctx in
                PriceResolver(item: call.item)
            } apply: { state, price, amount, ctx in
                amount
            } validate: { state, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            }
#elseif MISSING_APPLY
            .prepare(.price, yields: Int.self) { state, call, ctx in
                PriceResolver(item: call.item)
            } validate: { state, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            }
#elseif PLAN_MISMATCH
            .prepare(.price, yields: Int.self) { state, call, ctx in
                PriceResolver(item: call.item)
            } validate: { state, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            } apply: { (state: inout Shop, price: Price?, amount: String, ctx: LandContext) in
                state.held.insert(1); return 0
            }
#elseif WRONG_SERVICES
            .prepare(.price, yields: Int.self) { state, call, ctx in
                OtherResolver(item: call.item)
            } validate: { state, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            } apply: { state, price, amount, ctx in
                state.held.insert(1); return amount
            }
#else
            .prepare(.price, yields: Int.self) { state, call, ctx in
                PriceResolver(item: call.item)
            } validate: { state, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            } apply: { state, price, amount, ctx in
                state.held.insert(1); return amount
            }
#endif
#if RULES_WRONG_SEAM
            .apply(.grant, yields: Granted.self, commits: .cancelContract) { state, amount, ctx in
                amount
            }
#else
            .apply(.grant, yields: Granted.self, commits: .cancelContract) { state, amount, ctx in
#if RULES_AWAIT_IN_LINK
                await Task.yield()
#endif
                state.gold[1, default: 0] -= amount; return Granted(item: 2)
            }
#endif
            .apply(.grant, yields: Reply.self) { state, granted, ctx in .done }
#if !RULES_MISSING_EXIT
            .onDrain { state, phase, ctx in phase < .grant ? .refused("landClosed") : .done }
#endif
            .onSuperseded { state, phase, ctx in .refused("superseded") }
            .onCancelled { state, phase, ctx in state.held.remove(1); return .failed(CancellationError()) }
            .onFailure { state, phase, error, ctx in .failed(error) }
#if !RULES_INCOMPLETE
            .end()
#endif

        if flag {
            Flow(BuyLink.self, call: BuyItem.self)
                .apply(.price, yields: Reply.self) { state, call, ctx in .done }
                .onDrain { state, phase, ctx in .refused("landClosed") }
                .unsuperseded()
                .onCancelled { state, phase, ctx in .none }
                .onFailure { state, phase, error, ctx in .failed(error) }
#if !RULES_INCOMPLETE_IN_IF
                .end()
#endif
        }

        HandleAction(BuyItem.self)
#if ACTION_MISSING_APPLY
            .prepare { state, action, ctx in
                PriceResolver(item: action.item)
            } validate: { state, action, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            }
#else
            .prepare { state, action, ctx in
                PriceResolver(item: action.item)
            } validate: { state, action, price, ctx -> Verdict<Int> in
                guard let price, (state.gold[1] ?? 0) >= price.amount else { return .refuse(Refused(reason: "noGold")) }
                return .accept(price.amount)
            } apply: { state, action, price, amount, ctx in
                state.gold[1, default: 0] -= amount; return amount
            }
#endif
#if ACTION_EXIT
            .onDrain { (state: inout Shop, phase, ctx) in .refused("landClosed") }
#endif

        HandleAction(Wave.self) { state, wave, ctx in 0 }
    }
}
