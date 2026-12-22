// expect-error: has no member 'flowBegin(_:replyToken:value:_:)'
import SwiftStateTurns
// #1741 S3: only a conversation replier begins with a reply token; a default host's terminal
// reply would be nil, and the engine would owe nothing on the instance's other exits.
// The row names the method by its full name instead of calling it: a call makes the compiler
// pick the closest of several `flowBegin` overloads to complain about, which differs between
// compiler versions, while a full name has one answer. It covers the erased and the typed begin
// (one full name). If the token begin moved onto `FlowHost`, the error would become "cannot
// reference 'mutating' method as function value", and this row would go red.
func tokenBeginOnADefaultHost<M: FlowHost>(_: M.Type) where M.Frame == FlowNoFrame {
    _ = M.flowBegin(_:replyToken:value:_:)
}
