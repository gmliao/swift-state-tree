// expect-error: a turn key's stored value must be a TurnKey
import SwiftStateTurns

// The #1169 probe, case 4: a stored field's type writes its == by hand, so the key's == would
// call it: the field check refuses a type that isn't a TurnKey.
@PlainData
struct LooseName: Hashable, Sendable {
    let name: String
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name.lowercased() == rhs.name.lowercased() }
}

@TurnKey
struct RoomKey: Hashable, Sendable {
    let name: LooseName
}
