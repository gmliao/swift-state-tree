import Foundation

// One staged handler, stored erased (#1097, plan §4.4).
//
// Each node the DSL builds for a staged entry (an action, a client event, a server input,
// OnInitialize, OnFinalize, OnJoin, OnLeave) holds its stages in one `TypedEntry` value, typed
// on the land's State, the input, the resolvers' outputs, the plan and the output, and stored
// as `any StagedEntry`. CanJoin's closure is stored as `any CanJoinEntry` until step 6. The
// protocol's methods are generic over the state, so the same entry runs with `T == State` (the
// typed keeper) and on a state opened from an existential (the erased one). validate and apply
// run in one call, `validateApply`: the plan never leaves it, and nothing awaits between them.

/// What one entry's validate-then-apply did (#1097).
package enum EntryRun<Output> {
    /// validate accepted and apply ran; its output (an action's response, `nil` for the others).
    case applied(Output)
    /// validate refused; nothing was written.
    case refused(any Error)
    /// The input isn't this entry's type: nothing ran. Each kind keeps its answer (an action
    /// refuses with `LandError.invalidActionType`, an event is skipped and logged, a server input
    /// traps).
    case wrongType
}

/// A resolver set's registration facts, non-generic.
package struct ResolverDeclarationInfo: Sendable {
    /// The resolvers' base type names, in declaration order.
    package let names: [String]
    /// The services type the resolvers depend on.
    package let servicesType: Any.Type
    /// Where the entry was declared (`fileID:line`).
    package let site: String
}

/// One staged entry, erased on everything but the state, which its methods take generically.
package protocol StagedEntry: Sendable {
    /// Its resolvers' registration facts; `nil` when it declares none.
    var declaration: ResolverDeclarationInfo? { get }

    /// prepare: the resolvers to run, built from the state and the input. Empty when the entry
    /// declares none, or its prepare built no value. Reads; can't fail. An input of another
    /// type builds nothing.
    func prepare<T: StateNodeProtocol>(_ state: T, _ input: any Sendable, _ ctx: ValidateContext) -> [any AnyResolverExecutor]

    /// Reads the resolvers' outputs once, validates against the current state and, on an
    /// accept, applies in the same call.
    func validateApply<T: StateNodeProtocol>(_ state: inout T, _ input: any Sendable, _ ctx: LandContext) -> EntryRun<(any ResponsePayload)?>
}

/// The input of an entry that has none (OnInitialize).
package struct NoEntryInput: Sendable {
    package init() {}
}

/// The one `StagedEntry`, built by the DSL's chain methods and shorthands. `Out` is the
/// resolvers' outputs (one optional, or a tuple of them; `Void` with none).
package struct TypedEntry<S: StateNodeProtocol, I: Sendable, Out, Plan, R>: StagedEntry {
    package let declaration: ResolverDeclarationInfo?
    // The stored stages are private (#1097 plan §4.2, the compiler guard): only this file can
    // call a stored validate, and it does so only inside `validateApply`, right before apply,
    // with no await between them. `StagedEntryGuardTests` fails if they are widened.
    private let prepareStage: (@Sendable (S, I, ValidateContext) -> [any AnyResolverExecutor])?
    /// Reads the resolver slots once per input.
    private let outputs: @Sendable (LandContext) -> Out
    private let validate: @Sendable (S, I, Out, ValidateContext) -> Verdict<Plan>
    private let apply: @Sendable (inout S, I, Out, Plan, LandContext) -> R
    /// An action's response, boxed; `nil` for the entries that return `Void`.
    private let respond: @Sendable (R) -> (any ResponsePayload)?

    package init(
        declaration: ResolverDeclarationInfo?,
        prepare: (@Sendable (S, I, ValidateContext) -> [any AnyResolverExecutor])?,
        outputs: @escaping @Sendable (LandContext) -> Out,
        validate: @escaping @Sendable (S, I, Out, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout S, I, Out, Plan, LandContext) -> R,
        respond: @escaping @Sendable (R) -> (any ResponsePayload)?
    ) {
        self.declaration = declaration
        self.prepareStage = prepare
        self.outputs = outputs
        self.validate = validate
        self.apply = apply
        self.respond = respond
    }

    package func prepare<T: StateNodeProtocol>(_ state: T, _ input: any Sendable, _ ctx: ValidateContext) -> [any AnyResolverExecutor] {
        precondition(T.self == S.self, "entry for \(S.self) prepared with \(T.self)")
        guard let prepareStage, let typed = input as? I else { return [] }
        // An identity rebind: `T` is `S`.
        return withUnsafePointer(to: state) {
            $0.withMemoryRebound(to: S.self, capacity: 1) { prepareStage($0.pointee, typed, ctx) }
        }
    }

    package func validateApply<T: StateNodeProtocol>(_ state: inout T, _ input: any Sendable, _ ctx: LandContext) -> EntryRun<(any ResponsePayload)?> {
        precondition(T.self == S.self, "entry for \(S.self) run with \(T.self)")
        guard let typed = input as? I else { return .wrongType }
        let out = outputs(ctx)
        // An identity rebind: `T` is `S`. The write is in place, on the caller's storage.
        return withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: S.self, capacity: 1) { s in
                switch validate(s.pointee, typed, out, ValidateContext(ctx)) {
                case .refuse(let error):
                    return .refused(error)
                case .accept(let plan):
                    return .applied(respond(apply(&s.pointee, typed, out, plan, ctx)))
                }
            }
        }
    }
}

