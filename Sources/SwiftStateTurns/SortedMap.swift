// Sources/SwiftStateTurns/SortedMap.swift
//
// A map that iterates in key order (#1580).

/// A key-value map whose iteration (`for`, `map`, `keys`, `values`) is always in ascending key
/// order, so a loop over it gives the same order in every process. A `Dictionary`'s order
/// follows the per-process hash seed, so a loop over one that decides output (a recipient list,
/// a broadcast) differs between runs (#1580).
///
/// Sorted keys and their values in two parallel arrays, found by binary search: lookup is
/// O(log n), insert and remove O(n) (a shift), iteration a walk of the arrays. Made for the
/// small maps the framework keeps (one land's sessions); measured on #1580 against `Dictionary`
/// at 5, 50 and 500 entries.
///
/// `Key`'s `<` must be a strict total order: no `Double.nan` or other floating-point keys, whose
/// NaN is neither less, greater nor equal, so a NaN key could be stored twice and the map's order
/// would no longer hold. Its operations are `@inlinable`, so a client in another module gets
/// them specialized for its own key and value types.
@PlainData
public struct SortedMap<Key: Comparable, Value> {
    /// Ascending, no duplicates. `values[i]` belongs to `sortedKeys[i]`.
    @usableFromInline var sortedKeys: [Key]
    @usableFromInline var sortedValues: [Value]

    /// An empty map.
    @inlinable public init() {
        sortedKeys = []
        sortedValues = []
    }

    /// A map of the given pairs, in any order. Every key must be unique: a duplicate stops the
    /// process, as `Dictionary(uniqueKeysWithValues:)` does.
    @inlinable public init<S: Sequence>(uniqueKeysWithValues pairs: S) where S.Element == (Key, Value) {
        let sorted = pairs.sorted { $0.0 < $1.0 }
        sortedKeys = []
        sortedValues = []
        sortedKeys.reserveCapacity(sorted.count)
        sortedValues.reserveCapacity(sorted.count)
        for (key, value) in sorted {
            if let last = sortedKeys.last {
                precondition(last < key, "SortedMap(uniqueKeysWithValues:): duplicate key \(key)")
            }
            sortedKeys.append(key)
            sortedValues.append(value)
        }
    }

    /// A map of keys already ascending and unique, with their values in the same order. For
    /// callers that have checked both; it doesn't sort or check again.
    @usableFromInline init(checkedSortedKeys keys: [Key], values: [Value]) {
        sortedKeys = keys
        sortedValues = values
    }

    /// The number of entries.
    @inlinable public var count: Int { sortedKeys.count }

    /// Whether the map has no entries.
    @inlinable public var isEmpty: Bool { sortedKeys.isEmpty }

    /// The keys, ascending.
    @inlinable public var keys: [Key] { sortedKeys }

    /// The values, in their keys' ascending order.
    @inlinable public var values: [Value] { sortedValues }

    /// The value for `key`, or nil. Setting nil removes the entry.
    @inlinable public subscript(key: Key) -> Value? {
        get {
            let index = lowerBound(key)
            return index < sortedKeys.count && sortedKeys[index] == key ? sortedValues[index] : nil
        }
        set {
            if let newValue {
                updateValue(newValue, forKey: key)
            } else {
                removeValue(forKey: key)
            }
        }
    }

    /// Sets `key`'s value, keeping the key order. Returns the value it replaced, or nil.
    @inlinable @discardableResult
    public mutating func updateValue(_ value: Value, forKey key: Key) -> Value? {
        let index = lowerBound(key)
        if index < sortedKeys.count && sortedKeys[index] == key {
            let old = sortedValues[index]
            sortedValues[index] = value
            return old
        }
        sortedKeys.insert(key, at: index)
        sortedValues.insert(value, at: index)
        return nil
    }

    /// Removes `key`'s entry. Returns its value, or nil when there was none.
    @inlinable @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        let index = lowerBound(key)
        guard index < sortedKeys.count && sortedKeys[index] == key else { return nil }
        sortedKeys.remove(at: index)
        return sortedValues.remove(at: index)
    }

    /// The first index whose key is not less than `key`.
    @inlinable func lowerBound(_ key: Key) -> Int {
        var low = 0
        var high = sortedKeys.count
        while low < high {
            let middle = (low + high) / 2
            if sortedKeys[middle] < key { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

extension SortedMap: Sequence {
    /// Entries in ascending key order.
    public struct Iterator: IteratorProtocol {
        @usableFromInline let map: SortedMap
        @usableFromInline var index = 0

        @inlinable init(_ map: SortedMap) { self.map = map }

        @inlinable public mutating func next() -> (key: Key, value: Value)? {
            guard index < map.sortedKeys.count else { return nil }
            defer { index += 1 }
            return (map.sortedKeys[index], map.sortedValues[index])
        }
    }

    @inlinable public func makeIterator() -> Iterator { Iterator(self) }

    @inlinable public var underestimatedCount: Int { count }
}

extension SortedMap: Sendable where Key: Sendable, Value: Sendable {}
extension SortedMap.Iterator: Sendable where Key: Sendable, Value: Sendable {}
extension SortedMap: Equatable where Value: Equatable {}
extension SortedMap: Hashable where Key: Hashable, Value: Hashable {}

extension SortedMap: Codable where Key: Codable, Value: Codable {
    /// Encoded as one unkeyed list of alternating keys and values, ascending, as `Dictionary`
    /// encodes a map whose keys aren't strings.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        for index in sortedKeys.indices {
            try container.encode(sortedKeys[index])
            try container.encode(sortedValues[index])
        }
    }

    /// Accepts the pairs in any order; a duplicate key, or a key without its value, is a
    /// `DecodingError`, not a trap.
    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var pairs: [(Key, Value)] = []
        while !container.isAtEnd {
            let key = try container.decode(Key.self)
            guard !container.isAtEnd else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "SortedMap: a key without its value")
            }
            pairs.append((key, try container.decode(Value.self)))
        }
        pairs.sort { $0.0 < $1.0 }
        for index in pairs.indices.dropFirst() where !(pairs[index - 1].0 < pairs[index].0) {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "SortedMap: duplicate key \(pairs[index].0)")
        }
        // Sorted and checked above: no second sort, and no precondition reachable from decoding.
        self.init(checkedSortedKeys: pairs.map(\.0), values: pairs.map(\.1))
    }
}
