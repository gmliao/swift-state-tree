// expect: compiles
import SwiftStateTurns
// #1741 S3 (the control): a conversation replier begins with a reply token, erased and typed.
func tokenBeginOnAReplier<M: ConversationReplier>(_ model: inout M, _ turn: inout Turn<M>,
                                                  _ start: FlowStart<M, FlowTrigger, Int>) where M.Frame == FlowNoFrame {
    model.flowBegin(0, replyToken: 7, value: 1, &turn)
    model.flowBegin(start, replyToken: 8, value: 1, &turn)
}
