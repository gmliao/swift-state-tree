// Probe P11 of Notes/plans/2026-12-05-concrete-keeper-actor.md (#1097 rev 3). Not part of the build.
//
// The four-stage DSL (prepare / resolve / validate / apply) modeled in one module: the land
// builder with a typed buildExpression per node, `Verdict<Plan>`, and every entry's overload set
// as rev 3 §4.3 lists it (HandleAction 9, HandleEvent 9, HandleServerInput 3, OnInitialize 12,
// OnFinalize 4, OnJoin 4, OnLeave 4, CanJoin 4). The closures in `probeLand` carry no type
// annotations, as user code writes them, except where the inference cases at the end show one is
// needed (a refusal returned before the first accept).
//
// Run (swift:6.4.3-noble):
//   swiftc -typecheck -Xfrontend -warn-long-expression-type-checking=200 P11.swift
//   timing: 7 runs of `swiftc -typecheck P11.swift`, median
//   must-not-compile: -DMNC_THROW_IN_VALIDATE, -DMNC_THROW_IN_PREPARE, -DMNC_THROW_IN_APPLY,
//   -DMNC_OTHER_STATE; positive extras: -DPOS_RUN (runs main, checks the stage order);
//   Plan inference: -DC1 ... -DC15 at the end of the file.

// MARK: - Stand-ins for the library's types

protocol StateNodeProtocol: Sendable { init() }
struct PlayerID: Hashable, Sendable { var raw: String; init(_ raw: String) { self.raw = raw } }
struct PlayerSession: Sendable { var playerID: String }
struct LandContext: Sendable { var playerID = PlayerID("p") }
struct ValidateContext: Sendable { var playerID: PlayerID { PlayerID("p") } ; init(_ c: LandContext) {} }
protocol ActionPayload: Sendable { associatedtype Response: Sendable }
protocol ClientEventPayload: Sendable {}
protocol ServerInputPayload: Sendable {}
protocol Resolver: Sendable { associatedtype Output: Sendable; associatedtype Dependencies }
enum JoinError: Error { case custom(String), roomIsFull }
protocol LandNode {}
struct NoServices: Sendable {}

// MARK: - The verdict (rev 3 §4.2)

/// What `validate` decides: the input happens with this plan, or it is refused.
enum Verdict<Plan> {
    case accept(Plan)
    case refuse(any Error)
}
extension Verdict where Plan == Void {
    /// `.accept` with nothing to pass to `apply`.
    static var accept: Verdict<Void> { .accept(()) }
}
extension Verdict {
    /// A plan computed by code that throws: a throw becomes the refusal.
    init(catching body: () throws -> Plan) {
        do { self = .accept(try body()) } catch { self = .refuse(error) }
    }
}
extension Verdict where Plan == PlayerID {
    /// CanJoin's spellings: `JoinDecision` is `Verdict<PlayerID>`.
    static func allow(playerID: PlayerID) -> Self { .accept(playerID) }
    static func deny(reason: String?) -> Self { .refuse(JoinError.custom(reason ?? "join denied")) }
}
typealias JoinDecision = Verdict<PlayerID>

// MARK: - Erased storage: the stages kept apart (rev 3 §4.4)

enum ErasedVerdict { case accept(Any), refuse(any Error), wrongType }
struct Stages<State, Output>: @unchecked Sendable {
    var prepare: ((State, Any, ValidateContext) -> [String])?
    var validate: (State, Any, LandContext) -> ErasedVerdict
    var apply: (inout State, Any, Any, LandContext) -> Output
}
struct AnyActionHandler<State>: LandNode { var stages: Stages<State, Any> }
struct AnyClientEventHandler<State>: LandNode { var stages: Stages<State, Void> }
struct AnyServerInputHandler<State>: LandNode { var stages: Stages<State, Void> }
struct LifecycleNode<State>: LandNode { var kind: String; var stages: Stages<State, Void> }
struct CanJoinNode<State>: LandNode { var stages: Stages<State, Void> }
struct ResolvingNode<Node, Services> { var node: Node }

func erase<S, I, P, O>(
    _ prepare: ((S, I, ValidateContext) -> [String])?,
    _ validate: @escaping (S, I, ValidateContext) -> Verdict<P>,
    _ apply: @escaping (inout S, I, P, LandContext) -> O
) -> Stages<S, O> {
    Stages(
        prepare: prepare.map { p in { s, i, c in (i as? I).map { p(s, $0, c) } ?? [] } },
        validate: { s, i, c in
            guard let i = i as? I else { return .wrongType }
            switch validate(s, i, ValidateContext(c)) {
            case .accept(let plan): return .accept(plan)
            case .refuse(let e): return .refuse(e)
            }
        },
        apply: { s, i, plan, c in apply(&s, i as! I, plan as! P, c) }
    )
}
func names<R>(_ r: R?) -> [String] { r == nil ? [] : [String(describing: R.self)] }
func out<O>(_: O.Type) -> O? { nil }

