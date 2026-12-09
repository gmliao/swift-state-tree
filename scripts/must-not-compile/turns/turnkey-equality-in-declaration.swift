// expect-error: @TurnKey: a turn key's == is the compiler's (#1169)
import SwiftStateTurns

// The #1169 probe, case 1: a hand-written == in the key's declaration.
@TurnKey
struct RoomName: Hashable, Sendable {
    let name: String
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name.lowercased() == rhs.name.lowercased() }
}
