// expect-error: 'TypedSignalFlow
import SwiftStateTurns
// #1637 PR 1b: a plain flow's `end()` isn't a signal flow.
enum SnippetSignal: FlowValue { case mark; static func _plainDataCheck() {} }
func plainEndAsSignalFlow<M: FlowHost>(_: M.Type) {
    let _: TypedSignalFlow<M, FlowCaller, Int, SnippetSignal> = M.flow("p", call: Int.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .keep() }
        .onDrain { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onSuperseded { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onCancelled { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}