// MARK: - HandleAction: 9 forms (0, 1, 2 resolvers x single / plan / no plan)

func HandleAction<State: StateNodeProtocol, A: ActionPayload>(
    _ type: A.Type, _ body: @escaping (inout State, A, LandContext) -> A.Response
) -> AnyActionHandler<State> {
    AnyActionHandler(stages: erase(nil, { (_: State, _: A, _) in .accept }, { s, a, _, c in body(&s, a, c) as Any }))
}
func HandleAction<State: StateNodeProtocol, A: ActionPayload, Plan>(
    _ type: A.Type,
    validate: @escaping (State, A, ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, A, Plan, LandContext) -> A.Response
) -> AnyActionHandler<State> {
    AnyActionHandler(stages: erase(nil, validate, { s, a, p, c in apply(&s, a, p, c) as Any }))
}
func HandleAction<State: StateNodeProtocol, A: ActionPayload>(
    _ type: A.Type,
    validate: @escaping (State, A, ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, A, LandContext) -> A.Response
) -> AnyActionHandler<State> {
    AnyActionHandler(stages: erase(nil, validate, { s, a, _, c in apply(&s, a, c) as Any }))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> R1?,
    apply: @escaping (inout State, A, R1.Output?, LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in names(prepare(s, a, c)) }, { (_: State, _: A, _) in .accept }, { s, a, _, c in apply(&s, a, out(R1.Output.self), c) as Any })))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver, Plan>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> R1?,
    validate: @escaping (State, A, R1.Output?, ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, A, R1.Output?, Plan, LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in names(prepare(s, a, c)) }, { s, a, c in validate(s, a, out(R1.Output.self), c) }, { s, a, p, c in apply(&s, a, out(R1.Output.self), p, c) as Any })))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> R1?,
    validate: @escaping (State, A, R1.Output?, ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, A, R1.Output?, LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in names(prepare(s, a, c)) }, { s, a, c in validate(s, a, out(R1.Output.self), c) }, { s, a, _, c in apply(&s, a, out(R1.Output.self), c) as Any })))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver, R2: Resolver>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> (R1?, R2?),
    apply: @escaping (inout State, A, (R1.Output?, R2.Output?), LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in let v = prepare(s, a, c); return names(v.0) + names(v.1) }, { (_: State, _: A, _) in .accept }, { s, a, _, c in apply(&s, a, (out(R1.Output.self), out(R2.Output.self)), c) as Any })))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver, R2: Resolver, Plan>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> (R1?, R2?),
    validate: @escaping (State, A, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, A, (R1.Output?, R2.Output?), Plan, LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in let v = prepare(s, a, c); return names(v.0) + names(v.1) }, { s, a, c in validate(s, a, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, a, p, c in apply(&s, a, (out(R1.Output.self), out(R2.Output.self)), p, c) as Any })))
}
func HandleAction<State: StateNodeProtocol, Services, A: ActionPayload, R1: Resolver, R2: Resolver>(
    _ type: A.Type,
    prepare: @escaping (State, A, ValidateContext) -> (R1?, R2?),
    validate: @escaping (State, A, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, A, (R1.Output?, R2.Output?), LandContext) -> A.Response
) -> ResolvingNode<AnyActionHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyActionHandler(stages: erase({ s, a, c in let v = prepare(s, a, c); return names(v.0) + names(v.1) }, { s, a, c in validate(s, a, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, a, _, c in apply(&s, a, (out(R1.Output.self), out(R2.Output.self)), c) as Any })))
}

// MARK: - HandleEvent: 9 forms (gains the resolver forms)

