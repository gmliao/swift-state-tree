// expect-error: @Payload: CodingKeys inside #if makes the wire keys depend on the build configuration
import SwiftStateTree

// The wire keys read only a CodingKeys declared directly in the type, so one inside #if would
// rename a key on the wire in one build configuration only (#1031).
@Payload
struct IfKeysEvent: ServerEventPayload {
    var hp: Int
    #if DEBUG
    enum CodingKeys: String, CodingKey {
        case hp = "h"
    }
    #endif
}
