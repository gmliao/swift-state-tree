// expect-error: cannot convert value of type 'String'
import SwiftStateTurns
// #1637 PR 1b-2 (N8): a typed start takes a signal of its flow's own type only.
func wrongTypedSignal<M: FlowHost>(_ model: inout M, _ start: FlowSignalStart<M, FlowCaller, Int, Int>,
                                   _ instance: FlowInstanceID, _ frame: inout M.Frame, _ turn: inout Turn<M>) {
    _ = model.flowSignal(start, instance: instance, "mark", &frame, &turn)
}
