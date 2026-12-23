import Foundation
import SwiftStateTurns

/// The keeper as the realtime adapter sees it (#1097 step 8): `LandKeeperProtocol`, plus the
/// local-only members the adapter calls, with no land type. The adapter holds one
/// `any AdapterKeeperPort`, so it isn't generic over the land's `State`.
///
/// Local only: the adapter shares the keeper's executor (`unownedExecutor`) and calls
/// `recordsSyncStream` and `submitSyncStream` inside `assumeIsolated`, so an implementation
/// must be an actor in the same process. `LandKeeper` is the only conformer.
///
package protocol AdapterKeeperPort: LandKeeperProtocol {
    // MARK: The executor

    nonisolated var domain: TurnDomain { get }
    nonisolated var unownedExecutor: UnownedSerialExecutor { get }
    /// Whether the keeper records its sync stream. Called inside `assumeIsolated`.
    var recordsSyncStream: Bool { get }
    /// Submits sync-stream drafts. Called inside `assumeIsolated`.
    func submitSyncStream(_ drafts: [SyncStreamDraft], outsideTurn: Bool)

    // MARK: The turn

    /// `LandKeeper.settleTurn(attachment:fence:)`, with the state erased.
    func settleTurnErased(attachment: KeeperAttachment?, fence: KeeperSettleFence) -> KeeperSettleTurnOutcome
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
        routerAttempt: UInt64?,
        answerWork: HostWork?
    ) -> KeeperJoinHandle
    /// Posts a join attempt's join (#546 cut 1), and its end below: `reply` is registered under the
    /// message's token, then the message is posted, never refused. No await, from any thread, so an
    /// owed command calls it in its hand-off. Every post gets one reply through `reply`, an ended
    /// keeper's included (`replierEnded`, at once), so there's nothing to return.
    nonisolated func postAttemptJoin(_ join: KeeperAttemptJoin, reply: ReplyCredit<KeeperAttemptReply>)
    nonisolated func postAttemptEnd(_ end: KeeperAttemptEnd, reply: ReplyCredit<KeeperAttemptReply>)
    /// A join's `attemptEnded` was set with no cancel of its task (the budget's expiry, #546
    /// B3-3d 1c): wakes the keeper, so a parked join re-reads its void flag.
    nonisolated func wakeVoidedJoins()
    /// Request a snapshot after the entry notice sink recovers from overflow.
    nonisolated func requestEntryRelist()
    func leave(playerID: PlayerID, clientID: ClientID, sessionID: SessionID?) async throws
    func leaveEntry(playerID: PlayerID, generation: Epoch) async throws
    /// `leaveEntry`, falling to the identity leave of `clientID` and `sessionID` when the entry
    /// has moved on, in the same keeper step (#1586).
    func leaveEntryOrIdentity(playerID: PlayerID, generation: Epoch, clientID: ClientID, sessionID: SessionID?) async throws
    func entrySession(for playerID: PlayerID) -> (clientID: ClientID?, sessionID: SessionID?, generation: Epoch)?
    /// Installs the adapter's sink for entry removals if the slot is empty (#546 row c).
    /// Returns false if another sink occupies the slot. Binding a transport that owns a
    /// sink makes that sink current for subsequent removals.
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

extension LandKeeper: AdapterKeeperPort {}
