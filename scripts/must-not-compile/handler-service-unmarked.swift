// expect-error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService
// A handler can't fetch a service that is neither marker (#855): read it in a resolver.
import SwiftStateTree

struct UnmarkedClock: Sendable {}

let handlerServiceUnmarked = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self) { state, _, ctx in
            _ = ctx.services.get(UnmarkedClock.self)
            return SnippetResponse(total: state.total)
        }
    }
}
