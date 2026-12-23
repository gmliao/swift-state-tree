// Tests/SwiftStateTreeTransportTests/KeeperOnlyLeaveRetireTests.swift
//
// #1069: a host's keeper-only leave removes the player's entry behind the adapter. The keeper's
// removal notice (`.entryRemoved(player, generation)`) now retires every session the adapter
// holds bound to exactly that entry: its state ends as a supersede's old session's does, and its
// connection closes with 4018 `removedByHost`. Before, the session stayed bound and each later
// frame was refused at the keeper's intake, with nothing to tell the client.

import Foundation
import Logging
import Synchronization
import Testing
import SwiftStateTurns
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

enum HostRemovalActionGates {
    private static let keys = KeyedGates(firstKey: 80_000) { TestGate() }
    static func freshKey() -> Int { keys.freshKey() }
    static func gate(_ key: Int) -> TestGate { keys.gate(key) }
}

@Payload
struct HostRemovalPendingAction: ActionPayload {
    typealias Response = HostRemovalPendingReply
    let key: Int
}

@Payload
struct HostRemovalPendingReply: ResponsePayload {
    let ok: Bool
}

@PlainData
struct HostRemovalPendingOutput: ResolverOutput {}

@PlainData
struct HostRemovalPendingResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = HostRemovalPendingOutput
    let key: Int

    func resolve(_ deps: NoServices) async throws -> HostRemovalPendingOutput {
        await HostRemovalActionGates.gate(key).arrive()
        return HostRemovalPendingOutput()
    }
}

@StateNodeBuilder
struct HostRemovalState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
    init() {}
}

/// A connection that records its closes' codes and arrives at `closed` on each.
actor HostRemovalConnection: WebSocketConnection {
    private(set) var closes: [UInt16] = []
    private(set) var sent: [Data] = []
    let closed = TestGate()

    init() { closed.open() }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws { sent.append(data) }
    func close() async throws { await record(1000) }
    func close(with close: SessionClose) async throws { await record(close.code) }

    private func record(_ code: UInt16) async {
        closes.append(code)
        await closed.arrive()
    }

    /// The text frames sent, decoded as JSON objects, for a row that reads an error's code.
    var sentTexts: [String] { sent.compactMap { String(data: $0, encoding: .utf8) } }
}

/// A land with OnJoin and OnLeave counters, its adapter over a `WebSocketTransport`, and one
/// connected session per call to `connect`.
struct HostRemovalFixture {
    let harness: AdapterTestHarness<HostRemovalState>
    let transport: WebSocketTransport
    var keeper: LandKeeper<HostRemovalState> { harness.land.keeper }
    var adapter: TransportAdapter { harness.adapter }

    final class JoinHook: Sendable {
        let callback = Mutex<(@Sendable () -> Void)?>(nil)
    }
    let joinHook: JoinHook

