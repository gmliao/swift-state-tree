#if DEBUG
import Foundation
import Synchronization
import SwiftStateTree

/// Tests (#1069): parks the keeper's entry notices at the adapter's deliver, before they reach
/// its core's mailbox, so a row can step the keeper's removal and still read the adapter as
/// it was before the notice: its `entryMarks` unchanged, its sessions still bound. The release
/// posts the parked notices in order through the sink, as if delivered then.
///
/// Every notice kind is parked (inserted, removed, cleared), first in first out, so the order
/// the keeper posted them in is the order the core takes them in.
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

#endif
