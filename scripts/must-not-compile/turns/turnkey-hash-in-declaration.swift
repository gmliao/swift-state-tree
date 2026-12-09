// expect-error: @TurnKey: a turn key's hash(into:) is the compiler's (#1169)
import SwiftStateTurns

// A hand-written hash(into:) in the key's declaration, inside `#if`.
@TurnKey
enum Room: Hashable, Sendable {
    case lobby(String)
    #if true
    func hash(into hasher: inout Hasher) {}
    #endif
}
