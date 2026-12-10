// #954 step 1a: a validated link's two stages, reachable only together (plan §3.4, D32).

/// A link's `validate` and `apply` (plan §3.4): `validate` reads the host and accepts with a plan
/// or refuses; `apply` writes the accepted plan and can't fail.
///
/// The two stages are private to this file, so no code can call `validate`, suspend or file
/// something, and then call `apply` (the foundation rule, D32). The engine runs them through
/// `run`, which takes no `Turn`: nothing can be requested, armed, queued or answered between
/// the two.
package struct FlowDecision<M: FlowHost>: Sendable {
    private let decide: @Sendable (inout M, any FlowValue, () -> Void) -> Result<any FlowValue, any Error>
    /// The type the two stages take (nil: an erased decision, which takes any value). A
    /// `.prepare` link's input is its request's result, which the engine checks against this
    /// before `run`.
    package let input: FlowTypeCheck?

    package init(
        validate: @escaping @Sendable (M, any FlowValue) -> FlowVerdict<any FlowValue>,
        apply: @escaping @Sendable (inout M, any FlowValue, any FlowValue) -> any FlowValue
    ) {
        input = nil
        decide = { host, input, between in
            switch validate(host, input) {
            case .accept(let plan):
                between()
                return .success(apply(&host, input, plan))
            case .refuse(let error):
                return .failure(error)
            }
        }
    }

    /// A typed link's two stages (`Flow`): `input` is cast from the carried value, and the plan
    /// stays typed between the two, since it never leaves the segment. `mismatch` names the link
    /// for the trap a value of another type takes. The trap is the engine's own invariant: a
    /// `.validate` link's input was written by the previous link of the same chain, whose types
    /// the builder checked, and a `.prepare` link's input (a request's result, which the host
    /// fills) has passed the engine's check against `input` before `run`.
    init<Input, Plan: Sendable, Output: FlowValue>(
        input: Input.Type,
        mismatch: @escaping @Sendable (any FlowValue) -> String,
        validate: @escaping @Sendable (M, Input) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Input, Plan) -> Output
    ) {
        self.input = FlowTypeCheck(Input.self)
        decide = { host, erased, between in
            guard let input = erased as? Input else { preconditionFailure(mismatch(erased)) }
            switch validate(host, input) {
            case .accept(let plan):
                between()
                return .success(apply(&host, input, plan))
            case .refuse(let error): return .failure(error)
            }
        }
    }

    /// Validates `input` against `host` and, when accepted, applies the plan at once. Returns
    /// the value `apply` returned, or `validate`'s refusal. `between` runs after an accepting
    /// `validate` and before `apply`: the engine's debug hook for the deciding tripwire's cases
    /// (#1239), which pin the boundary itself.
    package func run(
        _ host: inout M, _ input: any FlowValue, between: () -> Void = {}
    ) -> Result<any FlowValue, any Error> {
        decide(&host, input, between)
    }
}
