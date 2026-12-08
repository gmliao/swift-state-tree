// expect: compiles
// A handler fetches a pure service and a sink, in an action, a tick and AfterFinalize; validate
// fetches the pure one (#855).
import SwiftStateTree

struct PriceCatalog: PureLandService {
    let price: Int
}

final class StatsSink: LandSinkService, @unchecked Sendable {
    func note(_ value: Int) {}
}

let handlerServiceMarked = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self).validate { (_: SnippetState, action: SnippetAction, ctx: ValidateContext) -> Verdict<Int> in
            .accept(action.amount * (ctx.services.get(PriceCatalog.self)?.price ?? 1))
        } apply: { (state: inout SnippetState, _: SnippetAction, cost: Int, ctx: LandContext) in
            state.total += cost
            ctx.services.get(StatsSink.self)?.note(cost)
            return SnippetResponse(total: state.total)
        }
    }
    Lifetime {
        Tick(every: .seconds(1)) { state, ctx in
            state.total += ctx.services.get(PriceCatalog.self)?.price ?? 0
            ctx.services.get(StatsSink.self)?.note(state.total)
        }
        AfterFinalize { state, ctx in
            ctx.services.get(StatsSink.self)?.note(state.total)
        }
    }
}