    init(recording: Bool = false, logger: Logger? = nil) async throws {
        let hook = JoinHook()
        joinHook = hook
        let definition = Land("keeper-only-leave", using: HostRemovalState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                HandleAction(HostRemovalPendingAction.self).prepare { _, action, _ in
                    HostRemovalPendingResolver(key: action.key)
                } apply: { _, _, _, _ in HostRemovalPendingReply(ok: true) }
                OnJoin { state, _ in
                    state.joins += 1
                    let callback = hook.callback.withLock { $0 }
                    callback?()
                }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        let transport = WebSocketTransport()
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        harness = try await AdapterTestHarness(
            definition, initialState: HostRemovalState(), transport: transport, landID: "keeper-only-leave", recording: recording, logger: logger)
        self.transport = transport
    }

    /// Connects `session` (client `c<n>`, the n-th connection) and returns its connection.
    func connect(_ session: SessionID) async -> HostRemovalConnection {
        let connection = HostRemovalConnection()
        _ = await transport.handleConnection(sessionID: session, connection: connection)
        return connection
    }

    /// Connects `session` and joins it as `player` through the adapter (bound `.entry(g)`).
    func join(_ player: String, session: String, client: String) async throws -> HostRemovalConnection {
        let connection = await connect(SessionID(session))
        let joined = try await harness.join(player, session: session, client: client, connect: false)
        #expect(joined != nil, "control: the join of \(session) didn't complete")
        return connection
    }

    /// A host's keeper-only leave, without the adapter.
    func keeperLeave(_ player: String, client: String, session: String) async throws {
        try await keeper.leave(playerID: PlayerID(player), clientID: ClientID(client), sessionID: SessionID(session)) // keeper-entry: allow the row is about a host's keeper-only leave
    }

    /// A host's keeper-only join, without the adapter.
    func keeperJoin(_ player: String, client: String, session: String) async throws {
        let decision = try await keeper.join( // keeper-entry: allow the row is about a host's keeper-only join
            session: PlayerSession(playerID: player, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: ClientID(client), sessionID: SessionID(session), services: LandServices())
        guard case .allow = decision else {
            Issue.record("control: the keeper's join of \(session) was denied")
            return
        }
    }

    /// The adapter's core takes its mailbox (a query does, first) and flushes what it emitted:
    /// every notice posted before this call is stepped when it returns.
    func takeNotices() async {
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
    }

    /// The generation of `player`'s keeper entry; nil when it has none.
    func generation(_ player: String) async -> Epoch? {
        await keeper.entryGenerationForRetireTests(PlayerID(player))
    }

    func isJoined(_ session: String) async -> Bool {
        await adapter.isJoined(sessionID: SessionID(session))
    }

    func counts() async -> (players: Int, joins: Int, leaves: Int) {
        await keeper.waitForInFlightWorkForTesting()
        let state = await keeper.currentState()
        return (await keeper.playerCount(), state.joins, state.leaves)
    }
}

extension LandKeeper {
    /// The generation of `player`'s entry; nil when it has none.
    func entryGenerationForRetireTests(_ player: PlayerID) async -> Epoch? {
        await liveTurns?.entryGenerationForRetireTests(player)
    }
}

extension LiveLandTurns {
    func entryGenerationForRetireTests(_ player: PlayerID) -> Epoch? { core.read { $0.players[player]?.generation } }
}

@Suite("#1069: a keeper-only leave retires the adapter's session", .timeLimit(.minutes(2)))
struct KeeperOnlyLeaveRetireTests {
    /// P1 kept: the session is unbound and closed with 4018; the player's state is cleared;
    /// no output is dropped for a key that isn't live.
    @Test("A host's keeper-only leave unbinds the session and closes it with 4018")
    func keeperOnlyLeaveRetiresTheSession() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        _ = try #require(await f.generation("p1"), "control: no keeper entry")
        let dropped = await f.adapter.coreDroppedOutputsForTesting
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        await f.takeNotices()
        #expect(await withinHangBound { await connection.closed.waitForArrivals(1) }, "no close reached the connection")
        #expect(await f.adapter.isJoined(sessionID: SessionID("s1")) == false, "the session is still bound")
        #expect(await f.adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await f.adapter.sessionsRemovedByHost == 1)
        #expect(await f.adapter.coreDroppedOutputsForTesting == dropped, "the retire's output was dropped")
        #expect(await connection.closes == [SessionClose.Code.removedByHost])
        let counts = await f.counts()
        #expect(counts.players == 0 && counts.joins == 1 && counts.leaves == 1, "\(counts)")
    }

    @Test("Q1 (rev. #1623): a keeper-only leave retires the connection and drops its held ACK")
    func keeperRemovalDropsHeldActionAnswer() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let key = HostRemovalActionGates.freshKey()
        let resolver = HostRemovalActionGates.gate(key)
        let held = TestGate()
        defer { resolver.open(); held.open() }
        await f.adapter.installHolds(HoldRegistry.at(.actionResponse) { await held.arrive() })
        let envelope = ActionEnvelope(typeIdentifier: String(describing: HostRemovalPendingAction.self),
                                      payload: AnyCodable(HostRemovalPendingAction(key: key)))
        let frame = try JSONEncoder().encode(TransportMessage.action(requestID: "A", action: envelope))
        let before = await f.adapter.actionResponsesFinishedForTesting()
        await f.adapter.onMessage(frame, from: SessionID("s1"))
        try #require(await withinHangBound { await resolver.waitForArrivals(1) })
        resolver.open()
        try #require(await withinHangBound { await held.waitForArrivals(1) })
        #expect(await f.keeper.actionJobCountsForTesting().slots == 0)
        #expect(await f.adapter.pendingActionCountForTesting(SessionID("s1")) == 1)
        #if DEBUG
        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        #endif
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 1)
        #expect(await withinHangBound { await connection.closed.waitForArrivals(1) })
        #expect(await connection.closes == [SessionClose.Code.removedByHost])
        #expect(await f.adapter.actionTablesEmpty(), "host removal retires A before the worker returns")
        held.open()
        try #require(await withinHangBound {
            await f.adapter.waitForActionResponsesFinishedForTesting(before + 1)
        })
        #expect(await f.adapter.actionResponsesFinishedForTesting() == before + 1)
        #expect(await f.adapter.staleActionAnswersDropped == 0, "no answer reached the encoding fence")
        #expect(!f.adapter.outputGate.isClosed)
        let frames = await connection.sent
        for frame in frames {
            guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame) else { continue }
            if case .actionResponse = message.payload { Issue.record("unexpected ACK") }
            if case .error = message.payload { Issue.record("unexpected error") }
        }
        #expect(await f.adapter.actionTablesEmpty())
    }

    /// §3: the player's last session retired: its state goes, and the sync stream's clear is
    /// recorded once (the flush's one keeper call, as `.clearPlayerAfterJoinLeave`'s).
    @Test("With recording on, the retire of the player's last session records the sync stream's clear once")
    func retireRecordsTheClearOnce() async throws {
        let f = try await HostRemovalFixture(recording: true)
        _ = try await f.join("p1", session: "s1", client: "c1")
        // The leave's own entries, with the notice parked: the baseline.
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        _ = await f.counts()
        let before = await f.keeper.syncStreamCounterForTesting()
        hold.release()
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 1, "control: the retire didn't run")
        _ = await f.counts()
        #expect(await f.keeper.syncStreamCounterForTesting() == before + 1, "the retire's clear wasn't recorded exactly once")
    }

    /// §4: the adapter's own disconnect unbinds the session first; the notice finds nothing.
    @Test("The adapter's disconnect before the notice: one OnLeave, no 4018")
    func disconnectBeforeTheNotice() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(await connection.closes.isEmpty)
        let counts = await f.counts()
        #expect(counts.players == 0 && counts.leaves == 1, "\(counts)")
    }

    /// §4: the notice held while the adapter disconnects, then released: the disconnect's leave
    /// finds the entry gone, and the retire finds no binding.
    @Test("The notice held across the adapter's disconnect: one OnLeave, no 4018")
    func noticeHeldAcrossTheDisconnect() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        #expect(hold.parked.count == 1, "control: the removal wasn't parked: \(hold.parked)")
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        hold.release()
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(await connection.closes.isEmpty)
        let counts = await f.counts()
        #expect(counts.players == 0 && counts.leaves == 1, "\(counts)")
    }

    /// §4, §5: the player's newer entry is untouched. g1's notice is held while s1 disconnects
    /// and p1 rejoins on s2 under g2; g1's retire then finds s2 bound to g2 and keeps it.
    @Test("An older entry's removal keeps the player's session bound to a newer entry")
    func olderRemovalKeepsTheNewerBinding() async throws {
        let f = try await HostRemovalFixture()
        _ = try await f.join("p1", session: "s1", client: "c1")
        let g1 = try #require(await f.generation("p1"), "control: no keeper entry")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        let s2 = try await f.join("p1", session: "s2", client: "c2")
        guard let g2 = await f.generation("p1"), g2 > g1, await f.isJoined("s2") else {
            Issue.record("control: s2 isn't joined under a newer entry")
            hold.release()
            return
        }
        #expect(hold.parked.contains(.removed(PlayerID("p1"), g1)), "control: g1's removal wasn't parked: \(hold.parked)")
        hold.release()
        await f.takeNotices()
        #expect(await f.isJoined("s2"), "g1's removal unbound s2")
        #expect(await f.generation("p1") == g2)
        #expect(await s2.closes.isEmpty)
        #expect(await f.adapter.sessionsRemovedByHost == 0)
    }

    /// §5, the reverse case: a removal of a newer generation than the binding's keeps it.
    @Test("A newer entry's removal keeps a session bound to an older entry")
    func newerRemovalKeepsTheOlderBinding() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let g1 = try #require(await f.generation("p1"), "control: no keeper entry")
        await f.adapter.retireSessions(of: PlayerID("p1"), entry: Epoch(rawValue: g1.rawValue + 1))
        #expect(await f.isJoined("s1"), "a newer generation's retire unbound s1")
        #expect(await connection.closes.isEmpty)
        #expect(await f.adapter.sessionsRemovedByHost == 0)
    }
}

