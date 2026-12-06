import Foundation

// One staged handler, stored erased (#1097, plan §4.4).
//
// Each node the DSL builds for a staged entry (an action, a client event, a server input,
// OnInitialize) holds its stages in one `TypedEntry` value, typed on the land's State, the input,
// the resolvers' outputs, the plan and the output, and stored as `any StagedEntry`. The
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
    let prepareStage: (@Sendable (S, I, ValidateContext) -> [any AnyResolverExecutor])?
    /// Reads the resolver slots once per input.
    let outputs: @Sendable (LandContext) -> Out
    let validate: @Sendable (S, I, Out, ValidateContext) -> Verdict<Plan>
    let apply: @Sendable (inout S, I, Out, Plan, LandContext) -> R
    /// An action's response, boxed; `nil` for the entries that return `Void`.
    let respond: @Sendable (R) -> (any ResponsePayload)?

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
