// #954 step 1a: a validated link's two stages, reachable only together (plan §3.4, D32).

/// A link's `validate` and `apply` (plan §3.4): `validate` reads the host and accepts with a plan
/// or refuses; `apply` writes the accepted plan and can't fail.
///
/// The two stages are private to this file, so no code can call `validate`, suspend or file
/// something, and then call `apply` (the foundation rule, D32). The engine runs them through
/// `run`, which takes no `Turn`: nothing can be requested, armed, queued or answered between
/// the two.
package struct FlowDecision<M: FlowHost>: Sendable {
    private let decide: @Sendable (inout M, any FlowValue) -> Result<any FlowValue, any Error>

    package init(
        validate: @escaping @Sendable (M, any FlowValue) -> FlowVerdict<any FlowValue>,
        apply: @escaping @Sendable (inout M, any FlowValue, any FlowValue) -> any FlowValue
    ) {
        decide = { host, input in
            switch validate(host, input) {
            case .accept(let plan): .success(apply(&host, input, plan))
            case .refuse(let error): .failure(error)
            }
        }
    }

    /// A typed link's two stages (`Flow`): `input` is cast from the carried value, and the plan
    /// stays typed between the two, since it never leaves the segment. `mismatch` names the link
    /// for the trap a carried value of another type takes (a bug in the flow's lowering).
    package init<Input, Plan: Sendable, Output: FlowValue>(
        input: Input.Type,
        mismatch: @escaping @Sendable (any FlowValue) -> String,
        validate: @escaping @Sendable (M, Input) -> FlowVerdict<Plan>,
        apply: @escaping @Sendable (inout M, Input, Plan) -> Output
    ) {
        decide = { host, erased in
            guard let input = erased as? Input else { preconditionFailure(mismatch(erased)) }
            switch validate(host, input) {
            case .accept(let plan): return .success(apply(&host, input, plan))
            case .refuse(let error): return .failure(error)
            }
        }
    }

    /// Validates `input` against `host` and, when accepted, applies the plan at once. Returns
    /// the value `apply` returned, or `validate`'s refusal.
    func run(_ host: inout M, _ input: any FlowValue) -> Result<any FlowValue, any Error> {
        decide(&host, input)
    }
}