extension LandKeeper where State == HostRemovalState {
    /// Tests: fills `adapter`'s mailbox (posting to it directly, past the sink and its park)
    /// until it refuses, then releases `hold`, in one segment of the executor the adapter's core
    /// shares with this keeper, so the core can't take its mailbox in between: the parked
    /// notices meet a full mailbox.
    fileprivate func fillThenRelease(_ adapter: TransportAdapter, _ hold: EntryNoticeHold, parkNext: Bool = false) -> (refusedBefore: Int, refusedAfter: Int, phase: KeeperEntryNoticeSink.Phase) {
        let sink = adapter.entryNoticeSink
        var posted = 0
        while adapter.post(.entryRemoved(PlayerID("junk-\(posted)"), Epoch(rawValue: 1))), posted < 1 << 16 {
            posted += 1
        }
        let before = sink.refusedDeliveries
        hold.release()
        if parkNext { hold.park.hold() }
        return (before, sink.refusedDeliveries, sink.phase)
    }
}

private final class RecoveryCount: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var arrivalCount: Int { lock.withLock { total } }
    func record() { lock.withLock { total += 1 } }
}

private struct RecoveryHandler: LogHandler {
    let count: RecoveryCount
    var logLevel: Logger.Level = .warning
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
             source: String, file: String, function: String, line: UInt) {
        if message.description == "Entry notices recovered after an overflow" { count.record() }
    }
}

