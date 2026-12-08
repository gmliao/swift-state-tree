// KeeperStepBench's land (#1097 §8, §10): a small tickless land declared outside SwiftStateTree, as
// an app declares one. Two actions, one per kind: `BenchPlainAction` is applied in the input turn
// that takes it; `BenchResolvedAction` has a resolver, so it takes the job path (request, effect,
// completion turn). The gate (Benchmarks/KeeperStepBench/gate.sh) also compiles this file into
// SwiftStateTree for its M build, so it names nothing outside the two files but the library's
// public API, and its `import SwiftStateTree` is the line the gate drops there.

import Foundation
import SwiftStateTree

@StateNodeBuilder
struct BenchState: StateNodeProtocol {
    @Sync(.broadcast)
    var hp: Int = 100

    @Sync(.broadcast)
    var mp: Int = 50

    init() {}
}

@Payload
struct BenchPlainAction: ActionPayload {
    typealias Response = BenchAck
    let delta: Int
}

@Payload
struct BenchResolvedAction: ActionPayload {
    typealias Response = BenchAck
    let delta: Int
}

@Payload
struct BenchAck: ResponsePayload {
    let hp: Int
    let mp: Int
}

@PlainData
struct BenchResolverOutput: ResolverOutput {
    let delta: Int
}

/// Returns at once: the action still takes the job path.
@PlainData
struct BenchResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = BenchResolverOutput
    let delta: Int

    func resolve(_ deps: NoServices) async throws -> BenchResolverOutput {
        BenchResolverOutput(delta: delta)
    }
}

func benchDefinition() -> LandDefinition<BenchState> {
    Land("keeper-step-bench", using: BenchState.self) {
        Rules {
            HandleAction(BenchPlainAction.self) { state, action, _ in
                state.hp &+= action.delta
                return BenchAck(hp: state.hp, mp: state.mp)
            }
            HandleAction(BenchResolvedAction.self).prepare { _, action, _ in BenchResolver(delta: action.delta) } apply: {
                state, action, _, _ in
                state.hp &+= action.delta
                return BenchAck(hp: state.hp, mp: state.mp)
            }
        }
    }
}
