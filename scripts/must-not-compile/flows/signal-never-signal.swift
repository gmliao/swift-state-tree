// expect-error: conform to 'FlowValue'
import SwiftStateTurns
// #1637 PR 1b: a signal is a `FlowValue`; `Never` is `PlainData` only (the Codex track's C2).
func neverSignal<M: FlowHost>(_: M.Type) {
    _ = M.signalFlow("s", call: Int.self, signal: Never.self)
}