@Suite("#1622: relist after a lost removal notice", .timeLimit(.minutes(2)))
struct KeeperOnlyLeaveLostNoticeTests {
    @Test("T1: recovery retires the lost removal exactly once with 4018")
    func lostRemovalNoticeIsRetiredAfterTheRelist() async throws {
        let recoveries = RecoveryCount()
        let logger = Logger(label: "notice") { _ in RecoveryHandler(count: recoveries) }
        let f = try await HostRemovalFixture(logger: logger)
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let sink = f.adapter.entryNoticeSink
        #expect(sink.phase == .live)
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        #expect(hold.parked.count == 1, "control: the removal wasn't parked: \(hold.parked)")
        let refused = await f.keeper.fillThenRelease(f.adapter, hold)
        #expect(refused.phase == .overflowed)
        #expect(refused.refusedAfter == refused.refusedBefore + 1, "control: the removal wasn't refused: \(refused)")
        await f.takeNotices()
        #expect(sink.phase == .live, "the sink didn't recover")
        #expect(recoveries.arrivalCount == 1)
        try await expectRetired(f, connection)
    }

    @Test("T2: the relist leaves a player in the snapshot and its frames alone")
    func listedPlayerStaysBound() async throws {
        let f = try await HostRemovalFixture()
        let old = try await f.join("p1", session: "s1", client: "c1")
        let live = try await f.join("p2", session: "s2", client: "c2")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        // OnLeave broadcasts the new leave count before the lost notice is released.
        try await settle(f)
        let frames = await live.sent
        let refused = await f.keeper.fillThenRelease(f.adapter, hold)
        try #require(refused.phase == .overflowed)
        await f.takeNotices()
        try await expectRetired(f, old)
        #expect(await f.isJoined("s2"))
        #expect(await live.closes.isEmpty)
        #expect(await live.sent == frames)
    }

    @Test("T1b: a join takes the relist through its in-step failure check")
    func relistDuringJoin() async throws {
        let f = try await HostRemovalFixture()
        let old = try await f.join("p1", session: "s1", client: "c1")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        try #require(hold.park.takeAll().count == 1)
        let live = try #require(f.keeper.liveTurns)
        let credits = try #require(live.keeperBehavior.flowReads?.credits)
        let takes = RecoveryCount()
        credits.holdsForTesting.voidTaken = { consumer in
            if consumer == .inStepTake { takes.record() }
        }
        // The adjacent void is an independent witness of which take ran.
        f.joinHook.callback.withLock { callback in
            callback = { [weak keeper = f.keeper] in
                keeper?.requestEntryRelist()
                keeper?.wakeVoidedJoins()
            }
        }
        try await f.keeperJoin("q", client: "c2", session: "s2")
        try await expectRetired(f, old)
        #expect(takes.arrivalCount == 1)
    }

    @Test("T4b: recovery posts through its credit even with no ordinary keeper slots")
    func fullKeeperMailbox() async throws {
        let f = try await HostRemovalFixture()
        let old = try await f.join("p1", session: "s1", client: "c1")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        let live = try #require(f.keeper.liveTurns)
        try await f.adapter.recoverWithFullKeeperMailbox(live, hold)
        try await expectRetired(f, old)
    }

