// expect-error: 'FlowCallerWaits
import SwiftStateTurns
// #1637 PR 1b: no step of a signal flow parks the caller, its main body included (S2', plan §3.2.2).
enum SnippetSignal: FlowValue { case mark; static func _plainDataCheck() {} }
func waitInSignalStepBody<M: FlowHost>(_: M.Type, key: M.BarrierKey) {
    _ = M.signalFlow("s", call: Int.self, signal: SnippetSignal.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .wait(key) } onSignal: { _, _, _, _, _ in .keep() }
}
