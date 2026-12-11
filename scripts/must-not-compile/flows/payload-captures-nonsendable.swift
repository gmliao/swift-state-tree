// expect-error: capture of 'counter' with non-Sendable type 'Counter' in a '@Sendable' closure
import SwiftStateTurns
// #1321: a `Sendable` payload can't smuggle a non-`Sendable` value in through a closure it holds:
// the turn-side `prepare` builds the payload, and the worker runs the closure off the turn.
final class Counter { var count = 0 }
struct Reads: Sendable { let read: @Sendable () -> Int }
func payloadCapturesNonSendable<M: FlowHost>(_: M.Type) {
    _ = M.flow("w", call: Int.self)
        .prepare("w", resolving: Int.self, yields: Int.self, carrying: Reads.self) { _, _, value in
            let counter = Counter()
            return FlowAsk(value, payload: Reads(read: { counter.count }))
        } run: { ask, payload, _ in
            ask + payload.read()
        } validate: { _, _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, _, value, _ in value }
}