func HandleEvent<State: StateNodeProtocol, E: ClientEventPayload>(
    _ type: E.Type, _ body: @escaping (inout State, E, LandContext) -> Void
) -> AnyClientEventHandler<State> {
    AnyClientEventHandler(stages: erase(nil, { (_: State, _: E, _) in .accept }, { s, e, _, c in body(&s, e, c) }))
}
func HandleEvent<State: StateNodeProtocol, E: ClientEventPayload, Plan>(
    _ type: E.Type,
    validate: @escaping (State, E, ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, E, Plan, LandContext) -> Void
) -> AnyClientEventHandler<State> {
    AnyClientEventHandler(stages: erase(nil, validate, apply))
}
func HandleEvent<State: StateNodeProtocol, E: ClientEventPayload>(
    _ type: E.Type,
    validate: @escaping (State, E, ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, E, LandContext) -> Void
) -> AnyClientEventHandler<State> {
    AnyClientEventHandler(stages: erase(nil, validate, { s, e, _, c in apply(&s, e, c) }))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> R1?,
    apply: @escaping (inout State, E, R1.Output?, LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in names(prepare(s, e, c)) }, { (_: State, _: E, _) in .accept }, { s, e, _, c in apply(&s, e, out(R1.Output.self), c) })))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver, Plan>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> R1?,
    validate: @escaping (State, E, R1.Output?, ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, E, R1.Output?, Plan, LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in names(prepare(s, e, c)) }, { s, e, c in validate(s, e, out(R1.Output.self), c) }, { s, e, p, c in apply(&s, e, out(R1.Output.self), p, c) })))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> R1?,
    validate: @escaping (State, E, R1.Output?, ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, E, R1.Output?, LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in names(prepare(s, e, c)) }, { s, e, c in validate(s, e, out(R1.Output.self), c) }, { s, e, _, c in apply(&s, e, out(R1.Output.self), c) })))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver, R2: Resolver>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> (R1?, R2?),
    apply: @escaping (inout State, E, (R1.Output?, R2.Output?), LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in let v = prepare(s, e, c); return names(v.0) + names(v.1) }, { (_: State, _: E, _) in .accept }, { s, e, _, c in apply(&s, e, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver, R2: Resolver, Plan>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> (R1?, R2?),
    validate: @escaping (State, E, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, E, (R1.Output?, R2.Output?), Plan, LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in let v = prepare(s, e, c); return names(v.0) + names(v.1) }, { s, e, c in validate(s, e, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, e, p, c in apply(&s, e, (out(R1.Output.self), out(R2.Output.self)), p, c) })))
}
func HandleEvent<State: StateNodeProtocol, Services, E: ClientEventPayload, R1: Resolver, R2: Resolver>(
    _ type: E.Type,
    prepare: @escaping (State, E, ValidateContext) -> (R1?, R2?),
    validate: @escaping (State, E, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, E, (R1.Output?, R2.Output?), LandContext) -> Void
) -> ResolvingNode<AnyClientEventHandler<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: AnyClientEventHandler(stages: erase({ s, e, c in let v = prepare(s, e, c); return names(v.0) + names(v.1) }, { s, e, c in validate(s, e, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, e, _, c in apply(&s, e, (out(R1.Output.self), out(R2.Output.self)), c) })))
}

// MARK: - HandleServerInput: 3 forms (no resolvers)

func HandleServerInput<State: StateNodeProtocol, I: ServerInputPayload>(
    _ type: I.Type, _ body: @escaping (inout State, I, LandContext) -> Void
) -> AnyServerInputHandler<State> {
    AnyServerInputHandler(stages: erase(nil, { (_: State, _: I, _) in .accept }, { s, i, _, c in body(&s, i, c) }))
}
func HandleServerInput<State: StateNodeProtocol, I: ServerInputPayload, Plan>(
    _ type: I.Type,
    validate: @escaping (State, I, ValidateContext) -> Verdict<Plan>,
    apply: @escaping (inout State, I, Plan, LandContext) -> Void
) -> AnyServerInputHandler<State> {
    AnyServerInputHandler(stages: erase(nil, validate, apply))
}
func HandleServerInput<State: StateNodeProtocol, I: ServerInputPayload>(
    _ type: I.Type,
    validate: @escaping (State, I, ValidateContext) -> Verdict<Void>,
    apply: @escaping (inout State, I, LandContext) -> Void
) -> AnyServerInputHandler<State> {
    AnyServerInputHandler(stages: erase(nil, validate, { s, i, _, c in apply(&s, i, c) }))
}

// MARK: - Lifecycle: OnInitialize 12, OnFinalize 4, OnJoin 4, OnLeave 4, CanJoin 4

struct NoInput: Sendable {}
func life<State>(_ kind: String, _ st: Stages<State, Void>) -> LifecycleNode<State> { LifecycleNode(kind: kind, stages: st) }

