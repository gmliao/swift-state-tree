// The reporting join's values (#700 K1b-5b §4.1). None depends on the land's state type, so they
// live outside `LandKeeper`: the turn side holds them in a core's input-turn waits (#700 K2-1),
// and the side isn't generic.

import Foundation
import Synchronization
import SwiftStateTurns

/// A join a keeper refuses before any of its handlers runs.
package enum KeeperJoinRefusal: Error, Equatable, Sendable {
    /// The keeper is a re-evaluation keeper (#828): it takes no join, and its replay applies the
    /// recorded joins on its own path.
    case reevaluationKeeper
}

/// The reporting join's call.
struct KeeperJoinCall: Sendable {
    let session: PlayerSession
    let clientID: ClientID
    let sessionID: SessionID
    /// The joining session's service overrides: an opaque payload the join carries to its
    /// entry and its resolvers' contexts. No segment calls through it.
    let services: LandServices
    let admitThroughTransport: Bool
    /// The router's attempt number for this join (`LandRouter`'s per-player sequence, passed by the
    /// adapter's `admitJoin(joinAttempt:)`), nil when no router numbered it (#548). The keeper's
    /// intake refuses an attempt older than one already holding or joining the player. One
    /// router per keeper: the numbers are that router's.
    var routerAttempt: UInt64? = nil
    /// The adapter's name of this attempt (#546 1b-3), which its end matches.
    var attemptID: KeeperAttemptID? = nil
    /// The core's join: its caller's cancel, set once by the facade's `onCancel` (MF2 on #1004).
    /// The join flow reads it at each seam before the commit (the caller's flag) and voids the
    /// join; after the commit the join runs to completion. Nil for a call that can't be
    /// cancelled.
    var callerCancellation: KeeperCallerCancellation? = nil
    /// Fired in the step that begins the join flow (the `.join` step), the join's place in the
    /// keeper's order (#1097, I1). A join that ends before that step never fires it;
    /// `KeeperJoinHandle` fires it when the join ends.
    var intake: KeeperJoinIntake? = nil

    /// The attempt ended outside the keeper (#1097, I1): its connection dropped, or its budget
    /// ran out. Read like the caller's cancel, by every step before the insert; a lock-guarded
    /// read that calls nothing back.
    var attemptEnded: (@Sendable () -> Bool)? = nil
    /// Called once, in the segment of the insert: the caller's mark that the join passed its
    /// commit point. A reference beside the call, as the intake signal is.
    var inserted: (@Sendable () -> Void)? = nil
    /// An attached test harness's marks for this join (#1154 D3): nil with no harness.
    var harnessMarks: KeeperHarnessJoinMarks? = nil

    /// The caller cancelled, or the attempt ended elsewhere (the core's join only).
    var callerCancelled: Bool { callerCancellation?.isSet == true || attemptEnded?() == true }
}

/// A test harness's marks for one join (#1154 D3), bound to its session: `taken` in the
/// segment that gives the join its place (or refuses it before that), `replied` in the segment
/// that fixes its reply. Both synchronous.
struct KeeperHarnessJoinMarks: Sendable {
    let taken: @Sendable () -> Void
    let replied: @Sendable () -> Void
    let inserted: (@Sendable () -> Void)?

    init?(_ seams: KeeperHarnessSeams?, session: SessionID) {
        guard let seams, seams.joinTaken != nil || seams.joinReplied != nil || seams.joinInserted != nil else { return nil }
        let taken = seams.joinTaken, replied = seams.joinReplied
        self.taken = { taken?(session) }
        self.replied = { replied?(session) }
        if let joinInserted = seams.joinInserted {
            self.inserted = { joinInserted(session) }
        } else {
            self.inserted = nil
        }
    }
}

