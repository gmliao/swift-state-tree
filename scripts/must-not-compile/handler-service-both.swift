// expect-error: ambiguous use of 'get'
// A service is pure or a sink, never both (#855): a handler's fetch of one with both markers is
// ambiguous. An unavailable overload for that type can't carry a message, because it drops out
// of overload ranking.
import SwiftStateTree

struct PureAndSink: PureLandService, LandSinkService {}

let handlerServiceBoth = Land("snippet", using: SnippetState.self) {
    Lifetime {
        Tick(every: .seconds(1)) { _, ctx in
            _ = ctx.services.get(PureAndSink.self)
        }
    }
}
