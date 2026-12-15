// #546 B3-3d 1c-2c: `.joinAnswered`'s decision as a total function of its flags (plan §R6.3).
// The flush reads the flags from the actor's state when the answer is taken (§R5.4: the state
// as it is then, never a queued later input), picks one cell, and applies it; the cell's
// cleanup is chosen by who owns the binding, its reply separately (Codex B5a).

import SwiftStateTree

/// The flags `.joinAnswered`'s decision reads (plan §R6.3).
package struct JoinAnswerFlags: Hashable, Sendable {
    /// I: the keeper inserted the attempt's entry.
    package var inserted: Bool
    /// A: the attempt's record is `.admitted(g)`.
    package var admitted: Bool
    /// T: the session's binding is still this admission's ticket.
    package var ticketCurrent: Bool
    /// C: the connection was closed outside the lanes (`joinAttempts[s].closed`), or the
    /// transport's liveness ledger says the accepted connection ended (`connectionEnded`; rev 16.4,
    /// §R16.4.4: the ledger is part of C, not a ninth flag).
    package var closed: Bool
    /// L: the session's disconnect ran (`joinAttempts[s].left`).
    package var left: Bool
    /// F: the keeper's answer is a failure.
    package var failed: Bool
    /// W: the waiter was already resolved with a failure (an overflow, `failInTurnJoin`).
    package var waiterFailed: Bool
    /// Z: the land is closing (the teardown's latch) and the answer hasn't flipped. An admitted,
    /// current, open answer under it takes 4a's cleanup, not a binding: a teardown during the
    /// keeper's join binds nothing (#548). A flipped answer reads Z false: its success stands.
    package var landClosing: Bool

    package init(inserted: Bool, admitted: Bool, ticketCurrent: Bool, closed: Bool, left: Bool, failed: Bool, waiterFailed: Bool, landClosing: Bool) {
        self.inserted = inserted
        self.admitted = admitted
        self.ticketCurrent = ticketCurrent
        self.closed = closed
        self.left = left
        self.failed = failed
        self.waiterFailed = waiterFailed
        self.landClosing = landClosing
    }
}

/// The cleanup cell of plan §R6.3's table: who owns the binding decides it.
package enum JoinAnswerCell: String, Hashable, Sendable, CaseIterable {
    /// 1: ¬I.
    case notInserted
    /// 2: I ∧ A ∧ ¬T: its ender ended the binding (T is read before C).
    case retired
    /// 3: I ∧ A ∧ T ∧ C: closed outside the lanes after the admission.
    case terminalAdmitted
    /// 4a: I ∧ A ∧ T ∧ ¬C ∧ (W ∨ Z): the waiter failed (overflow), or the land is closing (#548);
    /// either outranks F.
    case waiterFailed
    /// 4b: I ∧ A ∧ T ∧ ¬C ∧ F ∧ ¬W: failed after the admission, connection open. In production
    /// (#546 B3-3d 1c-2c, Codex C-F1) a keeper join fails after its insert only when the land
    /// fails (KeeperJoinFlow's drain: a re-entry, or a failure in the mailbox), and the failed
    /// land's teardown settles its players; the decision's flags read I from a successful answer
    /// only, so 4b is a cell of the table that production doesn't reach.
    case failedAfterAdmission
    /// 5: I ∧ A ∧ T ∧ ¬C ∧ ¬F ∧ ¬W.
    case bound
    /// 6: I ∧ ¬A ∧ L: the disconnect cleaned the connection.
    case detached
    /// 7: I ∧ ¬A ∧ ¬L ∧ C.
    case terminalUnadmitted
    /// 8: I ∧ ¬A ∧ ¬L ∧ ¬C: an inserted, unadmitted end on an open connection.
    case retryable

    /// The cell `flags` select. Total: every combination has exactly one cell, in the table's
    /// order of tests (T before C, C before W, W before F; L before C when not admitted).
    package static func of(_ flags: JoinAnswerFlags) -> JoinAnswerCell {
        guard flags.inserted else { return .notInserted }
        if flags.admitted {
            guard flags.ticketCurrent else { return .retired }
            if flags.closed { return .terminalAdmitted }
            if flags.waiterFailed || flags.landClosing { return .waiterFailed }
            if flags.failed { return .failedAfterAdmission }
            return .bound
        }
        if flags.left { return .detached }
        if flags.closed { return .terminalUnadmitted }
        return .retryable
    }

    /// Whether the cell owes `leaveEntry(P, g)` after the step: every inserted cell but `bound`
    /// (a generation leave wherever the answer can't prove another owner, §R5.5).
    package var owesLeave: Bool { self != .notInserted && self != .bound }

    /// Whether the cell commits the start's hold; every other cell undoes it.
    package var commitsHold: Bool { self == .bound }

    /// Whether the cell owes the player's last-session clear after its leave.
    package var owesLastSessionClear: Bool { self == .terminalAdmitted || self == .terminalUnadmitted }
}
