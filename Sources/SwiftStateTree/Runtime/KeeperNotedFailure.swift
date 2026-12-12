// Sources/SwiftStateTree/Runtime/KeeperNotedFailure.swift
//
// The land's noted failure (#1335 F5-0; it replaces #704's mailbox): the first failure the keeper
// took, readable from any reader in a step.

import Foundation

/// A set-once box for the land's first failure found outside a keeper turn (an answer or an
/// event that didn't encode, a joiner's first sync that failed, #704).
///
/// On a live keeper only the core's takers write it (plan §3.1 (a)): `handleMail(.landFailure)`,
/// a step's lent failure take (`KeeperTurnSide.takeFailureMail`), and the flow engine's take
/// before its final check. A writer outside the keeper posts the core's `landFailure` mail
/// instead, which wakes a tick land too (#999). The one non-core writer is the actor path (a
/// re-evaluation keeper), which has no core mailbox and notes it directly. Anything may read it.
package final class KeeperNotedFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var noted: LandFailure?

    package init() {}

    /// The first failure noted, if any.
    package var failure: LandFailure? { lock.withLock { noted } }

    /// Notes `failure`; a later call keeps the first one.
    package func note(_ failure: LandFailure) {
        lock.withLock { if noted == nil { noted = failure } }
    }
}