/// What `joinReportingAdmission` did.
package struct KeeperJoinOutcome: Sendable {
    package let decision: JoinDecision
    /// The transport admitted the session inside the join
    /// (`LandKeeperTransport.admitJoiningSessionInStep` admitted it). When `false`, the caller
    /// admits it after the join returns, so a session is admitted exactly once.
    package let admitted: Bool
    /// The join was refused as stale at CanJoin's decision, before anything acted on it (the
    /// join flow's resolve link: a newer attempt for the player, #234): nothing changed.
    /// Never set by `decision`, the land's own answer.
    package private(set) var refusedStale = false
    /// The generation of the entry the join inserted (`KeeperPlayerEntry.generation`), the
    /// ticket the transport binds the session's input to (#1055). Set exactly when the join
    /// inserted: the two constructors pair them, so an inserted outcome can't be built without
    /// it. Nil for a denied join and for a stale refusal.
    package let entryGeneration: Epoch?

    private init(decision: JoinDecision, admitted: Bool, refusedStale: Bool, entryGeneration: Epoch?) {
        self.decision = decision
        self.admitted = admitted
        self.refusedStale = refusedStale
        self.entryGeneration = entryGeneration
    }

    /// A join that inserted the entry with `entryGeneration`.
    /// An inserted join was allowed (CanJoin allows or denies, #1309).
    package static func inserted(entryGeneration: Epoch, admitted: Bool) -> KeeperJoinOutcome {
        KeeperJoinOutcome(decision: .allow, admitted: admitted, refusedStale: false, entryGeneration: entryGeneration)
    }

    /// A join that inserted nothing: the land denied it, or the transport refused it as stale.
    package static func notInserted(_ decision: JoinDecision, refusedStale: Bool = false) -> KeeperJoinOutcome {
        KeeperJoinOutcome(decision: decision, admitted: false, refusedStale: refusedStale, entryGeneration: nil)
    }
}

/// A join's intake signal (#1097, I1): set once, when the join has taken its place in the
/// keeper's order or has ended. A step only sets it; it never waits on it.
final class KeeperJoinIntake: @unchecked Sendable {
    let answerWork: HostWork?

    init(answerWork: HostWork? = nil) { self.answerWork = answerWork }

    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !fired else { return [] }
            fired = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in resumed { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let already = lock.withLock {
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if already { continuation.resume() }
        }
    }
}

/// A join that began (#1097, I1): `beginJoin` returns it once the join's intake ran, and the
/// join's one outcome is awaited apart from that. The transport adapter starts a join inside
/// its membership queue and awaits the outcome outside it.
package struct KeeperJoinHandle: Sendable {
    let task: Task<KeeperJoinOutcome, any Error>
    let intake: KeeperJoinIntake
    /// Tests: the keeper's count of cancel requests (`KeeperTestPort.joinTaskCancels`), counted
    /// at the request, so a cancel of a join that already ended counts too; nil off a live keeper.
    var cancelRequests: KeeperRequestCount? = nil

    /// Returns once the join took its place in the keeper's order, or ended before that: the
    /// join's task fires the signal on every return and throw.
    package func waitForIntake() async { await intake.wait() }

    /// The join's one completion. The awaiting task's cancel is not forwarded: a join made
    /// through the adapter's queue never saw its caller's cancel, and still doesn't.
    package func outcome() async throws -> KeeperJoinOutcome { try await task.value }

    /// Cancels the join as its caller would: every step before the insert voids it; after the
    /// insert it runs to its end and `outcome()` returns the real result. Synchronous.
    package func cancel() {
        cancelRequests?.note()
        task.cancel()
    }
}

/// Tests: a live keeper's count of one kind of request, relaxed: the join cancel requests
/// (`KeeperJoinHandle.cancel()`) and the void wakes (`LandKeeper.wakeVoidedJoins()`). The
/// budget's expiry voids a join through its flag and a wake, never through a cancel (#546 B3-3d
/// 1c, r29c-2, r29f); a disconnect and a close outside the lanes still cancel.
package final class KeeperRequestCount: Sendable {
    private let requests = Atomic<Int>(0)

    init() {}

    var count: Int { requests.load(ordering: .relaxed) }

    func note() { requests.add(1, ordering: .relaxed) }
}
