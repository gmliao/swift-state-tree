// Sources/SwiftStateTree/Runtime/KeeperCredits.swift
//
// The keeper's two stored mail credits (#546 B3-3d PR 1a; plan
// `Notes/plans/2026-12-13-b3-3d-one-join-chain.md` §R5.3, §R6.1, §R6.9, §R6.10): the standing
// void credit, which wakes a join parked on its player's leave once its caller is cancelled,
// and the first-failure credit, which the first failure reporter claims. Both are reserved at
// the keeper's start step and retired by every destruction (`drainFinished`, `drainEnded`).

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
    private var failureCredit: MailCredit<KeeperMail>?
    private var failureClaimed = false
    /// The start step armed the credits: only before it does a setter fall back.
    private var armed = false
    private var ended = false
    private var reserve: (@Sendable () -> MailCredit<KeeperMail>?)?

    /// Test seams, synchronous: each runs outside this lock, at the point its name says.
    let holdsForTesting = KeeperCreditHolds()

    /// The core's `reserveMail`, bound once the core exists (it holds the core weakly).
    func bindReserve(_ reserve: @escaping @Sendable () -> MailCredit<KeeperMail>?) {
        lock.withLock { self.reserve = reserve }
    }

    /// The start step: reserves both credits (the keeper's `mailCreditLimit` is 2, one unit
    /// each). A keeper that never starts holds none; a second start, or one after the
    /// retirement, reserves nothing.
    func arm() {
        lock.withLock {
            guard !ended, voidCredit == nil, failureCredit == nil, !failureClaimed, let reserve else { return }
            guard let void = reserve(), let failure = reserve() else {
                preconditionFailure("KeeperCredits: the keeper's two credits must fit its credit limit")
            }
            voidCredit = void
            failureCredit = failure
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

    // MARK: The first failure (§R5.3, §R6.10)

    /// The first failure reporter's claim: it posts `.landFailureClaimed` through the
    /// first-failure credit while still holding the lock, so a later reporter, which takes the
    /// lock to find the claim gone, posts after it (first cause = the claimant). The mail keeps
    /// the reporter's kind (`submitted`): a submit stays sequenced as an input, a note is
    /// applied at once. False when the claim was taken, retired or never armed: the caller
    /// posts its ordinary mail.
    func claimFailure(_ failure: LandFailure, submitted: Bool) -> Bool {
        holdsForTesting.claimBeforeLock?()
        lock.lock()
        defer { lock.unlock() }
        guard !ended, !failureClaimed, let credit = failureCredit else { return false }
        failureClaimed = true
        failureCredit = nil
        holdsForTesting.claimInsideBeforePost?()
        credit.post(.landFailureClaimed(failure, submitted: submitted))
        return true
    }

    // MARK: The retirement (§R6.1)

    /// Every destruction's end (`drainFinished`, and `drainEnded` when a teardown link failed
    /// before the drain's `end`): drops both credits, which gives their slots back and lets go
    /// of the core their wakes hold. Idempotent. After it a setter falls back and a re-arm
    /// reserves nothing. The credits are moved out under the lock and dropped after it: the
    /// drop gives a slot back and may release the core's last strong reference, and no release
    /// runs inside this lock.
    func retire() {
        let dropped: (MailCredit<KeeperMail>?, MailCredit<KeeperMail>?) = lock.withLock {
            guard !ended else { return (nil, nil) }
            ended = true
            defer { voidCredit = nil; failureCredit = nil }
            return (voidCredit, failureCredit)
        }
        _ = dropped
    }

    /// Tests: the credits' state, read under the lock.
    var stateForTesting: (voidPending: Bool, voidArmed: Bool, failureArmed: Bool, failureClaimed: Bool, ended: Bool) {
        lock.withLock { (voidPending, voidCredit != nil, failureCredit != nil, failureClaimed, ended) }
    }
}

/// Which consumer took a `.joinVoided` mail.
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
    var claimBeforeLock: (@Sendable () -> Void)?
    /// The claimant, inside the critical section, after it took the credit, before its post (v9's A).
    var claimInsideBeforePost: (@Sendable () -> Void)?
}
