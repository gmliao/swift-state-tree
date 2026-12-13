// The initialization flow's owner side (#1335 F6a-1): the box that carries its values that
// aren't plain between links, and `KeeperFlowAccess`, what a keeper flow's worker may do on the
// core's actor through a fenced act (D64). Kept out of the machine's file: the box is a locked
// reference, and the access enters the core's isolation.

import Foundation
import SwiftStateTurns

/// The initialization flow's parked values that aren't plain (F6c-2, plan
/// `2026-12-13-f6c2-initialization-values.md` D2; the join's stated exception, as
/// `parkResolverInputs`): OnInitialize's resolving (its executors, resolver context and #955
/// cancel handle, parked by the begin link) and its resolvers' result (the owner's work before
/// the worker, which turns it into a plain value and leaves only a resolver's error here, for the
/// apply link); the initialize record OnInitialize's turn made, which the host stages after the
/// entry; and that record's submission (made by the host step's flush), which the record gate's
/// owner work takes. The plain values go through the links and the model (`KeeperInitializationProgress`,
/// `KeeperModel.initializationOwed`, `.initializationOwesLoopStart`). One per keeper, in
/// `KeeperFlowReads`, cleared at the instance's end and at the core's end.
final class KeeperInitializationFlowBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resolving: KeeperInitializeResolving?
    private var resolved: (result: Result<LandContext, any Error>, cancelled: Bool)?
    private var resolverError: (any Error)?
    private var owedRecord: ReevaluationRecordedInitialize?
    private var stagedRecord = false
    private var submission: RecorderSubmission?

    init() {}

    /// The begin's resolving, for the resolvers gate's owner work: parked until the apply.
    var pendingResolving: KeeperInitializeResolving? { lock.withLock { resolving } }

    /// Tests: a resolving is parked, so a land failure has a run to cancel (#955).
    var holdsResolving: Bool { lock.withLock { resolving != nil } }

    func holdResolving(_ value: KeeperInitializeResolving) {
        lock.withLock { resolving = value }
    }

    /// A land failure (#955): the parked run's cancel, whose await then returns.
    func cancelResolvers() {
        let cancellation = lock.withLock { resolving?.cancellation }
        cancellation?.cancel()
    }

    /// The owner's work: the resolvers' result, set before the worker runs. Only while the run it
    /// belongs to is still parked: a run that returns after the instance's or the core's end
    /// cleared the box (its cancel ended it) leaves nothing behind (F6c-2 S3).
    func holdResolved(_ result: Result<LandContext, any Error>, cancelled: Bool, for run: KeeperInitializeResolversTask) {
        lock.withLock {
            guard resolving?.cancellation === run else { return }
            resolved = (result, cancelled)
        }
    }

    /// The worker: the result as a plain value, the error (a timeout's or a throw's) parked for
    /// the apply link. Nil when the owner work left none (it returned early).
    func takeResolvedValue() -> KeeperInitializationResolved? {
        lock.withLock {
            guard let taken = resolved else { return nil }
            resolved = nil
            switch taken.result {
            case let .success(ctx):
                return KeeperInitializationResolved(outcome: .outputs(ctx.getAllResolverOutputs()), cancelled: taken.cancelled)
            case let .failure(error):
                resolverError = error
                if case ResolverExecutionError.timedOut = error {
                    return KeeperInitializationResolved(outcome: .timedOut, cancelled: taken.cancelled)
                }
                return KeeperInitializationResolved(outcome: .threw, cancelled: taken.cancelled)
            }
        }
    }

    /// The apply link: the run is over, so the resolving (and its cancel) goes; with the error a
    /// failed run left.
    func takeResolvingAndError() -> (resolving: KeeperInitializeResolving?, error: (any Error)?) {
        lock.withLock {
            defer { resolving = nil; resolverError = nil }
            return (resolving, resolverError)
        }
    }

    /// OnInitialize's turn made its record: the host stages it after the entry (rule 6).
    func parkOwedRecord(_ record: ReevaluationRecordedInitialize?) {
        lock.withLock { owedRecord = record }
    }

    func takeOwedRecord() -> ReevaluationRecordedInitialize? {
        lock.withLock {
            defer { owedRecord = nil }
            return owedRecord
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

    /// The record gate's owner work: the staged record's submission, or nil when the link
    /// carries no record (a land without a recorder, whose finish only needs the step).
    func takeRecord() -> (submission: RecorderSubmission?, staged: Bool) {
        lock.withLock {
            defer { submission = nil; stagedRecord = false }
            return (submission, stagedRecord)
        }
    }

    /// Tests: what is parked (F6c-2 S3's row reads it after the core's end).
    var isEmpty: Bool {
        lock.withLock { resolving == nil && resolved == nil && resolverError == nil && owedRecord == nil && !stagedRecord && submission == nil }
    }

    /// Drops every slot at the instance's end (Codex S4) and at the core's end (F6c-2 S3): a drain
    /// that ended the flow at a seam leaves the resolving, its result or error, or a staged record,
    /// that no link took; the submission's handle and result, the executors and context go with it.
    func clear() {
        lock.withLock {
            resolving = nil; resolved = nil; resolverError = nil; owedRecord = nil; stagedRecord = false; submission = nil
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
