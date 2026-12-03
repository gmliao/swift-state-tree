// expect-error: @Payload: stored property 'trace' inside #if isn't in the field metadata or the positional encodings
import SwiftStateTree

// The field metadata and the positional encodings read only top-level fields, while the
// synthesized Codable keeps a conditional one, so opcodeJsonArray and MessagePack would drop it
// (#1031).
@Payload
struct IfStoredEvent: ServerEventPayload {
    var hp: Int
    #if DEBUG
    var trace: Int = 0
    #endif
}
