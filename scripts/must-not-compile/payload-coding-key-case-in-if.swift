// expect-error: @Payload: CodingKeys case 'name' inside #if makes the wire keys depend on the build configuration
import SwiftStateTree

// The wire keys read only CodingKeys' top-level cases, so a case inside #if would rename a key
// on the wire in one build configuration only (#1031).
@Payload
struct IfKeyCaseEvent: ServerEventPayload {
    var hp: Int
    var name: String
    enum CodingKeys: String, CodingKey {
        case hp
        #if DEBUG
        case name = "n"
        #else
        case name
        #endif
    }
}
