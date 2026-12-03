// expect-error: 'fixed' is a 'let' with an initial value, which decoding never sets; make it a 'var', set it in an initializer instead, or make it a 'static let' for a constant
// The same trap one level down: a payload's field type. Its encode writes the field and its
// synthesized Decodable skips it (#1022).
import SwiftStateTree

@PlainData
struct HealDetail: Codable, Sendable {
    let fixed: Int = 3
    var amount: Int
}

@Payload
struct Heal: ActionPayload {
    typealias Response = SnippetResponse
    var detail: HealDetail
}
