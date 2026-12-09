// expect-error: invalid redeclaration of 'hash(into:)'
import SwiftStateTurns

// A second hash(into:) for a @TurnKey type, in an extension, is a redeclaration (#1180).
@TurnKey
enum Room: Hashable, Sendable { case lobby(Int) }

extension Room {
    func hash(into hasher: inout Hasher) {}
}