func OnInitialize<State: StateNodeProtocol>(_ body: @escaping (inout State, LandContext) -> Void) -> LifecycleNode<State> {
    life("init", erase(nil, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in body(&s, c) }))
}
func OnInitialize<State: StateNodeProtocol, Plan>(validate: @escaping (State, ValidateContext) -> Verdict<Plan>, apply: @escaping (inout State, Plan, LandContext) -> Void) -> LifecycleNode<State> {
    life("init", erase(nil, { (s: State, _: NoInput, c) in validate(s, c) }, { s, _, p, c in apply(&s, p, c) }))
}
func OnInitialize<State: StateNodeProtocol>(validate: @escaping (State, ValidateContext) -> Verdict<Void>, apply: @escaping (inout State, LandContext) -> Void) -> LifecycleNode<State> {
    life("init", erase(nil, { (s: State, _: NoInput, c) in validate(s, c) }, { s, _, _, c in apply(&s, c) }))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, ValidateContext) -> R1?, apply: @escaping (inout State, R1.Output?, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, out(R1.Output.self), c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, Plan>(prepare: @escaping (State, ValidateContext) -> R1?, validate: @escaping (State, R1.Output?, ValidateContext) -> Verdict<Plan>, apply: @escaping (inout State, R1.Output?, Plan, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (s: State, _: NoInput, c) in validate(s, out(R1.Output.self), c) }, { s, _, p, c in apply(&s, out(R1.Output.self), p, c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, ValidateContext) -> R1?, validate: @escaping (State, R1.Output?, ValidateContext) -> Verdict<Void>, apply: @escaping (inout State, R1.Output?, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (s: State, _: NoInput, c) in validate(s, out(R1.Output.self), c) }, { s, _, _, c in apply(&s, out(R1.Output.self), c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), apply: @escaping (inout State, (R1.Output?, R2.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, Plan>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), validate: @escaping (State, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Plan>, apply: @escaping (inout State, (R1.Output?, R2.Output?), Plan, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (s: State, _: NoInput, c) in validate(s, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, _, p, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), p, c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), validate: @escaping (State, (R1.Output?, R2.Output?), ValidateContext) -> Verdict<Void>, apply: @escaping (inout State, (R1.Output?, R2.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (s: State, _: NoInput, c) in validate(s, (out(R1.Output.self), out(R2.Output.self)), c) }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver, Plan>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), validate: @escaping (State, (R1.Output?, R2.Output?, R3.Output?), ValidateContext) -> Verdict<Plan>, apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), Plan, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (s: State, _: NoInput, c) in validate(s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) }, { s, _, p, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), p, c) })))
}
func OnInitialize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), validate: @escaping (State, (R1.Output?, R2.Output?, R3.Output?), ValidateContext) -> Verdict<Void>, apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("init", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (s: State, _: NoInput, c) in validate(s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) })))
}

// OnFinalize, OnJoin, OnLeave: the single body, and prepare + apply with 1-3 resolvers. No
// validate: each of them must happen (rev 3 §4.3).
func OnFinalize<State: StateNodeProtocol>(_ body: @escaping (inout State, LandContext) -> Void) -> LifecycleNode<State> {
    life("finalize", erase(nil, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in body(&s, c) }))
}
func OnFinalize<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, ValidateContext) -> R1?, apply: @escaping (inout State, R1.Output?, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("finalize", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, out(R1.Output.self), c) })))
}
func OnFinalize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), apply: @escaping (inout State, (R1.Output?, R2.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("finalize", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func OnFinalize<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("finalize", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) })))
}
func OnJoin<State: StateNodeProtocol>(_ body: @escaping (inout State, LandContext) -> Void) -> LifecycleNode<State> {
    life("join", erase(nil, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in body(&s, c) }))
}
func OnJoin<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, ValidateContext) -> R1?, apply: @escaping (inout State, R1.Output?, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("join", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, out(R1.Output.self), c) })))
}
func OnJoin<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), apply: @escaping (inout State, (R1.Output?, R2.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("join", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func OnJoin<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("join", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) })))
}
func OnLeave<State: StateNodeProtocol>(_ body: @escaping (inout State, LandContext) -> Void) -> LifecycleNode<State> {
    life("leave", erase(nil, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in body(&s, c) }))
}
func OnLeave<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, ValidateContext) -> R1?, apply: @escaping (inout State, R1.Output?, LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: life("leave", erase({ (s: State, _: NoInput, c) in names(prepare(s, c)) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, out(R1.Output.self), c) })))
}
func OnLeave<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?), apply: @escaping (inout State, (R1.Output?, R2.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: life("leave", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self)), c) })))
}
func OnLeave<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, ValidateContext) -> (R1?, R2?, R3?), apply: @escaping (inout State, (R1.Output?, R2.Output?, R3.Output?), LandContext) -> Void) -> ResolvingNode<LifecycleNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: life("leave", erase({ (s: State, _: NoInput, c) in let v = prepare(s, c); return names(v.0) + names(v.1) + names(v.2) }, { (_: State, _: NoInput, _) in .accept }, { s, _, _, c in apply(&s, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) })))
}
// CanJoin: validate only. Its verdict's plan is the admitted PlayerID.
func CanJoin<State: StateNodeProtocol>(_ validate: @escaping (State, PlayerSession, ValidateContext) -> JoinDecision) -> CanJoinNode<State> {
    CanJoinNode(stages: erase(nil, validate, { _, _, _, _ in }))
}
func CanJoin<State: StateNodeProtocol, Services, R1: Resolver>(prepare: @escaping (State, PlayerSession, ValidateContext) -> R1?, validate: @escaping (State, PlayerSession, R1.Output?, ValidateContext) -> JoinDecision) -> ResolvingNode<CanJoinNode<State>, Services> where R1.Dependencies == Services {
    ResolvingNode(node: CanJoinNode(stages: erase({ s, p, c in names(prepare(s, p, c)) }, { s, p, c in validate(s, p, out(R1.Output.self), c) }, { _, _, _, _ in })))
}
func CanJoin<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver>(prepare: @escaping (State, PlayerSession, ValidateContext) -> (R1?, R2?), validate: @escaping (State, PlayerSession, (R1.Output?, R2.Output?), ValidateContext) -> JoinDecision) -> ResolvingNode<CanJoinNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services {
    ResolvingNode(node: CanJoinNode(stages: erase({ s, p, c in let v = prepare(s, p, c); return names(v.0) + names(v.1) }, { s, p, c in validate(s, p, (out(R1.Output.self), out(R2.Output.self)), c) }, { _, _, _, _ in })))
}
func CanJoin<State: StateNodeProtocol, Services, R1: Resolver, R2: Resolver, R3: Resolver>(prepare: @escaping (State, PlayerSession, ValidateContext) -> (R1?, R2?, R3?), validate: @escaping (State, PlayerSession, (R1.Output?, R2.Output?, R3.Output?), ValidateContext) -> JoinDecision) -> ResolvingNode<CanJoinNode<State>, Services> where R1.Dependencies == Services, R2.Dependencies == Services, R3.Dependencies == Services {
    ResolvingNode(node: CanJoinNode(stages: erase({ s, p, c in let v = prepare(s, p, c); return names(v.0) + names(v.1) + names(v.2) }, { s, p, c in validate(s, p, (out(R1.Output.self), out(R2.Output.self), out(R3.Output.self)), c) }, { _, _, _, _ in })))
}

