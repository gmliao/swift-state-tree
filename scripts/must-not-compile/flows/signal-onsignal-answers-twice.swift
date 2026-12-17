// expect-error: consumed more than once
import SwiftStateTurns
// #1637 PR 1b: `onSignal`'s token answers once, as a body's does.
enum SnippetSignal: FlowValue { case mark; static func _plainDataCheck() {} }
func onSignalAnswersTwice<M: FlowHost>(_: M.Type) {
    _ = M.signalFlow("s", call: Int.self, signal: SnippetSignal.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .keep() } onSignal: { _, _, _, _, answer in
            if let token = consume answer {
                _ = token.reply(1)
                return .open(1, answer: token.reply(1))
            }
            return .keep()
        }
}
