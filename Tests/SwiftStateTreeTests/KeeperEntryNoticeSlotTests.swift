// Tests/SwiftStateTreeTests/KeeperEntryNoticeSlotTests.swift
//
// #546 row c (#1269 r3): the keeper's entry notice slot runs a sink's report after it releases
// its lock, so a log handler may read the slot.

import Synchronization
import Testing
@testable import SwiftStateTree

@Suite("#546 row c: the entry notice slot's lock and its reports")
struct KeeperEntryNoticeSlotTests {
    @Test("An overflow's report runs after the slot's lock is released: the handler can read the slot")
    func overflowLoggerCanReadNoticeSlot() {
        let slot = KeeperEntryNoticeSlot()
        let sink = KeeperEntryNoticeSink()
        let seen = Mutex<[Int]>([])
        // Every delivery is refused, as a full mailbox refuses one; the report reads the slot.
        sink.setDeliver({ _ in false }, report: { _ in
            let replacements = slot.replacements
            seen.withLock { $0.append(replacements) }
        })
        #expect(slot.installIfEmpty(sink))
        slot.post(.removed(PlayerID("p1"), Epoch(rawValue: 1)))
        #expect(sink.phase == .overflowed)
        #expect(seen.withLock { $0 } == [0])
    }

}