    /// Refuse a real removal, then park the recovery snapshot before the shared
    /// executor can take another job. The returned hold owns that snapshot alone.
    private func lostRemoval(_ f: HostRemovalFixture) async throws -> (HostRemovalConnection, EntryNoticeHold, Epoch) {
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let generation = try #require(await f.generation("p1"))
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        try #require(hold.parked == [.removed(PlayerID("p1"), generation)])
        let loss = await f.keeper.fillThenRelease(f.adapter, hold, parkNext: true)
        try #require(loss.phase == .overflowed)
        await f.takeNotices()
        try await settle(f)
        try #require(hold.parked == [.listed([:], mark: generation)])
        try #require(await f.isJoined("s1"))
        return (connection, hold, generation)
    }

    @Test("T3/T3b: a delayed result cannot retire a join newer than the snapshot", arguments: [false, true])
    func newerJoinSurvivesDelayedList(delayedPull: Bool) async throws {
        let f = try await HostRemovalFixture()
        let (old, hold, mark) = try await lostRemoval(f)
        let newer = try await f.join("q", session: "s2", client: "c2")
        let generation = try #require(await f.generation("q"))
        try #require(generation > mark)
        try #require(await f.isJoined("s2"))
        if delayedPull {
            // Deliver the old result directly as mail after admission, bypassing the sink.
            let notices = hold.park.takeAll()
            guard case let .listed(entries, watermark) = notices.first else {
                Issue.record("missing snapshot")
                return
            }
            try #require(f.adapter.post(.entriesListed(entries, mark: watermark)))
        } else {
            #expect(hold.release() == 1)
        }
        try await expectRetired(f, old)
        #expect(await f.isJoined("s2"))
        #expect(await newer.closes.isEmpty)
    }

    @Test("T4: refusal of the snapshot triggers another recovery")
    func refusedListRecoversAgain() async throws {
        let recoveries = RecoveryCount()
        let logger = Logger(label: "notice") { _ in RecoveryHandler(count: recoveries) }
        let f = try await HostRemovalFixture(logger: logger)
        let (old, hold, _) = try await lostRemoval(f)
        let loss = await f.keeper.fillThenRelease(f.adapter, hold)
        try #require(loss.phase == .overflowed)
        #expect(loss.refusedAfter == loss.refusedBefore + 1)
        await f.takeNotices()
        try await expectRetired(f, old)
        #expect(recoveries.arrivalCount == 2)
    }

    @Test("T7: a snapshot delivered after the closing latch leaves teardown in charge")
    func listedAfterClosingLatch() async throws {
        let f = try await HostRemovalFixture()
        let (old, hold, _) = try await lostRemoval(f)
        await f.adapter.endSessionTicketsForTeardown()
        #expect(hold.release() == 1)
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(await !old.closes.contains(SessionClose.Code.removedByHost))
    }

    @Test("T9: a takeover with a relist in flight closes the old connection once with 4017")
    func takeoverWithRelist() async throws {
        let f = try await HostRemovalFixture()
        let old = try await f.join("p1", session: "s1", client: "c1")
        let g = try #require(await f.generation("p1"))
        let hold = f.adapter.holdEntryNoticesForTesting()
        f.joinHook.callback.withLock { callback in
            callback = { [weak keeper = f.keeper] in keeper?.requestEntryRelist() }
        }
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        try await settle(f)
        let replacement = try #require(await f.generation("p1"))
        try #require(replacement > g)
        #expect(hold.parked == [.removed(PlayerID("p1"), g), .listed([PlayerID("p1"): replacement], mark: replacement)])
        hold.release()
        try await settle(f)
        #expect(await old.closes == [SessionClose.Code.superseded])
        #expect(await !f.isJoined("s1"))
        #expect(await f.adapter.sessionsRemovedByHost == 0)
    }

    private func settle(_ f: HostRemovalFixture) async throws {
        let cores = FixtureCores(keeper: f.keeper, adapter: f.adapter, webSocket: f.transport)
        let result = await FixtureSettle(cores).settle()
        try #require(result.isSettled, "fixture failed to settle: \(result)")
    }

