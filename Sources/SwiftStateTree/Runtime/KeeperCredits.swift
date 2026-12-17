// Sources/SwiftStateTree/Runtime/KeeperCredits.swift
//
// The keeper's four stored mail credits (#546 B3-3d PR 1a; plan
// `Notes/plans/2026-12-13-b3-3d-one-join-chain.md` §R5.3, §R6.1, §R6.9, §R6.10): the standing
// void credit, which wakes a join parked on its player's leave once its caller is cancelled,
// a standing entry relist credit (#1622), and one first-failure credit per reporter kind (a note, a submit), which the first reporter
// of that kind claims. All are reserved at the keeper's start step and retired by every
// destruction (`drainFinished`, `drainEnded`) and by a keeper's deinit.

import Foundation
import SwiftStateTurns

/// The keeper's credits and the void's pending bit, under one lock: the void's setters, both
/// mail consumers' re-arms, the failure reporters and the retirement all take it, so a
/// retirement is serialized with each of them (§R6.1). Lock order: this lock, then the mailbox's
/// (a reserve, a credited post or an unspent credit's release take the mailbox's lock inside).
final class KeeperCredits: @unchecked Sendable {
    private let lock = NSLock()
    /// A void was posted and its mail not yet taken: later voids post nothing (one outstanding).
    private var voidPending = false
    private var voidCredit: MailCredit<KeeperMail>?
    private var relistCredit: MailCredit<KeeperMail>?
    private var noteCredit: MailCredit<KeeperMail>?
    private var submitCredit: MailCredit<KeeperMail>?
    private var noteClaimed = false
    private var submitClaimed = false
    /// The start step armed the credits. A void setter falls back before it, and after the
    /// retirement (`ended`).
    private var armed = false
    private var ended = false
    private var reserve: (@Sendable () -> MailCredit<KeeperMail>?)?

    /// Test seams, synchronous, at the point each name says: outside this lock, except the
    /// claim's `claimInsideBeforePost` and the retirement's `retireInsideLock`, which run under it.
    let holdsForTesting = KeeperCreditHolds()

    /// The core's `reserveMail`, bound once the core exists (it holds the core weakly).
    func bindReserve(_ reserve: @escaping @Sendable () -> MailCredit<KeeperMail>?) {
        lock.withLock { self.reserve = reserve }
    }

    /// The start step: reserves the four credits (the keeper's `mailCreditLimit` is 4, one
    /// unit each; the failure credits are one-shot, so no more are ever reserved). A keeper that
    /// never starts holds none; a second start, or one after the retirement, reserves nothing.
    func arm() {
        lock.withLock {
            guard !ended, !armed, let reserve else { return }
            guard let void = reserve(), let note = reserve(), let submit = reserve(), let relist = reserve() else {
                preconditionFailure("KeeperCredits: the keeper's four credits must fit its credit limit")
            }
            voidCredit = void
            noteCredit = note
            submitCredit = submit
            relistCredit = relist
            armed = true
        }
    }

    // MARK: The void (§R5.3, §R6.9)

    /// A cancelled join caller's wake, after its flag was set. Only the setter that flips the
    /// pending bit posts, so at most one `.joinVoided` is outstanding; a void set while one is
    /// pending is seen by the scan its mail leads to. False when no credit is armed, before the
    /// start or after the retirement: the caller wakes the core another way (its
    /// `.joinCallerCancelled` input, which an ended core refuses and a live one steps; after a
    /// keeper's deinit retired them, its core can outlive it). Armed with the bit clear and no
    /// credit is the interval the consumers' order (re-arm, then clear) forbids: the bit is set
    /// and nothing is posted.
    func postVoid() -> Bool {
        lock.lock()
        if ended || !armed { lock.unlock(); return false }
        if voidPending { lock.unlock(); return true }
        voidPending = true
        guard let credit = voidCredit else { lock.unlock(); return true }
        voidCredit = nil
        lock.unlock()
        holdsForTesting.voidSetterAfterUnlock?()
        credit.post(.joinVoided)
        return true
    }

    /// A consumer took `.joinVoided` (`handleMail`, or the in-step take): re-arm, then clear the
    /// pending bit, in one critical section, so no void can find the bit clear and no credit.
    /// The caller then queues `.joinCallerCancelled`, whose scan sees every void set before this.
    /// Under a replay the mail comes from the record and the standing credit was never spent,
    /// so nothing is re-armed.
    func voidTaken(by consumer: KeeperVoidConsumer) {
        holdsForTesting.voidConsumerBeforeRearm?()
        lock.withLock {
            if !ended, voidCredit == nil {
                guard let credit = reserve?() else {
                    preconditionFailure("KeeperCredits: the void's re-arm found no credit (its mail just left the mailbox)")
                }
                voidCredit = credit
            }
            voidPending = false
        }
        holdsForTesting.voidTaken?(consumer)
    }

    /// A spent credit coalesces recoveries until the keeper takes the mail. Posting under
    /// the lock orders the request against retirement, as for the failure credits.
    func postRelist() {
        lock.withLock {
            guard let credit = relistCredit else { return }
            relistCredit = nil
            credit.post(.relistEntries)
        }
    }

    /// Re-arm before queuing the snapshot. A later recovery can need another snapshot
    /// even when the previous input is still queued. Replay has not spent the credit.
    func relistTaken() {
        lock.withLock {
            guard armed, !ended, relistCredit == nil else { return }
            guard let credit = reserve?() else {
                preconditionFailure("KeeperCredits: the relist mail did not free its credit")
            }
            relistCredit = credit
        }
    }

