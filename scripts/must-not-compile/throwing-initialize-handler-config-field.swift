// expect-error: 'InitializeHandler<SnippetState>'
// LifetimeConfig.onInitialize (the DSL's config) holds an InitializeHandler, which only the DSL
// builds (#593, #1097): it has no public init, so a hand-built config can't put in a body the
// chain's validate and apply wouldn't check, a throwing one included.
import SwiftStateTree

func throwingInitializeConfig() -> LifetimeConfig<SnippetState> {
    var config = LifetimeConfig<SnippetState>()
    config.onInitialize = InitializeHandler<SnippetState> { (state: inout SnippetState, _: LandContext) in
        state.total = 1
        if state.total > 0 { throw SnippetError() }
    }
    return config
}
