// The reporting join's values (#700 K1b-5b §4.1). None depends on the land's state type, so they
// live outside `LandKeeper`: the turn side holds them in a core's input-turn waits (#700 K2-1),
// and the side isn't generic. `LandKeeper` keeps its spellings (`JoinCall`, `JoinDecided`,
// `JoinOutcome`) as typealiases.

/// The reporting join's call.
struct KeeperJoinCall: Sendable {
    let session: PlayerSession
    let clientID: ClientID
    let sessionID: SessionID
    /// The joining session's service overrides: an opaque payload the join carries to its
    /// entry and its resolvers' contexts. No segment calls through it.
    let services: LandServices
    let admitThroughTransport: Bool
    /// The core's join: its caller's cancel, set once by the facade's `onCancel` (MF2 on #1004).
    /// Every step before the insert reads it and voids the join; after the insert the join runs
    /// to completion. Nil on the keeper's path, which reads `Task.isCancelled` (it diverges at
    /// the kick and after the insert until 4d-5, plan §15).
    var callerCancellation: KeeperCallerCancellation? = nil

    /// The caller cancelled (the core's join only).
    var callerCancelled: Bool { callerCancellation?.isSet == true }
}

/// What the reporting join carries from J2's decision on.
struct KeeperJoinDecided: Sendable {
    let call: KeeperJoinCall
    let decision: JoinDecision
    let playerID: PlayerID
    let reservation: Epoch?
    /// The attempt's fencing token, taken at J2 (`latestJoinArrivals`).
    let arrival: Epoch
}

/// What `joinReportingAdmission` did.
package struct KeeperJoinOutcome: Sendable {
    package let decision: JoinDecision
    /// The transport admitted the session inside the join
    /// (`LandKeeperTransport.admitJoiningSessionInStep` admitted it). When `false`, the caller
    /// admits it after the join returns, so a session is admitted exactly once.
    package let admitted: Bool
    /// The transport refused the join for the player CanJoin resolved, before anything
    /// acted on it (`LandKeeperTransport.refusesResolvedJoin`, #234): nothing changed.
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
    package static func inserted(_ decision: JoinDecision, entryGeneration: Epoch, admitted: Bool) -> KeeperJoinOutcome {
        KeeperJoinOutcome(decision: decision, admitted: admitted, refusedStale: false, entryGeneration: entryGeneration)
    }

    /// A join that inserted nothing: the land denied it, or the transport refused it as stale.
    package static func notInserted(_ decision: JoinDecision, refusedStale: Bool = false) -> KeeperJoinOutcome {
        KeeperJoinOutcome(decision: decision, admitted: false, refusedStale: refusedStale, entryGeneration: nil)
    }
}
