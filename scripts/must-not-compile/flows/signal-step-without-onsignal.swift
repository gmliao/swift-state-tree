// expect-error: 'FlowNoSignals' be equivalent
import SwiftStateTurns
// #1637 PR 1b: a signal flow's step needs `onSignal` (plan §3.2.1, Q1: required).
enum SnippetSignal: FlowValue { case mark; static func _plainDataCheck() {} }
func signalStepWithoutOnSignal<M: FlowHost>(_: M.Type) {
    _ = M.signalFlow("s", call: Int.self, signal: SnippetSignal.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .keep() }
}
