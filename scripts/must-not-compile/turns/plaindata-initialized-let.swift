// expect-error: 'maxSpeed' is a 'let' with an initial value, which decoding never sets; make it a 'var', set it in an initializer instead, or make it a 'static let' for a constant
import SwiftStateTurns

// Not Codable, so nothing decodes it today. Still refused: one rule for every stored let, the
// type may gain Codable later, and a constant belongs in a static let (#1022).
@PlainData
struct Tuning: Sendable {
    let maxSpeed: Int = 10
    var speed: Int
}