    private func expectRetired(_ f: HostRemovalFixture, _ connection: HostRemovalConnection) async throws {
        try await settle(f)
        #expect(await !f.isJoined("s1"))
        #expect(await f.adapter.sessionsRemovedByHost == 1)
        #expect(await connection.closes == [SessionClose.Code.removedByHost])
    }
}

@Suite("#1069 r0: the retire against the keeper's own steps", .timeLimit(.minutes(2)))
struct KeeperOnlyLeaveRetireInStepTests {
    /// S2: a host's raw keeper join of a player the adapter binds is a takeover: its kick posts
    /// `removed`, and the kick's retirement (`retireSessionInStep`) ends the old session with
    /// 4017 in the same step.
    @Test("A host's raw keeper join of a bound player: the old session ends with 4017, not 4018")
    func rawKeeperJoinTakeoverClosesWith4017() async throws {
        let f = try await HostRemovalFixture()
        let old = try await f.join("p1", session: "s1", client: "c1")
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        await f.takeNotices()
        #expect(await withinHangBound { await old.closed.waitForArrivals(1) }, "the old session was never closed")
        #expect(await old.closes == [SessionClose.Code.superseded])
        #expect(await f.isJoined("s1") == false)
        #expect(await f.adapter.sessionsRemovedByHost == 0)
    }

