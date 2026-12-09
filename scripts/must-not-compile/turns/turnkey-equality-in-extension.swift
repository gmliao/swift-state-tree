// expect-error: invalid redeclaration of '=='
import SwiftStateTurns

// @TurnKey generates == and hash(into:) as members, so a second == for the key, in an extension
// (or through a typealias), is a redeclaration the compiler refuses (#1180).
@TurnKey
struct Name: Hashable, Sendable { let raw: String }

typealias Alias = Name
extension Alias {
    static func == (lhs: Name, rhs: Name) -> Bool { lhs.raw.lowercased() == rhs.raw.lowercased() }
}
