// The execution domain: actors that share one serial executor (#1533,
// Notes/plans/2026-12-14-turn-execution-domain.md).

/// One serial executor, owned by the domain and shared by its members.
///
/// A land's keeper, its turn core and its transport adapter run on one serial executor so that
/// code can cross between them synchronously (`assumeIsolated`) inside one turn. The domain is
/// that executor's owner: an empty actor that holds nothing, so it closes no cycle, and the
/// members hold it. A member takes its `unownedExecutor` from the conformance, never from a
/// declaration of its own (`DomainMember`), so which executor a member runs on is its domain's,
/// said once where the member is built. Public because a public actor (the keeper) conforms: the
/// witness of `Actor.unownedExecutor` must be as visible as the conformance.
public actor TurnDomain {
    public init() {}
}

/// An actor that runs on its domain's executor.
///
/// The conformance supplies `unownedExecutor`: a member declares `let domain` (a stored `let`,
/// bound at construction) and nothing else about its executor, on its own declaration. This
/// repository's lint checks it (`scripts/lint-turns.sh` and `TurnRulesLintTests`, the `domain`
/// rule: a stored `let domain` outside any `#if`, no `var` or computed `domain` anywhere, no
/// `unownedExecutor` of its own, no conformance in an extension), because the compiler can't: a
/// member that declared its own executor, or whose `domain` could change, would still say it is
/// in the domain and run on another executor, trapping at its first synchronous call.
///
/// **Conformance is not proof of a shared executor.** The lint reads this package only. Another
/// module's actor can conform, retroactively or with a computed `domain`, and the lint sees
/// neither; it doesn't see a refinement through a `where Self: DomainMember` clause or a
/// conformance through a typealias; and an actor can return the right stored `domain` and still
/// declare an executor of its own. So nothing may trust conformance alone: a call that crosses
/// between members checks its callee's `domain` against its caller's, and the callee's executor
/// itself, before it is made, and a mismatch stops the process there (the handles of the plan's
/// PR 4), instead of a later trap in `assumeIsolated` or, worse, none.
public protocol DomainMember: Actor {
    /// A stored `let` (a lint checks it).
    nonisolated var domain: TurnDomain { get }
}

extension DomainMember {
    /// The domain's executor, the same value its own default actor executor gives.
    public nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
}
