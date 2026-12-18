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

    /// The property `SortedMap` relies on (#1711 r1): canonically equivalent raw values (NFC "é"
    /// and NFD "e" + U+0301) are equal, hash alike, and neither is less, for each type.
    @Test("An NFC/NFD pair: equal, same hash, neither less")
    func canonicalEquivalence() {
        let nfc = "\u{E9}", nfd = "e\u{301}"
        func check<T: Hashable & Comparable>(_ a: T, _ b: T, _ name: String) {
            #expect(a == b, "\(name): not equal")
            #expect(a.hashValue == b.hashValue, "\(name): different hashes")
            #expect(!(a < b) && !(b < a), "\(name): one is less")
        }
        check(SessionID(fixed: nfc), SessionID(fixed: nfd), "SessionID")
        check(ClientID(nfc), ClientID(nfd), "ClientID")
        check(PlayerID(nfc), PlayerID(nfd), "PlayerID")
    }
}