// MARK: - The builder (typed buildExpression per node, as LandDSL.swift)

@resultBuilder
enum LandDSL<State: StateNodeProtocol, Services> {
    static func buildExpression(_ n: AnyActionHandler<State>) -> [LandNode] { [n] }
    static func buildExpression(_ n: AnyClientEventHandler<State>) -> [LandNode] { [n] }
    static func buildExpression(_ n: AnyServerInputHandler<State>) -> [LandNode] { [n] }
    static func buildExpression(_ n: LifecycleNode<State>) -> [LandNode] { [n] }
    static func buildExpression(_ n: CanJoinNode<State>) -> [LandNode] { [n] }
    static func buildExpression(_ n: ResolvingNode<AnyActionHandler<State>, Services>) -> [LandNode] { [n.node] }
    static func buildExpression(_ n: ResolvingNode<AnyClientEventHandler<State>, Services>) -> [LandNode] { [n.node] }
    static func buildExpression(_ n: ResolvingNode<LifecycleNode<State>, Services>) -> [LandNode] { [n.node] }
    static func buildExpression(_ n: ResolvingNode<CanJoinNode<State>, Services>) -> [LandNode] { [n.node] }
    static func buildBlock(_ c: [LandNode]...) -> [LandNode] { c.flatMap { $0 } }
}
struct TypedLand<State: StateNodeProtocol, Services> { var nodes: [LandNode] }
func Land<State: StateNodeProtocol, Services>(_ id: String, using: State.Type, services: Services.Type, @LandDSL<State, Services> _ body: () -> [LandNode]) -> TypedLand<State, Services> {
    TypedLand(nodes: body())
}

// MARK: - A land with every form, unannotated

struct Svc: Sendable {}
struct Item: Sendable { var price: Int }
struct GameState: StateNodeProtocol {
    var gold: [String: Int] = [:]
    var shop: [Int: Item] = [:]
    var log: [String] = []
    var maxPlayers = 0
    var players: [PlayerID] = []
}
struct OtherState: StateNodeProtocol {}
struct Buy: ActionPayload { typealias Response = Bool; var itemID: Int }
struct Move: ActionPayload { typealias Response = Int; var dx: Int }
struct Chat: ClientEventPayload { var text: String }
struct Ping: ClientEventPayload {}
struct Tick: ServerInputPayload { var n: Int }
struct Profile: Resolver { typealias Output = Int; typealias Dependencies = Svc; var id: String }
struct Price: Resolver { typealias Output = Int; typealias Dependencies = Svc; var item: Int }
struct Config: Resolver { typealias Output = String; typealias Dependencies = Svc }
enum ShopError: Error { case notFound, noGold }
struct BuyPlan { var item: Item; var payer: String; var note: String; var extra: (Int, Int, Int) }
func lookUp(_ s: GameState, _ id: Int) throws -> Item { guard let i = s.shop[id] else { throw ShopError.notFound }; return i }

