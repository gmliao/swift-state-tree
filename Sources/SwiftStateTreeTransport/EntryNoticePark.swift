import Foundation
import Synchronization
import SwiftStateTree

/// Tests can hold entry removals before they reach the adapter's mailbox (#1069).
/// A test can then inspect the still-bound sessions after the keeper removes an entry.
///
/// Releasing the hold posts the removals through the sink in the order the keeper sent them.
///
/// While parked, the sink reports every notice accepted: the sink stays `live` and no overflow
/// is simulated. A row about a lost notice needs a real refusal (a full mailbox), never this
/// hold. At the release a notice the mailbox refuses takes the sink's normal overflow path
/// (`overflowed`, then the recovery at the core's next mailbox take); the release doesn't
/// retry it.
///
/// The release isn't ordered against the keeper's own posts: a row releases while its keeper
/// posts nothing. A join answer's own leave whose notice is parked past the leave's return has
/// lost its mark by the release (`TransportAdapter.ownEntryLeaves`), so its notice retires as a
/// host's would: a delivered notice is never later than that return.
final class EntryNoticePark: Sendable {
    private let state = Mutex<(held: Bool, parked: [KeeperEntryNotice])>((false, []))

    /// The deliver: parks `notice` and answers true while held, false otherwise.
    func parks(_ notice: KeeperEntryNotice) -> Bool {
        state.withLock {
            guard $0.held else { return false }
            $0.parked.append(notice)
            return true
        }
    }

    func hold() {
        state.withLock { $0.held = true }
    }

    /// The notices parked so far, in order.
    var parked: [KeeperEntryNotice] { state.withLock { $0.parked } }

    /// Stops parking and returns what was parked, in order.
    func takeAll() -> [KeeperEntryNotice] {
        state.withLock {
            $0.held = false
            defer { $0.parked = [] }
            return $0.parked
        }
    }
}

/// A hold on an adapter's entry notices (`TransportAdapter.holdEntryNoticesForTesting`).
struct EntryNoticeHold: Sendable {
    let park: EntryNoticePark
    let sink: KeeperEntryNoticeSink

    /// The notices parked so far, in order.
    var parked: [KeeperEntryNotice] { park.parked }

    /// Posts every parked notice, in order, through the sink (its deliver, then the core's
    /// mailbox), and stops parking. Returns how many it posted.
    @discardableResult
    func release() -> Int {
        let notices = park.takeAll()
        for notice in notices { sink.post(notice) }
        return notices.count
    }
}
