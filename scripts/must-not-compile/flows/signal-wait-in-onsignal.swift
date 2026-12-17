// expect-error: 'FlowCallerWaits
import SwiftStateTurns
// #1637 PR 1b: `onSignal` can't park the caller (Q-1b-2 (a)), even with a valid key.
enum SnippetSignal: FlowValue { case mark; static func _plainDataCheck() {} }
func waitInOnSignal<M: FlowHost>(_: M.Type, key: M.BarrierKey) {
    _ = M.signalFlow("s", call: Int.self, signal: SnippetSignal.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .keep() } onSignal: { _, _, _, _, _ in .wait(key) }
}
