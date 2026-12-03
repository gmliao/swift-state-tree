// `KeeperModel.removePendingItems`: removal by sequence from a queue that isn't in sequence order,
// on both sides of `linearPendingRemovalLimit` (a linear match up to it, a set above it), with the
// survivors kept in their order and the queue's last item removable.

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct RemovePendingItemsState: StateNodeProtocol {
    @Sync(.broadcast)
    var n: Int = 0

    public init() {}
}

@Suite("KeeperModel.removePendingItems")
struct RemovePendingItemsTests {
    typealias Model = KeeperModel<RemovePendingItemsState>
    typealias Item = LandKeeper<RemovePendingItemsState>.PendingItem

    static let limit = Model.linearPendingRemovalLimit

    /// A model whose queue holds `sequences` in the given order (shutdown items: the cheapest kind).
    static func model(queue sequences: [Int64]) -> Model {
        var model = Model(state: RemovePendingItemsState(), landRandom: DeterministicRng(seed: 1))
        model.pendingItems = sequences.map { .shutdown(.init(sequence: $0, resolvedAtTick: 0)) }
        return model
    }

    /// 40 sequences, out of order the way a queue gets them: held items appended back, a resolved
    /// action re-queued behind later ones.
    static let queue: [Int64] = Array(10..<30) + Array(0..<10).reversed() + Array(30..<40)

    /// Removes `removed` (taken from the queue in the order given) and checks what is left.
    static func check(removing removed: [Int64], _ comment: Comment) {
        var model = model(queue: queue)
        let items = model.pendingItems.filter { removed.contains($0.sequence) }
        let ordered = removed.map { sequence in items.first { $0.sequence == sequence }! }
        model.removePendingItems(ordered[...])
        let expected = queue.filter { !removed.contains($0) }
        #expect(model.pendingItems.map(\.sequence) == expected, comment)
        #expect(model.pendingItemScans == queue.count, comment)
    }

    @Test("A non-prefix removal leaves exactly the survivors, in their order, on both branches")
    func exactSurvivorOrder() {
        // Linear branch: [10, 20, 30, 40, 50] minus [40, 20] is [10, 30, 50]. A front drop would leave
        // [30, 40, 50], an unstable compaction a reordering of [10, 30, 50].
        var small = Self.model(queue: [10, 20, 30, 40, 50])
        small.removePendingItems([small.pendingItems[3], small.pendingItems[1]][...])
        #expect(small.pendingItems.map(\.sequence) == [10, 30, 50])

        // Set branch: the same shape with more than the limit removed. The queue is 10, 20, ...,
        // and every other item from the second on is removed, in reverse queue order.
        let count = 2 * (Self.limit + 2)
        let queue = (1...count).map { Int64($0 * 10) }
        var large = Self.model(queue: queue)
        let removed = Array(large.pendingItems.enumerated().filter { $0.offset % 2 == 1 }.map(\.element).reversed())
        #expect(removed.count > Self.limit)
        large.removePendingItems(removed[...])
        #expect(large.pendingItems.map(\.sequence) == queue.enumerated().filter { $0.offset % 2 == 0 }.map(\.element))
    }

    @Test("A small batch is removed by sequence, the queue's last item included, the rest kept in order")
    func smallBatch() {
        #expect(Self.limit >= 3)
        Self.check(removing: [39, 3, 15], "a batch of 3")
        Self.check(removing: [Self.queue.last!], "the queue's last item alone")
    }

    @Test("Batches at the limit and one past it remove exactly their items (linear match, then the set)")
    func batchesAroundTheLimit() {
        // The queue's last `n` items, so the last one is always among them, in reverse order.
        for n in [Self.limit, Self.limit + 1] {
            Self.check(removing: Array(Self.queue.suffix(n).reversed()), "a batch of \(n)")
        }
    }

    @Test("A batch well past the limit (a replayed tick's inputs) takes the set path and keeps the survivors' order")
    func largeBatch() {
        let removed = Self.queue.enumerated().filter { $0.offset % 3 != 1 }.map(\.element)
        #expect(removed.count > Self.limit)
        #expect(removed.last == Self.queue.last)
        Self.check(removing: removed, "a batch of \(removed.count)")
    }

    @Test("A slice with an offset start index is read from its own indices")
    func sliceWithOffset() {
        var model = Self.model(queue: Self.queue)
        let all = model.pendingItems
        // A slice whose startIndex isn't 0, as `items.prefix(consumed)` of a later batch could be.
        model.removePendingItems(all[5..<8])
        #expect(model.pendingItems.map(\.sequence) == Self.queue.filter { !all[5..<8].map(\.sequence).contains($0) })
        let large = model.pendingItems
        model.removePendingItems(large[2..<(3 + Self.limit)])
        #expect(model.pendingItems.map(\.sequence) == large.map(\.sequence).enumerated().filter { !(2..<(3 + Self.limit)).contains($0.offset) }.map(\.element))
    }

    @Test("Removing from an empty queue or an empty batch changes nothing")
    func emptyCases() {
        var model = Self.model(queue: [])
        let none = Self.model(queue: [1]).pendingItems
        model.removePendingItems(none[...])
        #expect(model.pendingItems.isEmpty)
        var full = Self.model(queue: Self.queue)
        full.removePendingItems(none[0..<0])
        #expect(full.pendingItems.map(\.sequence) == Self.queue && full.pendingItemScans == 0)
    }
}
