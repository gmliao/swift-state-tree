import Foundation

/// The keeper as the realtime adapter sees it (#1097 step 8): `LandKeeperProtocol`, plus the
/// local-only members the adapter calls, with no land type. The adapter holds one
/// `any AdapterKeeperPort`, so it isn't generic over the land's `State`.
///
/// Local only: the adapter shares the keeper's executor (`unownedExecutor`) and calls
/// `recordsSyncStream` and `submitSyncStream` inside `assumeIsolated`, so an implementation
/// must be an actor in the same process. `LandKeeper` is the only conformer.
///
/// The two members whose `LandKeeper` methods return `State` have names of their own
/// (`settleTurnErased`, `currentStateLocatedErased`): the typed methods keep their names for
/// their callers, and a requirement under the same name would either not be witnessed by the
/// typed method or make untyped calls ambiguous.
/// `AdapterKeeperPort.entryRead(for:)`: a player's entry (as `entrySession(for:)`) and the last
/// entry generation issued in the land, read together.
package struct KeeperEntryRead: Sendable {
    package var entry: (clientID: ClientID?, sessionID: SessionID?, generation: Epoch)?
    /// Every entry generation issued so far is at most this (0 before the first).
    package var lastIssued: Epoch

    package init(entry: (clientID: ClientID?, sessionID: SessionID?, generation: Epoch)?, lastIssued: Epoch) {
        self.entry = entry
        self.lastIssued = lastIssued
    }
}

package protocol AdapterKeeperPort: LandKeeperProtocol {
    // MARK: The executor

    nonisolated var unownedExecutor: UnownedSerialExecutor { get }
    /// Whether the keeper records its sync stream. Called inside `assumeIsolated`.
    var recordsSyncStream: Bool { get }
    /// Submits sync-stream drafts. Called inside `assumeIsolated`.
    func submitSyncStream(_ drafts: [SyncStreamDraft], outsideTurn: Bool)

    // MARK: The turn

    /// `LandKeeper.settleTurn(attachment:fence:)`, with the state erased.
    func settleTurnErased(attachment: KeeperAttachment?, fence: KeeperSettleFence) -> KeeperSettleTurnOutcome
    /// `LandKeeper.currentStateLocated()`, with the state erased. `LandKeeper` answers a read
    /// refused during a step with its empty state, as the typed method does, so the state is
    /// never nil from it.
    func currentStateLocatedErased() -> (state: (any StateNodeProtocol)?, position: SyncReadPosition, recordsSyncStream: Bool)
    func syncTurnNow(attachment: KeeperAttachment?, reason: SyncTurnReason, ticket: SyncTurnTicket?) -> InTurnSyncResult
    func syncTurnTicket(attachment: KeeperAttachment?) -> SyncTurnTicket?
    /// The adapter refused a call into its own core that would nest in the core's work
    /// (#546 B2-1): counted and reported as a re-entry, so the land ends; `gate`, the refusing
    /// adapter, is closed now. Called inside `assumeIsolated`.
    func refuseNestedQuery(through entry: String, closing gate: any LandKeeperTransport, attachment: KeeperAttachment?)
    func requestJoinSyncTurn() async

    // MARK: Membership

    nonisolated func makeJoin(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices,
        admitThroughTransport: Bool,
        attemptEnded: (@Sendable () -> Bool)?,
        inserted: (@Sendable () -> Void)?,
        /// The router's attempt number, nil for an unnumbered join: the keeper's intake refuses
        /// an attempt older than the player's entry's or an in-flight attempt's (#548).
        routerAttempt: UInt64?
    ) -> KeeperJoinHandle
    /// A join's `attemptEnded` was set with no cancel of its task (the budget's expiry, #546
    /// B3-3d 1c): wakes the keeper, so a parked join re-reads its void flag.
    nonisolated func wakeVoidedJoins()
    func leave(playerID: PlayerID, clientID: ClientID, sessionID: SessionID?) async throws
    func leaveEntry(playerID: PlayerID, generation: Epoch) async throws
    /// `leaveEntry`, falling to the identity leave of `clientID` and `sessionID` when the entry
    /// has moved on, in the same keeper step (#1586).
    func leaveEntryOrIdentity(playerID: PlayerID, generation: Epoch, clientID: ClientID, sessionID: SessionID?) async throws
    func entrySession(for playerID: PlayerID) -> (clientID: ClientID?, sessionID: SessionID?, generation: Epoch)?
    /// The player's entry and the last entry generation the keeper issued, from one read (#546
    /// row c): with no entry, a binding is refused if the adapter knows an entry above it.
    func entryRead(for playerID: PlayerID) -> KeeperEntryRead
    /// Installs the adapter's entry notice sink at its init (#546 row c), only into an empty
    /// slot: the keeper posts every entry insert, removal and clear to it. False when the keeper
    /// has another adapter's sink: this one stays unbound until a binding change (`setTransport`
    /// with this adapter, or its first request's bind) installs it, and the sink it replaces is
    /// then no longer current, so that adapter's registrations refuse (`.entryReplaced`).
    nonisolated func installEntryNoticeSink(_ sink: KeeperEntryNoticeSink) -> Bool

    // MARK: Inputs and the freeze

    func handleClientEvent(
        _ event: AnyClientEvent,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket
    ) async throws
    func submitAction(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket
    ) async throws -> ActionSubmission
    func awaitActionResult(sequence: Int64) async throws -> InputOutcome
    func debugDrain(generation: UInt64, timeout: Duration) async -> DebugDrainOutcome
    func debugResume(generation: UInt64)

    // MARK: Failure and mode

    func submitLandFailure(_ failure: LandFailure)
    nonisolated func notePendingFailure(_ failure: LandFailure)
    nonisolated var failure: LandFailure? { get }
    nonisolated var isDraining: Bool { get }
    nonisolated var isLive: Bool { get }
    nonisolated var hasPeriodicSync: Bool { get }

    // MARK: Tests

    var hasRequestedSyncWorkForTesting: Bool { get }
    func waitForRequestedSyncTurnsForTesting() async
}

extension LandKeeper: AdapterKeeperPort {
    /// `currentStateLocated()` with the state erased.
    package func currentStateLocatedErased() -> (state: (any StateNodeProtocol)?, position: SyncReadPosition, recordsSyncStream: Bool) {
        let located = currentStateLocated()
        return (located.state, located.position, located.recordsSyncStream)
    }
}
