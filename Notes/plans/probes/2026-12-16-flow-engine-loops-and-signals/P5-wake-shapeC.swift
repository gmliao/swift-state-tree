// PROBE #1637 D5: a noncopyable payload in the step wake, through the erased link and a typed wrapper.
protocol FlowValue: Sendable {}
extension Int: FlowValue {}
extension String: FlowValue {}

/// Opaque: no read, no presence test; only movable.
struct FlowOpaquePayload: ~Copyable {
    fileprivate var box: AnyObject?
    static var empty: FlowOpaquePayload { FlowOpaquePayload(box: nil) }
}

struct FlowAsk: ~Copyable {
    var label: String
    var payload: FlowOpaquePayload
    init(_ label: String, payload: consuming FlowOpaquePayload) { self.label = label; self.payload = payload }
}

enum FlowStepWake: ~Copyable {
    case first(payload: FlowOpaquePayload)
    case result(any FlowValue, payload: FlowOpaquePayload)
    case failure
    case timer
    case released
    case signal(any FlowValue)
}

struct FlowStep: ~Copyable {
    var instance: Int
    let call: String
    var canAnswer: Bool
    var wake: FlowStepWake
    var now: Int
}

enum FlowStepThen: ~Copyable {
    case request(FlowAsk)
    case keep
    case idle
    case wait
    case open
    case exit
}

struct FlowStepNext: ~Copyable {
    var then: FlowStepThen
    var answer: (any FlowValue)?
    var owes: [String] = []
    init(_ then: consuming FlowStepThen, answer: (any FlowValue)? = nil) { self.then = then; self.answer = answer }
}

// Erased link, as the engine stores it.
struct Model { var count = 0 }
struct Frame { var tries = 0 }
typealias ErasedBody = (inout Model, inout Frame, consuming FlowStep) -> FlowStepNext
enum FlowLink { case step(ErasedBody) }

// Typed wake and typed step (the builder's view).
enum TypedWake<R: FlowValue, S: FlowValue>: ~Copyable {
    case first(payload: FlowOpaquePayload)
    case result(R, payload: FlowOpaquePayload)
    case failure, timer, released
    case signal(S)
}
struct TypedStep<R: FlowValue, S: FlowValue>: ~Copyable {
    var instance: Int
    var canAnswer: Bool
    var wake: TypedWake<R, S>
}

struct TypedFlow<R: FlowValue, S: FlowValue> {
    var links: [FlowLink] = []
    mutating func step(resolves: R.Type, signals: S.Type,
                       _ body: @escaping (inout Model, inout Frame, consuming TypedStep<R, S>) -> FlowStepNext) {
        links.append(.step { m, f, erased in body(&m, &f, Self.typed(erased)) })
    }
    static func typed(_ e: consuming FlowStep) -> TypedStep<R, S> {
        let instance = e.instance, canAnswer = e.canAnswer
            let typed: TypedWake<R, S>
            switch consume e.wake {
            case .first(let p): typed = .first(payload: p)
            case .result(let v, let p): typed = .result(v as! R, payload: p)
            case .failure: typed = .failure
            case .timer: typed = .timer
            case .released: typed = .released
            case .signal(let v): typed = .signal(v as! S)
            }
        return TypedStep(instance: instance, canAnswer: canAnswer, wake: typed)
    }
}

// A body: rounds driven by the wake; payload moved into the next request.
var flow = TypedFlow<Int, String>()
flow.step(resolves: Int.self, signals: String.self) { m, f, step in
    let canAnswer = step.canAnswer
    switch consume step.wake {
    case .first(let payload):
        return FlowStepNext(.request(FlowAsk("load", payload: payload)))
    case .result(let v, let payload):
        m.count += v
        if v < 3 { f.tries += 1; return FlowStepNext(.request(FlowAsk("again", payload: payload))) }
        _ = consume payload
        return FlowStepNext(.exit, answer: canAnswer ? m.count : nil)
    case .failure: return FlowStepNext(.exit)
    case .timer: return FlowStepNext(.exit)
    case .released: return FlowStepNext(.exit)
    case .signal(let s):
        return FlowStepNext(s == "stop" ? .exit : .keep)
    }
}

// The engine's call.
var m = Model(), f = Frame()
if case .step(let body) = flow.links[0] {
    let next = body(&m, &f, FlowStep(instance: 1, call: "c", canAnswer: true, wake: .result(5, payload: .empty), now: 0))
    switch consume next.then {
    case .request(let ask): print("request", ask.label)
    case .exit: print("exit", m.count)
    default: print("other")
    }
}