    // MARK: The first failure (§R5.3, §R6.10)

    /// The first reporter of a kind claims that kind's credit: it posts `.landFailureClaimed`
    /// through it while still holding the lock, so a later reporter of the same kind, which
    /// takes the lock to find the claim gone, posts after it (the first cause among that kind is
    /// the claimant). The mail keeps the kind: a submit stays sequenced as an input, a note is
    /// applied at once. Across kinds the order is today's: a note, applied at the next step,
    /// can win over an earlier submit still queued behind an input. False when the kind's claim
    /// was taken, retired or never armed: the caller posts its ordinary mail, whose refusal by a
    /// full mailbox is harmless, since the kind's claimed mail already fails the land or stops
    /// the step's commit.
    func claimFailure(_ failure: LandFailure, kind: KeeperFailureKind) -> Bool {
        holdsForTesting.claimBeforeLock?(kind)
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return false }
        let credit: MailCredit<KeeperMail>
        switch kind {
        case .note:
            guard !noteClaimed, let taken = noteCredit else { return false }
            noteClaimed = true
            noteCredit = nil
            credit = taken
        case .submit:
            guard !submitClaimed, let taken = submitCredit else { return false }
            submitClaimed = true
            submitCredit = nil
            credit = taken
        }
        holdsForTesting.claimInsideBeforePost?(kind)
        credit.post(.landFailureClaimed(failure, kind))
        return true
    }

    // MARK: The retirement (§R6.1)

    /// Every destruction's end (`drainEnded`, which every live drain reaches after
    /// `drainFinished`), and a keeper's deinit: drops the four credits (void, relist, note,
    /// submit), which gives their slots back and lets go of the core their wakes hold. Idempotent. After it a setter falls back and a re-arm
    /// reserves nothing. The credits are moved out under the lock and dropped after it: the
    /// drop gives a slot back and may release the core's last strong reference, and no release
    /// runs inside this lock.
    func retire() {
        holdsForTesting.retireBeforeLock?()
        let dropped: [MailCredit<KeeperMail>?] = lock.withLock {
            guard !ended else { return [] }
            ended = true
            holdsForTesting.retireInsideLock?()
            defer { voidCredit = nil; relistCredit = nil; noteCredit = nil; submitCredit = nil }
            return [voidCredit, relistCredit, noteCredit, submitCredit]
        }
        _ = dropped
    }

    /// Tests: the credits' state, read under the lock.
    var stateForTesting: KeeperCreditsState {
        lock.withLock {
            KeeperCreditsState(voidPending: voidPending, voidArmed: voidCredit != nil, noteArmed: noteCredit != nil, submitArmed: submitCredit != nil, noteClaimed: noteClaimed, submitClaimed: submitClaimed, ended: ended)
        }
    }
}

/// A failure reporter's kind: `notePendingFailure` (applied at once) or `submitLandFailure`
/// (sequenced as an input). Each kind has its own first-failure credit.
enum KeeperFailureKind: Sendable, Equatable {
    case note
    case submit
}

/// The credits' state, for tests.
struct KeeperCreditsState: Sendable, Equatable {
    var voidPending: Bool
    var voidArmed: Bool
    var noteArmed: Bool
    var submitArmed: Bool
    var noteClaimed: Bool
    var submitClaimed: Bool
    var ended: Bool

    func claimed(_ kind: KeeperFailureKind) -> Bool { kind == .note ? noteClaimed : submitClaimed }
}

/// Which consumer took a keeper credit's mail (`.joinVoided`, `.landFailureClaimed`).
enum KeeperVoidConsumer: Sendable, Equatable {
    /// `handleMail`: a mail step (an entry's, or a segment's check).
    case mailStep
    /// `takeFailureMail`: a step's in-step take (a prologue, the flow engine's final check).
    case inStepTake
}

/// `KeeperCredits`' test seams. Set before the keeper runs; each is a synchronous closure.
final class KeeperCreditHolds: @unchecked Sendable {
    /// The void's setter, after it took the credit and unlocked, before its post (r25c).
    var voidSetterAfterUnlock: (@Sendable () -> Void)?
    /// A consumer that took `.joinVoided`, before its re-arm (v4).
    var voidConsumerBeforeRearm: (@Sendable () -> Void)?
    /// A consumer re-armed and cleared, before it queues `.joinCallerCancelled`: which one.
    var voidTaken: (@Sendable (KeeperVoidConsumer) -> Void)?
    /// A failure reporter, right before it takes the lock (v9's B).
    var claimBeforeLock: (@Sendable (KeeperFailureKind) -> Void)?
    /// The claimant, inside the critical section, after it took the credit, before its post
    /// (v9's A). Runs under the lock.
    var claimInsideBeforePost: (@Sendable (KeeperFailureKind) -> Void)?
    /// A consumer took a claimed failure mail of this kind (v7).
    var claimTaken: (@Sendable (KeeperFailureKind, KeeperVoidConsumer) -> Void)?
    /// The retirement, right before it takes the lock (r25d).
    var retireBeforeLock: (@Sendable () -> Void)?
    /// The retirement, under the lock, after it set `ended`, before it moves the credits out (r25d).
    var retireInsideLock: (@Sendable () -> Void)?
}
