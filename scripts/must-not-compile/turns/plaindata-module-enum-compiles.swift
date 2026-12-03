// expect: compiles
import SwiftStateTurns

// Declarations named `SwiftStateTurns` in the module (a type, a generic parameter, a static
// member) don't reach the expansion, which names the core with a module selector (#776).
enum SwiftStateTurns {}
protocol Payload: PlainData, Sendable {}
@PlainData
struct Move: Payload {
    static let SwiftStateTurns = 0
    var dx: Int
}
@PlainData
struct Box<T> {
    var value: T
    var all: [any Payload]
    var byName: [String: any Payload]
}
@PlainData
struct Wrap<SwiftStateTurns> {
    var value: SwiftStateTurns
}
@PlainData
enum Step {
    case move(Move)
    case wait
}
