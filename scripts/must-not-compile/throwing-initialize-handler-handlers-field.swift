// expect-error: initializer is inaccessible due to 'package' protection level
// InitializeHandler has no public init (#593, #1097): only the DSL builds one, so a hand-built
// definition can't put a throwing body in `onInitialize`. The pin is the access error on
// purpose: the DSL is the only way in, and its throwing forms are refused by
// throw-in-single-oninitialize and throw-in-oninitialize-apply. A public init added later
// changes this error (the body compiles, or its throw is refused instead), so the check fails
// and the snippet gets reviewed. The second error the compiler gives here ("cannot conform to
// 'StagedEntry'") isn't about the throw: any closure gives it.
import SwiftStateTree

func throwingInitializeHandler() -> LifetimeHandlers<SnippetState> {
    var handlers = LifetimeHandlers<SnippetState>()
    handlers.onInitialize = InitializeHandler<SnippetState> { (state: inout SnippetState, _: LandContext) in
        state.total = 1
        if state.total > 0 { throw SnippetError() }
    }
    return handlers
}
