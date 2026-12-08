// #954 step 1a: a validated link's two stages, reachable only together (plan §3.4, D32).

/// A link's `validate` and `apply` (plan §3.4): `validate` reads the host and accepts with a plan
/// or refuses; `apply` writes the accepted plan and can't fail.
///
/// The two stages are private to this file, so no code can call `validate`, suspend or file
/// something, and then call `apply` (the foundation rule, D32). The engine runs them through
/// `run`, which takes no `Turn`: nothing can be requested, armed, queued or answered between
/// the two.
package struct FlowDecision<M: FlowHost>: Sendable {
    private let validate: @Sendable (M, M.FlowValue) -> FlowVerdict<M.FlowValue>
    private let apply: @Sendable (inout M, M.FlowValue, M.FlowValue) -> M.FlowValue

    package init(
        validate: @escaping @Sendable (M, M.FlowValue) -> FlowVerdict<M.FlowValue>,
        apply: @escaping @Sendable (inout M, M.FlowValue, M.FlowValue) -> M.FlowValue
    ) {
        self.validate = validate
        self.apply = apply
    }

    /// Validates `input` against `host` and, when accepted, applies the plan at once. Returns
    /// the value `apply` returned, or `validate`'s refusal.
    func run(_ host: inout M, _ input: M.FlowValue) -> Result<M.FlowValue, any Error> {
        switch validate(host, input) {
        case .accept(let plan):
            return .success(apply(&host, input, plan))
        case .refuse(let error):
            return .failure(error)
        }
    }
}