    /// S1: from the land's closing latch on, the teardown owns every session's end. A host's
    /// removal stepped after the latch retires nothing: the session gets the teardown's close.
    @Test("A host's removal stepped after the land's closing latch retires nothing: no 4018")
    func removalAfterTheClosingLatchRetiresNothing() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        await f.adapter.endSessionTicketsForTeardown()
        hold.release()
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 0, "a retire ran after the latch")
        #expect(await connection.closes.contains(SessionClose.Code.removedByHost) == false)
    }

    /// r1 (Q3, the actor path): a removal in the mailbox, its wake held, before the session's own
    /// disconnect starts. The session ends once: the removal is stepped at the disconnect's entry
    /// (its first mailbox take) and retires it, and the detach finds no member (one OnLeave, no
    /// second end). This covers the entry's take only; the gap after it, before the detach's
    /// act, is `removalPendingInTheDetachGap`.
    /// Codex D3 on #1623: the disconnect's entry has taken the mailbox, and its detach worker is
    /// held before its act; the keeper removes the entry and its removal is appended, its wake
    /// held. The detach unbinds before its first mailbox-taking query (its `.endSession`
    /// step's `unbind`), so the removal stepped there finds no binding: the disconnect ends the session,
    /// and no retire is counted. Red with the unbind after `endInboundQueue` (M13), with H2's
    /// deferral kept: the actor path isn't in a keeper step.
    ///
    /// Superseded by #1698 §2.4's row D-mail (#546 B3-1c PR 1 commit 4c): D3 pinned "the
    /// disconnect wins" for the interim order (unbind before any take). The detach is now one
    /// query, its act's first statement, so a removal appended in the gap is stepped at that take
    /// as if it arrived before the detach: the removal owns the end (4018), and the detach finds
    /// no member and answers its `.none` plan (no keeper leave of its own). Same outcome as
    /// `removalPendingAcrossTheDisconnect`, which pins the arrival before the disconnect's entry;
    /// this row pins the arrival after it. D3's real guard (its mutant M13: a take after the
    /// site's first write) is the take-probe row "caller act: a disconnect" and its mutant.
    @Test("D-mail: a removal appended between the disconnect's entry and its detach owns the end; the detach ends nothing", .callsOnly("the gap between a disconnect's entry and its detach, which exists only while it waits for the land's lane; by mail, KeeperOnlyLeaveRetireTests \"A removal pending across the session's own disconnect: one end, at most one close\""))
    func removalPendingInTheDetachGap() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        _ = try await f.join("p0", session: "s0", client: "c0")
        let generation = try #require(await f.generation("p1"), "control: no keeper entry")
        // #546 B3-1c PR 4 plan D7: no hold in the disconnect's flow. Another session's prior
        // leave, held at the keeper's leave, owns `.membership` (`.leaving`), so s1's disconnect
        // parks at its gate behind it; the removal is appended then; the leave's completion is
        // the entry that takes the mail before it hands the lane on.
        let leave = TestGate(), appended = TestGate()
        defer { leave.open(); appended.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        let prior = Task { await f.adapter.onDisconnect(sessionID: SessionID("s0"), clientID: ClientID("c0")) }
        try #require(await leave.waitForArrivals(1), "control: the prior leave never reached the keeper's hold")
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: SessionID("s1"), clientID: ClientID("c1")) }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.land.queue.count == 1 }, "control: s1's disconnect never parked behind the prior leave")
        let parked = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        _ = parked.park.takeAll()
        let posting = Task { await f.adapter.postForTesting(.entryRemoved(PlayerID("p1"), generation), afterAppend: { await appended.arrive() }) }
        try #require(await appended.waitForArrivals(1), "control: the removal wasn't appended")
        leave.open()
        _ = await prior.value
        #expect(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        appended.open()
        #expect(await posting.value, "control: the removal wasn't accepted")
        await f.takeNotices()
        #expect(await f.adapter.sessionsRemovedByHost == 1, "the removal stepped at the detach's take didn't own the end")
        #expect(await !f.isJoined("s1"))
        // The close reaches the connection after the removal returns (a serial run shows it).
        #expect(await withinHangBound { await connection.closed.waitForArrivals(1) }, "no close reached the connection")
        #expect(await connection.closes == [SessionClose.Code.removedByHost], "not exactly one close, the removal's")
        let counts = await f.counts()
        // p0's own leave and p1's keeper-only leave: p1's OnLeave once.
        #expect(counts.players == 0 && counts.leaves == 2, "OnLeave ran other than once for p1: \(counts)")
    }

    @Test("A removal pending across the session's own disconnect: one end, at most one close")
    func removalPendingAcrossTheDisconnect() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let g1 = try #require(await f.generation("p1"), "control: no keeper entry")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        _ = hold.park.takeAll()
        let appended = TestGate()
        let posting = Task { await f.adapter.postForTesting(.entryRemoved(PlayerID("p1"), g1), afterAppend: { await appended.arrive() }) }
        #expect(await appended.waitForArrivals(1), "control: the removal wasn't appended")
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        appended.open()
        _ = await posting.value
        await f.takeNotices()
        // The disconnect's first core entry takes the mailbox before its detach (no mail can be
        // appended inside the detach's segment: the keeper shares the executor), so the removal
        // is stepped first and retires the bound session once; the detach then finds nothing.
        #expect(await f.adapter.sessionsRemovedByHost == 1, "the removal wasn't stepped before the detach")
        let closes = await connection.closes
        #expect(closes.count <= 1, "two closes: \(closes)")
        // The connection had ended, so nobody may get the close; one that goes out is the removal's.
        #expect(closes.allSatisfy { $0 == SessionClose.Code.removedByHost }, "\(closes)")
        let counts = await f.counts()
        #expect(counts.players == 0 && counts.leaves == 1, "\(counts)")
    }

    /// H2: a removal notice in the adapter's mailbox, not yet stepped, when a keeper step calls
    /// into the adapter (a takeover's kick: `retireSessionInStep` → `endSupersededSession`, whose
    /// core queries take the mailbox first). The retire must not run inside the keeper's step.
    @Test("T6: a removal or list taken by an in-step port call retires outside the step", arguments: [false, true])
    func pendingRemovalDuringAnInStepPortCall(listed: Bool) async throws {
        let f = try await HostRemovalFixture(recording: true)
        _ = try await f.join("p1", session: "s1", client: "c1")
        let other = try await f.join("p2", session: "s2", client: "c2")
        let g2 = try #require(await f.generation("p2"), "control: no keeper entry for p2")
        // p2's removal, appended to the mailbox with its wake held: the core doesn't step it.
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p2", client: "c2", session: "s2")
        _ = hold.park.takeAll()
        let appended = TestGate()
        let g1 = try #require(await f.generation("p1"))
        let mail: AdapterMachine.Mail = listed
            ? .entriesListed([PlayerID("p1"): g1], mark: g2)
            : .entryRemoved(PlayerID("p2"), g2)
        let posting = Task { await f.adapter.postForTesting(mail, afterAppend: { await appended.arrive() }) }
        #expect(await appended.waitForArrivals(1), "control: the removal wasn't appended")
        let violations = await f.keeper.reentryViolationsForTesting
        _ = await f.counts()
        let streamBefore = await f.keeper.syncStreamCounterForTesting()
        // The takeover of p1: its kick's step calls the adapter in step.
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        appended.open()
        _ = await posting.value
        await f.takeNotices()
        #expect(await withinHangBound { await other.closed.waitForArrivals(1) }, "p2's session was never closed")
        #expect(f.keeper.failure == nil, "the land failed: \(String(describing: f.keeper.failure))")
        #expect(await f.keeper.reentryViolationsForTesting == violations, "the retire's clear re-entered the keeper inside its step")
        _ = await f.counts()
        #expect(await f.keeper.syncStreamCounterForTesting() > streamBefore, "the retire's clear wasn't recorded")
        #expect(await f.adapter.sessionsRemovedByHost == 1, "p2's session wasn't retired")
        #expect(await other.closes == [SessionClose.Code.removedByHost])
    }
}

