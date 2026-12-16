// PROBE #1637 Review pin 2: the answer token beside the wake in one ~Copyable step (SE-0429).
protocol FlowValue: Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}
struct FlowOpaquePayload: ~Copyable { var box: AnyObject? = nil }
struct FlowReply: ~Copyable { let instance: Int; let value: any FlowValue }
struct FlowAnswerToken: ~Copyable {
    let instance: Int
    consuming func reply(_ value: any FlowValue) -> FlowReply { FlowReply(instance: instance, value: value) }
}
enum Wake: ~Copyable {
    case first(payload: FlowOpaquePayload)
    case result(Int, payload: FlowOpaquePayload)
    case failure, timer, released
    case signal(String)
}
struct Step: ~Copyable {            // no deinit: partial consumption allowed
    let instance: Int
    var wake: Wake
    var answer: FlowAnswerToken?
}
enum Then { case keep, exit, open }
struct Next: ~Copyable {
    var then: Then
    var answer: FlowReply?
    init(_ then: Then, answer: consuming FlowReply? = nil) { self.then = then; self.answer = answer }
}
typealias Body = (inout Int, consuming Step) -> Next
