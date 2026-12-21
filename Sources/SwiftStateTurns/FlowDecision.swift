// #954 step 1a: a validated link's two stages, reachable only together (plan §3.4, D32).

/// What an owing commit link's apply returns (#546 B3-1c): the next link's value and the
/// commands the commit owes, which the engine stages with the step and commits through
/// `Turn.owe` after the step's final check. Not a `FlowValue`, so only the commit link's
/// builder spellings take it: no other link can owe.
///
/// `endingKeys` (#1679): core keys the commit ends, staged with the step like `owes` and ended
/// through `Turn.end` in the commit's step, after its final check; a settled step drops them.
/// A flow body has no `Turn`, so this is how a commit ends a key its decision retired (an
/// awaiting request's scope, a timer's key). Never a key the engine owns (an instance's flow key).
package struct FlowOwing<Next: FlowValue, Owed: PlainData & Sendable, Key: Hashable & Sendable>: Sendable {
    package let next: Next
    package let owes: [Owed]
    package let endingKeys: [Key]

    package init(_ next: Next, owes: [Owed], endingKeys: [Key] = []) {
        self.next = next
        self.owes = owes
        self.endingKeys = endingKeys
    }
}

/// What an apply produced, erased: the next link's value and what the link owes. Only an owing
/// commit link's apply owes; every other apply's `owes` is empty (Swift's static empty-array
/// storage, which allocates nothing).
package struct FlowApplied<M: FlowHost>: Sendable {
    package let value: any FlowValue
    package let owes: [M.Owed]
    /// The keys the commit ends (#1679, `FlowOwing.endingKeys`); empty for every other apply.
    package let endingKeys: [M.Key]

    package init(_ value: any FlowValue, owes: [M.Owed] = [], endingKeys: [M.Key] = []) {
        self.value = value
        self.owes = owes
        self.endingKeys = endingKeys
    }
}

/// A link's `validate` and `apply` (plan §3.4): `validate` reads the host and accepts with a plan
/// or refuses; `apply` writes the accepted plan and can't fail.
///
/// The two stages are private to this file, so no code can call `validate`, suspend or file
/// something, and then call `apply` (the foundation rule, D32). The engine runs them through
/// `run`, which takes no `Turn`: nothing can be requested, armed, queued or answered between
/// the two.
package struct FlowDecision<M: FlowHost>: Sendable {
    /// The two stages over the host's frame (plan §7.5): `validate` gets it `borrowing`, so a
    /// stage before the decision can't write it, and only `apply` gets it `inout`.
    private let decide: @Sendable (inout M, inout M.Frame, any FlowValue, () -> Void) -> Result<FlowApplied<M>, any Error>
    /// The type the two stages take (nil: an erased decision, which takes any value). A
    /// `.prepare` link's input is its request's result, which the engine checks against this
    /// before `run`.
    package let input: FlowTypeCheck?

    /// An erased decision over the host's frame.
    package init(
        validate: @escaping @Sendable (M, borrowing M.Frame, any FlowValue) -> FlowVerdict<any FlowValue>,
        apply: @escaping @Sendable (inout M, inout M.Frame, any FlowValue, any FlowValue) -> any FlowValue
    ) {
        input = nil
        decide = { host, frame, input, between in
            switch validate(host, frame, input) {
            case .accept(let plan):
                between()
                return .success(FlowApplied(apply(&host, &frame, input, plan)))
            case .refuse(let error):
                return .failure(error)
            }
        }
    }

    /// A typed link's two stages over the host's frame (`Flow`): `input` is cast from the
    /// carried value, and the plan stays typed between the two, since it never leaves the
    /// segment. `mismatch` names the link for the trap a value of another type takes. The trap
    /// is the engine's own invariant: a `.validate` link's input was written by the previous
    /// link of the same chain, whose types the builder checked, and a `.prepare` link's input (a
    /// request's result, which the host fills) has passed the engine's check against `input`
    /// before `run`.
    init<Input, Plan: Sendable, Output: FlowValue>(
        input: Input.Type,
        mismatch: @escaping @Sendable (any FlowValue) -> String,
        validate: @escaping @Sendable (M, borrowing M.Frame, Input) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, inout M.Frame, Input, Plan) -> Output
    ) {
        self.init(input: input, mismatch: mismatch, validate: validate, owingApply: { host, frame, input, plan in
            FlowOwing(apply(&host, &frame, input, plan), owes: [])
        })
    }

    /// An owing commit link's two stages (#546 B3-1c): `apply` returns the next value with the
    /// commands the commit owes. `validate` owes nothing: a refusal runs no apply, so it has
    /// nothing to stage.
    init<Input, Plan: Sendable, Output: FlowValue>(
        input: Input.Type,
        mismatch: @escaping @Sendable (any FlowValue) -> String,
        validate: @escaping @Sendable (M, borrowing M.Frame, Input) -> FlowVerdict<Plan>,
        owingApply apply: @escaping @Sendable (inout M, inout M.Frame, Input, Plan) -> FlowOwing<Output, M.Owed, M.Key>
    ) {
        self.input = FlowTypeCheck(Input.self)
        decide = { host, frame, erased, between in
            guard let input = erased as? Input else { preconditionFailure(mismatch(erased)) }
            switch validate(host, frame, input) {
            case .accept(let plan):
                between()
                let owing = apply(&host, &frame, input, plan)
                return .success(FlowApplied(owing.next, owes: owing.owes, endingKeys: owing.endingKeys))
            case .refuse(let error): return .failure(error)
            }
        }
    }

    /// Validates `input` against `host` and, when accepted, applies the plan at once. Returns
    /// the value `apply` returned with what it owes, or `validate`'s refusal. `between` runs after an accepting
    /// `validate` and before `apply`: the engine's debug hook for the deciding tripwire's cases
    /// (#1239), which pin the boundary itself.
    package func run(
        _ host: inout M, _ frame: inout M.Frame, _ input: any FlowValue, between: () -> Void = {}
    ) -> Result<FlowApplied<M>, any Error> {
        decide(&host, &frame, input, between)
    }
}

/// A frameless host's spelling (plan §7.5): the two stages take the model alone, wrapped in the
/// frame form with the empty frame.
extension FlowDecision where M.Frame == FlowNoFrame {
    package init(
        validate: @escaping @Sendable (M, any FlowValue) -> FlowVerdict<any FlowValue>,
        apply: @escaping @Sendable (inout M, any FlowValue, any FlowValue) -> any FlowValue
    ) {
        self.init(
            validate: { host, _, input in validate(host, input) },
            apply: { host, _, input, plan in apply(&host, input, plan) }
        )
    }

    init<Input, Plan: Sendable, Output: FlowValue>(
        input: Input.Type,
        mismatch: @escaping @Sendable (any FlowValue) -> String,
        validate: @escaping @Sendable (M, Input) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Input, Plan) -> Output
    ) {
        self.init(
            input: input, mismatch: mismatch,
            validate: { host, _, input in validate(host, input) },
            apply: { host, _, input, plan in apply(&host, input, plan) }
        )
    }

    /// `run` with the empty frame.
    package func run(
        _ host: inout M, _ input: any FlowValue, between: () -> Void = {}
    ) -> Result<FlowApplied<M>, any Error> {
        var frame = FlowNoFrame()
        return run(&host, &frame, input, between: between)
    }
}
