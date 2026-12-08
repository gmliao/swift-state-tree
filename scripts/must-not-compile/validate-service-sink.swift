// expect-error: requires that 'StatsSink' conform to 'PureLandService'
// validate reads pure services only (#855): it can't fetch a sink, because replay runs validate
// again and drops sinks.
import SwiftStateTree

final class StatsSink: LandSinkService, @unchecked Sendable {
    func note() {}
}

let validateServiceSink = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self).validate { (_: SnippetState, _: SnippetAction, ctx: ValidateContext) -> Verdict<Void> in
            ctx.services.get(StatsSink.self)?.note()
            return .accept
        } apply: { (state: inout SnippetState, _: SnippetAction, _: LandContext) in
            SnippetResponse(total: state.total)
        }
    }
}
