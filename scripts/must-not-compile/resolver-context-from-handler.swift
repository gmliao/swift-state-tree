// expect-error: missing argument for parameter 'services'
// A handler can't copy its land context's full services into a ResolverContext (#1019): the
// public init takes the services as an argument, so a handler passes only what it built itself.
import SwiftStateTree

let resolverContextFromHandler = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self) { state, _, ctx in
            _ = ResolverContext(landContext: ctx, currentState: state).services
            return SnippetResponse(total: state.total)
        }
    }
}
