// Tests/SwiftStateTurnsTests/SortedMapTests.swift
//
// SortedMap (#1580): its iteration is in key order after any inserts and removes, its lookup
// agrees with a Dictionary's, a duplicate key at init stops the process, and it round-trips
// through Codable.

import Foundation
import SwiftStateTurns
import Testing

private func checkMatches(_ map: SortedMap<String, Int>, _ reference: [String: Int], _ context: String) {
    let expected = reference.sorted { $0.key < $1.key }
    #expect(map.count == reference.count, "\(context): count")
    #expect(map.isEmpty == reference.isEmpty, "\(context): isEmpty")
    #expect(map.map(\.key) == expected.map(\.key), "\(context): iteration order")
    #expect(map.map(\.value) == expected.map(\.value), "\(context): iteration values")
    #expect(map.keys == expected.map(\.key), "\(context): keys")
    #expect(map.values == expected.map(\.value), "\(context): values")
}

@Suite("SortedMap: a map that iterates in key order (#1580)")
struct SortedMapTests {
    @Test("After seeded random inserts, updates and removes, iteration equals a Dictionary's contents sorted by key", arguments: 0..<20)
    func matchesSortedDictionary(seed: UInt64) {
        var rng = SeededGenerator(seed: seed)
        var map = SortedMap<String, Int>()
        var reference: [String: Int] = [:]
        for step in 0..<400 {
            // A small key space, so updates and removes of present keys are frequent.
            let key = "session-\(Int.random(in: 0..<60, using: &rng))"
            switch Int.random(in: 0..<4, using: &rng) {
            case 0:
                let removed = map.removeValue(forKey: key)
                #expect(removed == reference.removeValue(forKey: key), "seed \(seed) step \(step): removeValue")
            case 1:
                map[key] = nil
                reference[key] = nil
            default:
                let value = Int.random(in: 0..<1000, using: &rng)
                let old = map.updateValue(value, forKey: key)
                #expect(old == reference.updateValue(value, forKey: key), "seed \(seed) step \(step): updateValue")
            }
            #expect(map[key] == reference[key], "seed \(seed) step \(step): lookup")
        }
        checkMatches(map, reference, "seed \(seed)")
        // The subscript setter inserts in place too.
        var viaSubscript = SortedMap<String, Int>()
        for (key, value) in reference.shuffled(using: &rng) { viaSubscript[key] = value }
        checkMatches(viaSubscript, reference, "seed \(seed), subscript set")
    }

    @Test("init(uniqueKeysWithValues:) sorts its pairs; Equatable and Hashable follow the contents, not the insertion order")
    func initAndEquality() {
        let pairs = [("c", 3), ("a", 1), ("b", 2)]
        let map = SortedMap(uniqueKeysWithValues: pairs)
        #expect(map.keys == ["a", "b", "c"])
        #expect(map.values == [1, 2, 3])
        var built = SortedMap<String, Int>()
        built["b"] = 2
        built["c"] = 3
        built["a"] = 1
        #expect(map == built)
        #expect(map.hashValue == built.hashValue)
        built["a"] = 9
        #expect(map != built)
    }

    @Test("A duplicate key at init stops the process")
    func duplicateKeyTraps() async {
        await #expect(processExitsWith: .failure) {
            _ = SortedMap(uniqueKeysWithValues: [("a", 1), ("b", 2), ("a", 3)])
        }
    }

    @Test("Codable round-trips in key order; a duplicate key in the data is a decoding error")
    func codableRoundTrip() throws {
        let map = SortedMap(uniqueKeysWithValues: [("s2", 20), ("s1", 10), ("s3", 30)])
        let data = try JSONEncoder().encode(map)
        #expect(String(decoding: data, as: UTF8.self) == #"["s1",10,"s2",20,"s3",30]"#)
        let decoded = try JSONDecoder().decode(SortedMap<String, Int>.self, from: data)
        #expect(decoded == map)
        #expect(decoded.keys == ["s1", "s2", "s3"])

        let unsorted = try JSONDecoder().decode(SortedMap<String, Int>.self, from: Data(#"["b",2,"a",1]"#.utf8))
        #expect(unsorted.keys == ["a", "b"])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SortedMap<String, Int>.self, from: Data(#"["a",1,"a",2]"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SortedMap<String, Int>.self, from: Data(#"["a",1,"b"]"#.utf8))
        }
    }

    @Test("PlainData when Key and Value are")
    func plainData() {
        func requiresPlainData<T: PlainData>(_: T.Type) -> Bool { true }
        #expect(requiresPlainData(SortedMap<String, Int>.self))
    }
}
