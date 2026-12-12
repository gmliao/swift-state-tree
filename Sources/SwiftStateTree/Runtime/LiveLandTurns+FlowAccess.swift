// The initialization flow's owner side (#1335 F6a-1): the box that carries its values that
// aren't plain between links, and `KeeperFlowAccess`, what a keeper flow's worker may do on the
// core's actor through a fenced act (D64). Kept out of the machine's file: the box is a locked
// reference, and the access enters the core's isolation.

import Foundation
import SwiftStateTurns

/// The values between the initialization flow's links that aren't plain (F6a-1): OnInitialize's
/// resolving (built in the begin's turn), its resolvers' result (from the owner's work before the
/// worker), OnInitialize's outputs owed to the host (rule 6), and the initialize record's
/// submission (made by the host step's flush, after the record gate filed its request), and the
/// loops' start the end link owes the host (F6b). One per
/// keeper, in `KeeperFlowReads`: the links and the owner reach it through the behavior. It
/// goes when the links carry these as plain values (F6c).
final class KeeperInitializationFlowBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resolving: KeeperInitializeResolving?
    private var resolved: (result: Result<LandContext, any Error>, cancelled: Bool)?
    private var stagedRecord = false
    private var owedOutputs: KeeperInitializeOwedOutputs?
    private var submission: RecorderSubmission?
    private var owedLoopStart: UInt64?

    init() {}

    /// The end link decided to start the loops at `epoch`: the host's commit effect, made in the
    /// same step after the entry when the step committed (F6b, rule 6).
    func oweLoopStart(epoch: UInt64) {
        lock.withLock { owedLoopStart = epoch }
    }

    func takeOwedLoopStart() -> UInt64? {
        lock.withLock {
            defer { owedLoopStart = nil }
            return owedLoopStart
        }
    }

    /// The begin's resolving, for the resolvers link's worker: kept until the result's apply.
    var pendingResolving: KeeperInitializeResolving? { lock.withLock { resolving } }

    func holdResolving(_ value: KeeperInitializeResolving) {
        lock.withLock { resolving = value }
    }

    /// The worker's result, set before the worker's request returns.
    func holdResolved(_ result: Result<LandContext, any Error>, cancelled: Bool) {
        lock.withLock { resolved = (result, cancelled) }
    }

    /// The resolvers' apply takes both: the request is over.
    func takeResolution() -> (resolving: KeeperInitializeResolving, result: Result<LandContext, any Error>, cancelled: Bool)? {
        lock.withLock {
            defer { resolving = nil; resolved = nil }
            guard let resolving, let resolved else { return nil }
            return (resolving, resolved.result, resolved.cancelled)
        }
    }

    /// OnInitialize applied in a link: its turn's port calls and record are the host's, after
    /// the entry (rule 6).
    func oweOutputs(_ owed: KeeperInitializeOwedOutputs) {
        lock.withLock { owedOutputs = owed }
    }

    func takeOwedOutputs() -> KeeperInitializeOwedOutputs? {
        lock.withLock {
            defer { owedOutputs = nil }
            return owedOutputs
        }
    }

    /// The host staged the initialize record (`initializeOwedOutputs`): it fills the submission
    /// after that step's flush (`fillSubmission`).
    func noteStagedRecord() {
        lock.withLock { stagedRecord = true }
    }

    /// The host, after the entry's flush: the submission the staged record made.
    func fillSubmission(_ made: RecorderSubmission?) {
        lock.withLock {
            guard stagedRecord, submission == nil else { return }
            submission = made
        }
    }

    /// The record link's worker: the staged record's submission, or nil when the link carries
    /// no record (a land without a recorder, whose finish only needs the step).
    /// Drops every slot at the instance's end (Codex S4): a drain that ended the flow at a seam
    /// leaves the resolvers' resolving and result, or a staged record, that no link took.
    func clear() {
        lock.withLock {
            resolving = nil; resolved = nil; stagedRecord = false; owedOutputs = nil; submission = nil; owedLoopStart = nil
        }
    }

    func takeRecord() -> (submission: RecorderSubmission?, staged: Bool) {
        lock.withLock {
            defer { submission = nil; stagedRecord = false }
            return (submission, stagedRecord)
        }
    }
}

/// What a keeper flow's worker may do on the keeper's actor through a fenced act (D64, plan §3.2
/// (a)): nothing yet. The initialization's loops were its one act until F6b made their start a
/// commit effect; starting anything that later submits inputs is never an act (rule 6).
struct KeeperFlowAccess {
    private unowned let turns: LiveLandTurns

    fileprivate init(_ turns: LiveLandTurns) { self.turns = turns }
}

@available(*, unavailable) extension KeeperFlowAccess: Sendable {}

/// No children: `Mirror(reflecting:)` doesn't hand out the core (D64's limits).
extension KeeperFlowAccess: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

/// The keeper's actor is its flows' fence host (#1227): workers act through the engine's fenced
/// acts, and a value act gets `KeeperFlowAccess`.
extension LiveLandTurns: FlowFenceHost {
    func withAccess<T: Sendable>(_ body: (borrowing KeeperFlowAccess) -> T) -> T {
        body(KeeperFlowAccess(self))
    }
}