let probeLand = Land("probe", using: GameState.self, services: Svc.self) {
    // Actions: 9 forms, several of each.
    HandleAction(Move.self) { state, action, ctx in state.log.append("m"); return action.dx }
    HandleAction(Buy.self, validate: { state, action, ctx -> Verdict<BuyPlan> in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        guard (state.gold["p"] ?? 0) >= item.price else { return .refuse(ShopError.noGold) }
        return .accept(BuyPlan(item: item, payer: "p", note: "", extra: (1, 2, 3)))
    }, apply: { state, action, plan, ctx in
        state.gold["p", default: 0] -= plan.item.price
        return true
    })
    HandleAction(Buy.self, validate: { state, action, ctx in
        state.shop[action.itemID] == nil ? .refuse(ShopError.notFound) : .accept
    }, apply: { state, action, ctx in true })
    HandleAction(Buy.self, validate: { state, action, ctx in
        Verdict { try lookUp(state, action.itemID) }
    }, apply: { state, action, item, ctx in state.gold["p", default: 0] -= item.price; return true })
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) }) { state, action, price, ctx in
        state.gold["p", default: 0] -= price ?? 0; return true
    }
    HandleAction(Buy.self, prepare: { state, action, ctx in state.shop[action.itemID] == nil ? Price(item: action.itemID) : nil },
                 validate: { state, action, price, ctx -> Verdict<Int> in
                     guard let price else { return .refuse(ShopError.notFound) }
                     return .accept(price * 2)
                 }, apply: { state, action, price, doubled, ctx in state.gold["p", default: 0] -= doubled; return true })
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx in
                     #if T4  // the ternary, in place in the full land
                     price == nil ? .refuse(ShopError.notFound) : .accept
                     #else
                     if price == nil { .refuse(ShopError.notFound) } else { .accept }
                     #endif
                 },
                 apply: { state, action, price, ctx in true })
    HandleAction(Move.self, prepare: { state, action, ctx in (Profile(id: "p"), Price(item: 1)) }) { state, action, outputs, ctx in
        let (profile, price) = outputs; return (profile ?? 0) + (price ?? 0)
    }
    HandleAction(Move.self, prepare: { state, action, ctx in (Profile(id: "p"), Price(item: 1)) },
                 validate: { state, action, outputs, ctx -> Verdict<(Int, Int)> in
                     guard let level = outputs.0, level > 3 else { return .refuse(ShopError.noGold) }
                     return .accept((level, outputs.1 ?? 0))
                 }, apply: { state, action, outputs, plan, ctx in plan.0 + plan.1 })
    HandleAction(Move.self, prepare: { state, action, ctx in (Profile(id: "p"), nil as Price?) },
                 validate: { state, action, outputs, ctx in .accept },
                 apply: { state, action, outputs, ctx in 0 })
    HandleAction(Move.self) { state, action, ctx in state.players.count }
    HandleAction(Move.self, validate: { state, action, ctx in action.dx > 0 ? .accept(action.dx) : .refuse(ShopError.notFound) },
                 apply: { state, action, dx, ctx in state.log.append("\(dx)"); return dx })
    // Events: 9 forms.
    HandleEvent(Chat.self) { state, event, ctx in state.log.append(event.text) }
    HandleEvent(Chat.self, validate: { state, event, ctx in event.text.isEmpty ? .refuse(ShopError.notFound) : .accept(event.text.count) },
                apply: { state, event, n, ctx in state.log.append("\(n)") })
    HandleEvent(Ping.self, validate: { state, event, ctx in .accept }, apply: { state, event, ctx in state.log.append("ping") })
    HandleEvent(Chat.self, prepare: { state, event, ctx in Profile(id: "p") }) { state, event, level, ctx in state.log.append("\(level ?? 0)") }
    HandleEvent(Chat.self, prepare: { state, event, ctx in Profile(id: "p") },
                validate: { state, event, level, ctx in (level ?? 0) > 1 ? .accept(level!) : .refuse(ShopError.noGold) },
                apply: { state, event, level, plan, ctx in state.log.append("\(plan)") })
    HandleEvent(Chat.self, prepare: { state, event, ctx in Profile(id: "p") },
                validate: { state, event, level, ctx in .accept },
                apply: { state, event, level, ctx in state.log.append("x") })
    HandleEvent(Ping.self, prepare: { state, event, ctx in (Profile(id: "p"), Config()) }) { state, event, outputs, ctx in state.log.append(outputs.1 ?? "") }
    HandleEvent(Ping.self, prepare: { state, event, ctx in (Profile(id: "p"), Config()) },
                validate: { state, event, outputs, ctx in .accept(outputs.1 ?? "") },
                apply: { state, event, outputs, text, ctx in state.log.append(text) })
    HandleEvent(Ping.self, prepare: { state, event, ctx in (Profile(id: "p"), Config()) },
                validate: { state, event, outputs, ctx in .accept },
                apply: { state, event, outputs, ctx in state.log.append("y") })
    // Server inputs: 3 forms.
    HandleServerInput(Tick.self) { state, input, ctx in state.maxPlayers = input.n }
    HandleServerInput(Tick.self, validate: { state, input, ctx in input.n > 0 ? .accept(input.n) : .refuse(ShopError.notFound) },
                      apply: { state, input, n, ctx in state.maxPlayers = n })
    HandleServerInput(Tick.self, validate: { state, input, ctx in .accept }, apply: { state, input, ctx in state.maxPlayers = 1 })
    // Lifecycle.
    OnInitialize { state, ctx in state.maxPlayers = 4 }
    OnInitialize(validate: { state, ctx in state.maxPlayers == 0 ? .accept(4) : .refuse(ShopError.notFound) },
                 apply: { state, n, ctx in state.maxPlayers = n })
    OnInitialize(prepare: { state, ctx in Config() }) { state, config, ctx in state.log.append(config ?? "") }
    OnInitialize(prepare: { state, ctx in (Config(), Profile(id: "a"), Price(item: 2)) },
                 validate: { state, outputs, ctx in outputs.0 == nil ? .refuse(ShopError.notFound) : .accept(outputs.0!) },
                 apply: { state, outputs, config, ctx in state.log.append(config) })
    OnFinalize { state, ctx in state.log.append("bye") }
    OnFinalize(prepare: { state, ctx in Config() }) { state, config, ctx in state.log.append(config ?? "") }
    OnJoin { state, ctx in state.players.append(ctx.playerID) }
    OnJoin(prepare: { state, ctx in Profile(id: ctx.playerID.raw) }) { state, level, ctx in state.log.append("\(level ?? 0)") }
    OnLeave { state, ctx in state.players.removeAll { $0 == ctx.playerID } }
    OnLeave(prepare: { state, ctx in (Profile(id: "p"), Config()) }) { state, outputs, ctx in state.log.append(outputs.1 ?? "") }
    CanJoin { state, session, ctx in
        guard state.players.count < 8 else { return .refuse(JoinError.roomIsFull) }
        return .allow(playerID: PlayerID(session.playerID))
    }
    CanJoin(prepare: { state, session, ctx in Profile(id: session.playerID) },
            validate: { state, session, level, ctx in
                guard let level, level >= 5 else { return .deny(reason: "level") }
                return .allow(playerID: PlayerID(session.playerID))
            })
}

