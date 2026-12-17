// expect-error: FlowSignalStart
import SwiftStateTurns
// #1637 PR 1b-2 (N9): a plain flow's start can't be signalled; only a `FlowSignalStart` takes a signal.
func signalAPlainStart<M: FlowHost>(_ model: inout M, _ start: FlowStart<M, FlowCaller, Int>,
                                    _ instance: FlowInstanceID, _ frame: inout M.Frame, _ turn: inout Turn<M>) {
    _ = model.flowSignal(start, instance: instance, 1, &frame, &turn)
}
