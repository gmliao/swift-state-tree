// expect-error: conform to 'ConversationReplier'
import SwiftStateTurns
// #1741 S3: only a conversation replier begins with a reply token; a default host's terminal
// reply would be nil, and the engine would owe nothing on the instance's other exits.
func tokenBeginOnADefaultHost<M: FlowHost>(_ model: inout M, _ turn: inout Turn<M>) where M.Frame == FlowNoFrame {
    model.flowBegin(0, replyToken: 7, value: 1, &turn)
}