#if MNC_THROW_IN_VALIDATE
let mnc1 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        let item = try lookUp(state, action.itemID)
        return .accept(item)
    }, apply: { state, action, item, ctx in true })
}
#endif
#if MNC_THROW_IN_PREPARE
let mnc2 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in
        _ = try lookUp(state, action.itemID); return Price(item: 1)
    }) { state, action, price, ctx in true }
}
#endif
#if MNC_THROW_IN_APPLY
let mnc3 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in .accept }, apply: { state, action, ctx in
        _ = try lookUp(state, action.itemID); return true
    })
}
#endif
#if MNC_OTHER_STATE
let other: LifecycleNode<OtherState> = OnJoin { state, ctx in }
let mnc4 = Land("x", using: GameState.self, services: Svc.self) {
    other
}
#endif

#if POS_RUN
// The erased stages run in order: validate's refusal writes nothing; an accept passes its plan.
var s = GameState(); s.shop[1] = Item(price: 3); s.gold["p"] = 5
let node = probeLand.nodes[1] as! AnyActionHandler<GameState>
switch node.stages.validate(s, Buy(itemID: 2), LandContext()) {
case .refuse(let e): print("refused:", e, "gold:", s.gold["p"]!)
default: print("unexpected")
}
switch node.stages.validate(s, Buy(itemID: 1), LandContext()) {
case .accept(let plan): print("applied:", node.stages.apply(&s, Buy(itemID: 1), plan, LandContext()), "gold:", s.gold["p"]!)
default: print("unexpected")
}
switch node.stages.validate(s, Move(dx: 1), LandContext()) {
case .wrongType: print("wrong type: not this handler's payload")
default: print("unexpected")
}
print("nodes:", probeLand.nodes.count)
#endif

// MARK: - Plan inference cases (rev 3 §4.2): -DC1 ... -DC15, each alone
// Fails (Plan not inferred): C1-C4, C6, C7, C12. Compiles: C5, C8 (control), C9-C11, C13-C16.
struct P2 { var a: Int; var b: Int }

