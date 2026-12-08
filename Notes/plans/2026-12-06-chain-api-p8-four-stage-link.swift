// #954 P8 (plan 2026-12-05-chain-api.md, rev 0.2): a link as #1097's four stages (D26). prepare and
// validate read the model only, resolve is the one stage that throws (it runs out of the core, as
// the link's effect), the seam checks run between resolve and validate, and apply writes and can't
// throw. A single DSL entry is a one-link chain. The names (`Verdict`, the stage labels) are
// placeholders until #1097 rev 3's signatures are cross-read.
// Run: swiftc -typecheck -swift-version 6 <this file>
// Negative cases: -DTHROW_IN_APPLY, -DWRITE_IN_VALIDATE, -DWRITE_IN_PREPARE, -DAWAIT_IN_APPLY,
// -DMISSING_FAILURE (a one-link chain without its failure exit).

struct Model { var players: [Int: String] = [:]; var reserved: Set<Int> = [] }
enum Effect: Sendable { case canJoin(Int), onJoin(Int) }
struct ResolverOutputs: Sendable { var ok: Bool }
struct Decided: Sendable { var player: Int }
enum Reply: Sendable { case joined, refused(String) }

/// #1097's verdict: validate accepts or refuses, and never writes.
enum Verdict<Refusal: Sendable>: Sendable { case accept, refuse(Refusal) }

protocol FlowPhase: Hashable, Sendable, CaseIterable, Comparable {}
enum JoinLink: FlowPhase { case canJoin, append, done }
enum ActionLink: FlowPhase { case only }

enum NoDrainExit {}; enum DrainExit {}
enum NoFailureExit {}; enum FailureExit {}

struct Flow<Phase: FlowPhase, Call: Sendable, Carried: Sendable, Drain, Failure> {
    var links: [Phase] = []
}
func flow<Phase: FlowPhase, Call: Sendable>(_ phase: Phase.Type, call: Call.Type)
    -> Flow<Phase, Call, Call, NoDrainExit, NoFailureExit> { Flow() }

extension Flow {
    /// One link, four stages. `prepare` and `validate` get the model as a value (read-only);
    /// the effect `prepare` returns is resolved out of the core (the only stage that throws);
    /// the engine runs the seam checks on the result, then `validate`, then `apply`.
    func link<Resolved: Sendable, Next: Sendable>(
        _ name: Phase, resolving: Resolved.Type, yields: Next.Type,
        prepare: @escaping (Model, Carried) -> Effect,
        validate: @escaping (Model, Resolved) -> Verdict<String>,
        apply: @escaping (inout Model, Resolved) -> Next
    ) -> Flow<Phase, Call, Next, Drain, Failure> { .init(links: links + [name]) }
}
extension Flow where Drain == NoDrainExit {
    func onDrain(_ body: @escaping (inout Model, Phase) -> Reply) -> Flow<Phase, Call, Carried, DrainExit, Failure> { .init(links: links) }
}
extension Flow where Failure == NoFailureExit {
    func onFailure(_ body: @escaping (inout Model, Phase, any Error) -> Reply) -> Flow<Phase, Call, Carried, Drain, FailureExit> { .init(links: links) }
}
struct CompleteFlow<Phase: FlowPhase> { let links: [Phase] }
extension Flow where Drain == DrainExit, Failure == FailureExit, Carried == Reply {
    func end() -> CompleteFlow<Phase> { CompleteFlow(links: links) }
}

struct JoinCall: Sendable { var player: Int }

let join: CompleteFlow<JoinLink> = flow(JoinLink.self, call: JoinCall.self)
    .link(.canJoin, resolving: ResolverOutputs.self, yields: Decided.self,
          prepare: { model, call in
#if WRITE_IN_PREPARE
              model.reserved.insert(call.player)
#endif
              return .canJoin(call.player) },
          validate: { model, outputs in
#if WRITE_IN_VALIDATE
              model.reserved.removeAll()
#endif
              return outputs.ok ? .accept : .refuse("denied") },
          apply: { model, outputs in
#if THROW_IN_APPLY
              if !outputs.ok { throw CancellationError() }
#endif
#if AWAIT_IN_APPLY
              await Task.yield()
#endif
              model.reserved.insert(1); return Decided(player: 1) })
    .link(.append, resolving: ResolverOutputs.self, yields: Reply.self,
          prepare: { model, decided in .onJoin(decided.player) },
          validate: { model, outputs in model.reserved.contains(1) ? .accept : .refuse("stale") },
          apply: { model, outputs in model.players[1] = "p"; return .joined })
    .onDrain { model, phase in .refused("landShuttingDown") }
    .onFailure { model, phase, error in .refused("\(error)") }
    .end()

/// A single DSL entry (an action with resolvers) is a one-link chain.
struct ActionCall: Sendable { var id: Int }
let action: CompleteFlow<ActionLink> = flow(ActionLink.self, call: ActionCall.self)
    .link(.only, resolving: ResolverOutputs.self, yields: Reply.self,
          prepare: { model, call in .canJoin(call.id) },
          validate: { model, outputs in outputs.ok ? .accept : .refuse("invalid") },
          apply: { model, outputs in model.reserved.insert(2); return .joined })
    .onDrain { model, phase in .refused("landShuttingDown") }
#if !MISSING_FAILURE
    .onFailure { model, phase, error in .refused("\(error)") }
#endif
    .end()
