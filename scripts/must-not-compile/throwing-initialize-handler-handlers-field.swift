// expect-error: 'InitializeHandler<SnippetState>'
// InitializeHandler has no public init (#593, #1097): only the DSL builds one, so a hand-built
// definition can't put a throwing body in `onInitialize`.
import SwiftStateTree

func throwingInitializeHandler() -> LifetimeHandlers<SnippetState> {
    var handlers = LifetimeHandlers<SnippetState>()
    handlers.onInitialize = InitializeHandler<SnippetState> { (state: inout SnippetState, _: LandContext) in
        state.total = 1
        if state.total > 0 { throw SnippetError() }
    }
    return handlers
}