private extension TransportAdapter {
    /// Fill both mailboxes on the shared executor. Uncredited voids queue harmless
    /// cancellation scans. No keeper job can run until the adapter has recovered.
    func recoverWithFullKeeperMailbox(_ live: LiveLandTurns, _ hold: EntryNoticeHold) throws {
        let inbox = try #require(live.mailbox)
        for _ in 0..<inbox.capacity { _ = live.post(.joinVoided) }
        try #require(!live.post(.joinVoided))
        for _ in 0..<(mailbox?.capacity ?? 0) {
            _ = post(.entryRemoved(PlayerID("filler"), Epoch(rawValue: 1)))
        }
        hold.release()
        try #require(entryNoticeSink.phase == .overflowed)
        _ = waiterCountForTesting(.backgroundIdle)
        #expect(entryNoticeSink.phase == .live)
        #expect(inbox.creditCountsForTesting.creditedQueued == 1)
    }
}

#if DEBUG
private extension TransportAdapter {
    /// A second session bound to `player` under the same entry (no join path makes one since
    /// #531's `.replaceOld`; the retirement's loop still must not end a session twice).
    func bindSecondSession(_ session: SessionID, to player: PlayerID, entry: Epoch) {
        sessionsQuery("test", .registerPlayer(session, player, ticket: .entry(entry)))
    }

    /// The retirement from host code, out of any segment: each end's query takes the mailbox.
    func retireFromHost(_ player: PlayerID, _ entry: Epoch) { retireSessions(of: player, entry: entry) }
}

/// #1711 r1 MF2: a retirement picks its sessions before its per-session queries. With the
/// removal for the same entry appended (its wake held), the loop's first query takes it, and the
/// removal's flush retires both sessions first. Each later step re-checks (player, entry) and
/// ends nothing: every session ends once, one 4018 each, and the counter moves once per session.
/// Red with the step's guard removed (a second end, a second close, the counter past 2).
@Suite("A retirement's loop re-checks its pick in each step (#1711 r1 MF2)", .timeLimit(.minutes(2)))
struct RetirementLoopRecheckTests {
    @Test("A removal stepped at the loop's first take retires both; the loop ends neither again")
    func removalAtTheFirstTake() async throws {
        let f = try await HostRemovalFixture()
        let first = try await f.join("p1", session: "s1", client: "c1")
        let generation = try #require(await f.generation("p1"), "control: no keeper entry")
        let second = await f.connect(SessionID("s2"))
        await f.adapter.bindSecondSession(SessionID("s2"), to: PlayerID("p1"), entry: generation)
        try #require(await f.adapter.membershipSessionIDs(for: PlayerID("p1")) == [SessionID("s1"), SessionID("s2")], "control: two sessions under the entry")
        let appended = TestGate()
        defer { appended.open() }
        let posting = Task { await f.adapter.postForTesting(.entryRemoved(PlayerID("p1"), generation), afterAppend: { await appended.arrive() }) }
        try #require(await appended.waitForArrivals(1), "control: the removal wasn't appended")
        await f.adapter.retireFromHost(PlayerID("p1"), generation)
        appended.open()
        _ = await posting.value
        await f.takeNotices()
        #expect(await withinHangBound { await first.closed.waitForArrivals(1) }, "s1 was never closed")
        #expect(await withinHangBound { await second.closed.waitForArrivals(1) }, "s2 was never closed")
        await f.adapter.waitForDetachedClosesForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.sessionsRemovedByHost == 2, "a session was retired other than once")
        let firstCloses = await first.closes, secondCloses = await second.closes
        #expect(firstCloses == [SessionClose.Code.removedByHost], "s1: \(firstCloses)")
        #expect(secondCloses == [SessionClose.Code.removedByHost], "s2: \(secondCloses)")
        #expect(await f.adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
    }
}
#endif
