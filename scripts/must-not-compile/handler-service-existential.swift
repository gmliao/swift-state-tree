// expect-error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService
// An existential doesn't conform to the marker it names (#855): register the concrete type.
import SwiftStateTree

protocol Catalog: PureLandService {}

let handlerServiceExistential = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self) { state, _, ctx in
            _ = ctx.services.get((any Catalog).self)
            return SnippetResponse(total: state.total)
        }
    }
}
