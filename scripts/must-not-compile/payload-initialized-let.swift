// expect-error: Payload field 'amount' is a 'let' with an initial value, which decoding never sets; make it a 'var' or remove the initial value
// A synthesized Decodable skips the field, so it would always hold its initializer (#611).
import SwiftStateTree

@Payload
struct Heal: ActionPayload {
    typealias Response = SnippetResponse
    let amount: Int = 5
}
