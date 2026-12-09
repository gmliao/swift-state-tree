// expect-error: a turn key's stored value must be a TurnKey
import SwiftStateTurns

// A Double isn't a key: NaN doesn't equal itself (#1169).
@TurnKey
struct Spot: Hashable, Sendable {
    let x: Double
}
