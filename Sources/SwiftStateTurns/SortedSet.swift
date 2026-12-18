// Sources/SwiftStateTurns/SortedSet.swift
//
// A set that iterates in element order (#546 B3-1c PR 1, beside #1580's `SortedMap`).

/// A set whose iteration is always in ascending order, so a loop over it gives the same order
/// in every process (a `Set`'s follows the per-process hash seed, #1580).
///
/// Sorted elements in one array, found by binary search: `contains` is O(log n), insert and
/// remove O(n) (a shift). Made for the small sets the framework keeps per key (one player's
/// sessions). `Element`'s `<` must be a strict total order, as `SortedMap`'s key's.
@PlainData
package struct SortedSet<Element: Comparable> {
    /// Ascending, no duplicates.
    @usableFromInline var sorted: [Element]

    /// An empty set.
    @inlinable package init() { sorted = [] }

    /// The number of elements.
    @inlinable package var count: Int { sorted.count }

    /// Whether the set has no elements.
    @inlinable package var isEmpty: Bool { sorted.isEmpty }

    /// The elements, ascending.
    @inlinable package var elements: [Element] { sorted }

    /// Whether `element` is in the set.
    @inlinable package func contains(_ element: Element) -> Bool {
        let index = lowerBound(element)
        return index < sorted.count && sorted[index] == element
    }

    /// Inserts `element`, keeping the order. Returns whether it wasn't there before.
    @inlinable @discardableResult
    package mutating func insert(_ element: Element) -> Bool {
        let index = lowerBound(element)
        if index < sorted.count && sorted[index] == element { return false }
        sorted.insert(element, at: index)
        return true
    }

    /// Removes `element`. Returns whether it was there.
    @inlinable @discardableResult
    package mutating func remove(_ element: Element) -> Bool {
        let index = lowerBound(element)
        guard index < sorted.count && sorted[index] == element else { return false }
        sorted.remove(at: index)
        return true
    }

    /// The first index whose element is not less than `element`.
    @inlinable func lowerBound(_ element: Element) -> Int {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < element { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

extension SortedSet: Sequence {
    @inlinable package func makeIterator() -> IndexingIterator<[Element]> { sorted.makeIterator() }
    @inlinable package var underestimatedCount: Int { sorted.count }
}

extension SortedSet: Sendable where Element: Sendable {}
extension SortedSet: Equatable {}
extension SortedSet: Hashable where Element: Hashable {}
