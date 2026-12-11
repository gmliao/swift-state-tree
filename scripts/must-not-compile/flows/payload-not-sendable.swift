// expect-error: type 'NotSendable' does not conform to the 'Sendable' protocol
import SwiftStateTurns
// #1321: a carried payload is `Sendable`. A class with mutable state isn't, so the link that
// would carry it doesn't build.
final class NotSendable { var count = 0 }
func payloadNotSendable<M: FlowHost>(_: M.Type) {
    _ = M.flow("w", call: Int.self)
        .prepare("w", resolving: Int.self, yields: Int.self, carrying: NotSendable.self) { _, _, value in
            FlowAsk(value, payload: NotSendable())
        } run: { ask, payload, _ in
            ask + payload.count
        } validate: { _, _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, _, value, _ in value }
}
