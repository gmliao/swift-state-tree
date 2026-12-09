// expect-error: a turn key's stored value must be a TurnKey
import SwiftStateTurns

// A raw-value enum takes == and hash from its raw value, here one with a hand-written == (Review
// r0 on #1180): the enum has no field the field checks read.
struct LooseText: Hashable, Sendable, ExpressibleByStringLiteral {
    let text: String
    init(stringLiteral value: String) { text = value }
    static func == (a: Self, b: Self) -> Bool { a.text.lowercased() == b.text.lowercased() }
    func hash(into hasher: inout Hasher) { hasher.combine(text) }
}

@TurnKey
enum Channel: LooseText, Hashable, Sendable { case alpha = "Alpha", beta = "Beta" }
