// expect-error: initializer is inaccessible due to 'package' protection level
// LifetimeConfig.onInitialize (the DSL's config) holds an InitializeHandler, which only the DSL
// builds (#593, #1097): it has no public init, so a hand-built config can't put in a body the
// chain's validate and apply wouldn't check, a throwing one included. Pinned on the access error
// for the reason throwing-initialize-handler-handlers-field.swift gives.
import SwiftStateTree

func throwingInitializeConfig() -> LifetimeConfig<SnippetState> {
    var config = LifetimeConfig<SnippetState>()
    config.onInitialize = InitializeHandler<SnippetState> { (state: inout SnippetState, _: LandContext) in
        state.total = 1
        if state.total > 0 { throw SnippetError() }
    }
    return config
}
