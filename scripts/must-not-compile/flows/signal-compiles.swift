// expect: compiles
import SwiftStateTurns
// #1637 PR 1b: a signal flow shares every builder with a plain one; its step has `onSignal`,
// its `end()` keeps the signal type, and a pre-commit step of a plain flow still parks the caller.
enum SnippetSignal: FlowValue { case mark, cancel; static func _plainDataCheck() {} }
func signalCompiles<M: FlowHost>(_: M.Type, key: M.BarrierKey) {
    let signalled: TypedSignalFlow<M, FlowCaller, Int, SnippetSignal> = M.signalFlow("s", call: Int.self, signal: SnippetSignal.self, group: { "g\($0)" })
        .step("s", yields: Int.self) { _, _, _, wake, answer in
            switch consume wake {
            case .first: return .keep()
            default:
                if let token = consume answer { return .exit(.done(1), answer: token.reply(1)) }
                return .exit(.done(1))
            }
        } onSignal: { model, _, _, signal, answer in
            switch signal {
            case .mark: return .keep()
            case .cancel:
                if let token = consume answer { return .open(0, answer: token.reply(0)) }
                return .open(0)
            }
        }
        .onDrain { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onSuperseded { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onCancelled { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onFailure { _, _, error in .failed(error) }
        .end()
    let plain: TypedFlow<M, FlowCaller, Int> = M.flow("p", call: Int.self)
        .step("s", yields: Int.self) { _, _, _, _, _ in .wait(key) }
        .onDrain { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onSuperseded { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onCancelled { _, _ in .refused(FlowError.deadline(link: 0)) }
        .onFailure { _, _, error in .failed(error) }
        .end()
    _ = (signalled, plain)
}
