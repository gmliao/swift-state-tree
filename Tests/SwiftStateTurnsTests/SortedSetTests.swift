// Tests/SwiftStateTurnsTests/SortedSetTests.swift
//
// SortedSet (#546 B3-1c PR 1): its iteration is in element order after any inserts and
// removes, and its membership agrees with a Set's.

import Foundation
@testable import SwiftStateTurns
import Testing

@Suite("SortedSet: a set that iterates in element order (#546 B3-1c PR 1)")
struct SortedSetTests {
    @Test("After seeded random inserts and removes, iteration equals a Set's contents sorted", arguments: 0..<20)
    func matchesSortedSet(seed: UInt64) {
        var rng = SeededGenerator(seed: seed)
        var set = SortedSet<String>()
        var reference: Set<String> = []
        for step in 0..<400 {
            let element = "session-\(Int.random(in: 0..<60, using: &rng))"
            if Bool.random(using: &rng) {
                #expect(set.insert(element) == reference.insert(element).inserted, "seed \(seed) step \(step): insert")
            } else {
                #expect(set.remove(element) == (reference.remove(element) != nil), "seed \(seed) step \(step): remove")
            }
            #expect(set.contains(element) == reference.contains(element), "seed \(seed) step \(step): contains")
        }
        #expect(set.count == reference.count, "seed \(seed): count")
        #expect(set.isEmpty == reference.isEmpty, "seed \(seed): isEmpty")
        #expect(Array(set) == reference.sorted(), "seed \(seed): iteration order")
        #expect(set.elements == reference.sorted(), "seed \(seed): elements")
    }

    @Test("Equatable follows the contents, not the insertion order")
    func equality() {
        var a = SortedSet<Int>(), b = SortedSet<Int>()
        for x in [3, 1, 2] { a.insert(x) }
        for x in [2, 3, 1] { b.insert(x) }
        #expect(a == b)
        b.remove(2)
        #expect(a != b)
    }
}