#if C1  // two guards, then accept of a struct built from a guard-bound local
let c1 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        guard (state.gold["p"] ?? 0) >= item.price else { return .refuse(ShopError.noGold) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C2  // one guard
let c2 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C3  // one guard, accept of the bound local itself
let c3 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        return .accept(item)
    }, apply: { state, action, plan, ctx in plan.price > 0 })
}
#endif
#if C4  // two guards, the second without a binding
let c4 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        guard item.price > 0 else { return .refuse(ShopError.noGold) }
        return .accept(item)
    }, apply: { state, action, plan, ctx in plan.price > 0 })
}
#endif
#if C5  // C1 with the result type written on the closure
let c5 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx -> Verdict<P2> in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        guard (state.gold["p"] ?? 0) >= item.price else { return .refuse(ShopError.noGold) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C6  // C1 outside a builder: a plain call
let c6: AnyActionHandler<GameState> = HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        guard (state.gold["p"] ?? 0) >= item.price else { return .refuse(ShopError.noGold) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
#endif
#if C7  // C1 with the gold check written as an if
let c7 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        if (state.gold["p"] ?? 0) < item.price { return .refuse(ShopError.noGold) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C8  // today's throwing shape, same body (control): validate throws -> Plan
func HandleActionT<State: StateNodeProtocol, A: ActionPayload, Plan>(_ type: A.Type, validate: @escaping (State, A, ValidateContext) throws -> Plan, apply: @escaping (inout State, A, Plan, LandContext) -> A.Response) -> AnyActionHandler<State> { fatalError() }
let c8: AnyActionHandler<GameState> = HandleActionT(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { throw ShopError.notFound }
        guard (state.gold["p"] ?? 0) >= item.price else { throw ShopError.noGold }
        return P2(a: item.price, b: 1)
    }, apply: { state, action, plan, ctx in plan.a > 0 })
#endif

#if C9  // the accept first, the refusal last
let c9 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        if let item = state.shop[action.itemID], (state.gold["p"] ?? 0) >= item.price { return .accept(P2(a: item.price, b: 1)) }
        return .refuse(ShopError.notFound)
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C10  // C2 with apply's plan parameter annotated
let c10 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return .refuse(ShopError.notFound) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { (state, action, plan: P2, ctx) in plan.a > 0 })
}
#endif
#if C11  // an if expression: one expression, both branches
let c11 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        if let item = state.shop[action.itemID] { .accept(P2(a: item.price, b: 1)) } else { .refuse(ShopError.notFound) }
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C12  // the resolver form's case from P11, alone
let c12 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx in
                     guard let price else { return .refuse(ShopError.notFound) }
                     return .accept(price * 2)
                 }, apply: { state, action, price, doubled, ctx in state.gold["p", default: 0] -= doubled; return true })
}
#endif
#if C13  // guard-refuse in the no-plan form (Verdict<Void>)
let c13 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard state.shop[action.itemID] != nil else { return .refuse(ShopError.notFound) }
        return .accept
    }, apply: { state, action, ctx in true })
}
#endif
#if C14  // Verdict(catching:) around throwing guards
let c14 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        Verdict {
            guard let item = state.shop[action.itemID] else { throw ShopError.notFound }
            guard (state.gold["p"] ?? 0) >= item.price else { throw ShopError.noGold }
            return P2(a: item.price, b: 1)
        }
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C15  // the refusal typed by the plan: `.refuse(e)` written `Verdict<P2>.refuse(e)` once
let c15 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, validate: { state, action, ctx in
        guard let item = state.shop[action.itemID] else { return Verdict<P2>.refuse(ShopError.notFound) }
        return .accept(P2(a: item.price, b: 1))
    }, apply: { state, action, plan, ctx in plan.a > 0 })
}
#endif
#if C16  // the resolver form with Verdict(catching:) around a throwing guard
let c16 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx in
                     Verdict {
                         guard let price else { throw ShopError.notFound }
                         return price * 2
                     }
                 }, apply: { state, action, price, doubled, ctx in state.gold["p", default: 0] -= doubled; return true })
}
#endif

// MARK: - Type-check time of a validate spelling in the resolver form: -DT1 ... -DT3, each alone
#if T1  // a ternary of implicit members
let t1 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx in price == nil ? .refuse(ShopError.notFound) : .accept },
                 apply: { state, action, price, ctx in true })
}
#endif
#if T2  // the same as an if expression
let t2 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx in if price == nil { .refuse(ShopError.notFound) } else { .accept } },
                 apply: { state, action, price, ctx in true })
}
#endif
#if T3  // the ternary with the result type written
let t3 = Land("x", using: GameState.self, services: Svc.self) {
    HandleAction(Buy.self, prepare: { state, action, ctx in Price(item: action.itemID) },
                 validate: { state, action, price, ctx -> Verdict<Void> in price == nil ? .refuse(ShopError.notFound) : .accept },
                 apply: { state, action, price, ctx in true })
}
#endif