extension TypedEntry where Out == Void {
    /// An entry with no resolvers.
    init(
        validate: @escaping @Sendable (S, I, Void, ValidateContext) -> Verdict<Plan>,
        apply: @escaping @Sendable (inout S, I, Void, Plan, LandContext) -> R,
        respond: @escaping @Sendable (R) -> (any ResponsePayload)?
    ) {
        self.init(declaration: nil, prepare: nil, outputs: { _ in () }, validate: validate, apply: apply, respond: respond)
    }
}

/// The validate of a form with none: every input is accepted, with no plan.
@Sendable func acceptAll<S, I, Out>(_: S, _: I, _: Out, _: ValidateContext) -> Verdict<Void> {
    .accept
}

/// The boxing of a `Void` output: no response.
@Sendable func noResponse(_: Void) -> (any ResponsePayload)? {
    nil
}

// MARK: - Lifecycle entries (OnJoin, OnLeave, OnFinalize, CanJoin)

extension TypedEntry where I == NoEntryInput, Out == Void, Plan == Void, R == Void {
    /// A lifecycle body that can't be refused and declares no resolvers in a prepare stage
    /// (OnJoin, OnLeave and the closure form of OnFinalize): validate accepts, apply runs the body.
    /// OnJoin's and OnLeave's `ContextResolver` outputs are read from the context by the body
    /// itself, until #769 R3.
    init(lifecycle body: @escaping @Sendable (inout S, LandContext) -> Void) {
        self.init(
            validate: acceptAll,
            apply: { state, _, _, _, ctx in body(&state, ctx) },
            respond: noResponse
        )
    }
}

/// Runs a lifecycle entry (no input, no response): the body a public lifecycle closure
/// property hands out, so a caller of that property runs the same stages as the keeper.
func lifecycleBody<State: StateNodeProtocol>(
    of entry: any StagedEntry
) -> @Sendable (inout State, LandContext) -> Void {
    { state, ctx in runLifecycle(entry, &state, ctx) }
}

/// Runs OnInitialize's entry: validates and, on an accept, applies. Throws the refusal, before
/// anything is written (#593).
func runInitialize<State: StateNodeProtocol>(_ entry: any StagedEntry, _ state: inout State, _ ctx: LandContext) throws {
    switch entry.validateApply(&state, NoEntryInput(), ctx) {
    case .applied: return
    case .refused(let error): throw error
    case .wrongType: preconditionFailure("OnInitialize's entry refused its own input")
    }
}

/// Runs a lifecycle entry, which always accepts: a refusal or a wrong type is a framework bug,
/// as for `InitializeHandler.run`, never a skipped apply.
func runLifecycle<State: StateNodeProtocol>(_ entry: any StagedEntry, _ state: inout State, _ ctx: LandContext) {
    switch entry.validateApply(&state, NoEntryInput(), ctx) {
    case .applied:
        break
    case .refused(let error):
        preconditionFailure("a lifecycle entry refused: \(error)")
    case .wrongType:
        preconditionFailure("a lifecycle entry run with another input type")
    }
}

/// A handler that reads the state and writes nothing: the sync handler (#1097 step 4). Stored
/// erased on everything but the state, read through the identity rebind of §4.4.
package protocol StateReadEntry: Sendable {
    func read<T: StateNodeProtocol>(_ state: T, _ ctx: LandContext)
}

package struct TypedStateRead<S: StateNodeProtocol>: StateReadEntry {
    private let body: @Sendable (S, LandContext) -> Void

    package init(_ body: @escaping @Sendable (S, LandContext) -> Void) {
        self.body = body
    }

    package func read<T: StateNodeProtocol>(_ state: T, _ ctx: LandContext) {
        precondition(T.self == S.self, "read entry for \(S.self) run with \(T.self)")
        // An identity rebind: `T` is `S`.
        withUnsafePointer(to: state) {
            $0.withMemoryRebound(to: S.self, capacity: 1) { body($0.pointee, ctx) }
        }
    }
}

/// CanJoin's entry until step 6 (#1097 §4.4, §4.6): today's closure, read-only and throwing,
/// stored erased on everything but the state. Step 6 replaces it with the join's entry
/// (prepare, then validate and apply in one call).
package protocol CanJoinEntry: Sendable {
    /// Decides the join against the current state. Throws a refusal; writes nothing.
    func decide<T: StateNodeProtocol>(_ state: T, _ session: PlayerSession, _ ctx: LandContext) throws -> JoinDecision
}

/// The one `CanJoinEntry`, built by `CanJoin`'s forms.
package struct TypedCanJoinEntry<S: StateNodeProtocol>: CanJoinEntry {
    let body: @Sendable (S, PlayerSession, LandContext) throws -> JoinDecision

    package init(_ body: @escaping @Sendable (S, PlayerSession, LandContext) throws -> JoinDecision) {
        self.body = body
    }

    package func decide<T: StateNodeProtocol>(_ state: T, _ session: PlayerSession, _ ctx: LandContext) throws -> JoinDecision {
        precondition(T.self == S.self, "CanJoin entry for \(S.self) run with \(T.self)")
        // An identity rebind: `T` is `S`.
        return try withUnsafePointer(to: state) {
            try $0.withMemoryRebound(to: S.self, capacity: 1) { try body($0.pointee, session, ctx) }
        }
    }
}
