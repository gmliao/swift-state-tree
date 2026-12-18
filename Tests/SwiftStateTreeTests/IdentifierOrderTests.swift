// Tests/SwiftStateTreeTests/IdentifierOrderTests.swift
//
// The ID types' order (#546 B3-1c PR 1): `<` is `rawValue`'s, the order every deterministic
// loop over these IDs used before (`.sorted { $0.rawValue < $1.rawValue }`).

@_spi(Testing) import SwiftStateTree
import Testing

@Suite("SessionID, PlayerID and ClientID order by rawValue (#546 B3-1c PR 1)")
struct IdentifierOrderTests {
    static let raws = ["b", "a", "B", "a1", "é", "e\u{301}", "", "z", "10", "9"]

    @Test("sorted() equals sorting by rawValue, for each type")
    func orderIsRawValues() {
        let byRaw = Self.raws.sorted()
        #expect(Self.raws.map { SessionID(fixed: $0) }.sorted().map(\.rawValue) == Self.raws.map { SessionID(fixed: $0) }.sorted { $0.rawValue < $1.rawValue }.map(\.rawValue))
        #expect(Self.raws.map { SessionID(fixed: $0) }.sorted().map(\.rawValue) == byRaw)
        #expect(Self.raws.map { ClientID($0) }.sorted().map(\.rawValue) == byRaw)
        // PlayerID normalizes to NFC, so compare with its own rawValues sorted.
        let players = Self.raws.map { PlayerID($0) }
        #expect(players.sorted().map(\.rawValue) == players.map(\.rawValue).sorted())
    }
}
