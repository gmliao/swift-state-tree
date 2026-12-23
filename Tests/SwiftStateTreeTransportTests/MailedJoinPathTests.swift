// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` §4): a join attempt over the
// whole mail path, a real keeper behind a real adapter. Rows j1 and its refusals.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Synchronization
import Testing

@StateNodeBuilder
struct MailPathState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

struct LandsOwn: Error {}

@Payload
struct PathEvent: ServerEventPayload { let n: Int }

@Payload
struct PathAction: ActionPayload {
    typealias Response = PathResponse
}

@Payload
struct PathResponse: ResponsePayload { let ok: Bool }

/// Holds the resolvers of the lands whose row asks for it, OnLeave's or OnJoin's (`join <land>`),
/// of every session or of one (`<land> <session>`).
enum LeaveGates {
    private static let gates = Mutex<[String: TestGate]>([:])
    static func set(_ gate: TestGate, _ landID: String) { gates.withLock { $0[landID] = gate } }
    static func pass(_ landID: String) async { await gates.withLock { $0[landID] }?.arrive() }
    /// The resolver of `key` throws.
    private static let failing = Mutex<Set<String>>([])
    static func fail(_ key: String) { failing.withLock { _ = $0.insert(key) } }
    static func check(_ key: String) throws { if failing.withLock({ $0.contains(key) }) { throw LandsOwn() } }
}

@PlainData
struct PathLoaded: ResolverOutput { let ok: Bool }

struct PathJoinResolver: ContextResolver {
    typealias Output = PathLoaded
    static func resolve(ctx: ResolverContext) async throws -> PathLoaded { await LeaveGates.pass("join \(ctx.landID)"); await LeaveGates.pass("join \(ctx.landID) \(ctx.sessionID.rawValue)"); return PathLoaded(ok: true) }
}

struct PathLeaveResolver: ContextResolver {
    typealias Output = PathLoaded
    static func resolve(ctx: ResolverContext) async throws -> PathLoaded { await LeaveGates.pass("\(ctx.landID)"); await LeaveGates.pass("\(ctx.landID) \(ctx.sessionID.rawValue)"); try LeaveGates.check("\(ctx.landID) \(ctx.sessionID.rawValue)"); return PathLoaded(ok: true) }
}

struct MailPath {
    let keeper: LandKeeper<MailPathState>
    let adapter: TransportAdapter
    let transport = RecordingTransport()

    /// `floods`: the players whose OnJoin sends more events than the join may hold, so that its
    /// flip waiter fails after the admission. `leaveGate` holds OnLeave's resolver.
    let landID: String

    init(channel: MembershipChannel, refuses: (@Sendable () throws -> JoinDecision)? = nil, floods: Set<String> = [], floodOf: Int = 3, leaveGate: TestGate? = nil,
         joinGate: TestGate? = nil, resolvesJoins: Bool = false, encodingConfig: TransportEncodingConfig? = nil, onJoin: (@Sendable (LandContext) -> Void)? = nil) async {
        landID = "mail-path:\(UUID().uuidString)"
        if let leaveGate { LeaveGates.set(leaveGate, landID) }
        if let joinGate { LeaveGates.set(joinGate, "join \(landID)") }
        keeper = LandKeeper(definition: Self.land(refuses: refuses, floods: floods, floodOf: floodOf, resolvesJoins: resolvesJoins || joinGate != nil, onJoin: onJoin), initialState: MailPathState(), autoStartLoops: false, landID: landID) // keeper-entry: allow the row runs the adapter's own mail to a real keeper, which no harness call makes
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: landID, encodingConfig: encodingConfig, joinsThroughRouter: false, membershipChannel: channel) // keeper-entry: allow the row runs the adapter's own mail to a real keeper, which no harness call makes
        _ = await keeper.attachTransport(adapter)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
    }

    static func land(refuses: (@Sendable () throws -> JoinDecision)? = nil, floods: Set<String> = [], floodOf: Int = 3, resolvesJoins: Bool = false, onJoin: (@Sendable (LandContext) -> Void)? = nil) -> LandDefinition<MailPathState> {
        Land("mail-path", using: MailPathState.self) {
            ServerEvents { Register(PathEvent.self) }
            Rules {
                CanJoin { (_: MailPathState, _: PlayerSession, _: LandContext) throws -> JoinDecision in
                    try refuses?() ?? .allow
                }
                if resolvesJoins {
                    OnJoin(resolvers: PathJoinResolver.self) { (state: inout MailPathState, _: PathLoaded?, ctx: LandContext) in
                        state.log.append("join \(ctx.playerID.rawValue)")
                    }
                } else { OnJoin { (state: inout MailPathState, ctx: LandContext) in
                    state.log.append("join \(ctx.playerID.rawValue)")
                    onJoin?(ctx)
                    if floods.contains(ctx.sessionID.rawValue) {
                        for n in 0 ..< floodOf { ctx.emitEvent(PathEvent(n: n), to: .session(ctx.sessionID)) }
                    }
                } }
                OnLeave(resolvers: PathLeaveResolver.self) { (state: inout MailPathState, _: PathLoaded?, ctx: LandContext) in
                    state.log.append("leave \(ctx.playerID.rawValue)")
                }
                HandleAction(PathAction.self) { (state: inout MailPathState, _: PathAction, ctx: LandContext) in
                    state.log.append("action \(ctx.playerID.rawValue)")
                    return PathResponse(ok: true)
                }
            }
        }
    }

    func join(_ player: String, session: String, generation: UInt64? = nil) async -> String {
        do {
            let result = try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player, isVerified: true), clientID: ClientID("c-\(session)"),
                sessionID: SessionID(session), authInfo: nil, connectionGeneration: generation,
                joinResponse: testJoinResponseBuilder(landID: "mail-path"))
            return result.map { "joined \($0.playerID.rawValue) \($0.sessionID.rawValue) slot \($0.playerSlot)" } ?? "nil"
        } catch {
            return "threw \(error)"
        }
    }

    func act(session: String) async throws {
        let envelope = ActionEnvelope(typeIdentifier: "PathAction", payload: AnyCodable([String: Int]()))
        await adapter.onMessage(try JSONEncoder().encode(TransportMessage.action(requestID: "a", action: envelope)), from: SessionID(session))
    }

    /// The join's answer, or "never answered".
    func joinBounded(_ player: String, session: String, generation: UInt64? = nil) async -> String {
        guard case .finished(.success(let answer)) = await raceDeadline(.seconds(10), { await join(player, session: session, generation: generation) }) else { return "never answered" }
        return answer
    }

    var leftovers: String {
        get async {
            await adapter.sessionsRead { "attempts \($0.joinAttempts.count), joining \($0.joining.count), records \($0.attempts.records.values.flatMap { $0 }.map { $0.member ? "member" : $0.answered ? "answered" : "open" })" }
        }
    }
}

@Suite("#546 1c-2: a join over the mail path", .timeLimit(.minutes(2)))
struct MailedJoinPathTests {
    /// j1. The whole answer, the player's slot included, is the one calls mode gives. Mutant: the
    /// reply's step posts no answer; the caller waits forever.
    @Test("j1: a join is inserted, bound, flipped and answered once, as by calls")
    func joins() async throws {
        var answers: [MembershipChannel: [String]] = [:], tables: [MembershipChannel: String] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let f = await MailPath(channel: channel)
            #expect(f.adapter.membershipChannel == channel)
            let first = await f.joinBounded("p1", session: "s1"), second = await f.joinBounded("p2", session: "s2")
            #expect(first.hasPrefix("joined p1 s1 slot ") && second.hasPrefix("joined p2 s2 slot "), "\(channel): \(first), \(second)")
            answers[channel] = [first, second]
            #expect(await f.keeper.currentState().log == ["join p1", "join p2"])
            #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
            #expect(await f.leftovers == "attempts 0, joining 0, records \(channel == .mail ? ["member", "member"] : [])")
            #expect(await f.adapter.isJoined(sessionID: SessionID("s1")))
            tables[channel] = await f.adapter.joinHostTablesForTesting()
            await f.keeper.forceShutdown()
        }
        #expect(answers[.mail] == answers[.calls])
        // A direct join that flipped keeps its resolved waiter for `awaitJoined`, in both modes.
        #expect(tables[.mail] == tables[.calls], "\(tables)")
    }

    #if DEBUG
    /// The harness steps a tick only once the joins it began have arrived at the keeper. Mutant: a
    /// mailed join sets no mark; the harness never steps, and says "arrived 0".
    @Test("a mailed join arrives at the test harness, which then steps its tick", arguments: [MembershipChannel.calls, .mail])
    func arrivesAtTheHarness(channel: MembershipChannel) async throws {
        let land = Land("mail-tick", using: MailPathState.self) {
            Rules { OnJoin { (state: inout MailPathState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue)") } }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let harness = try await MembershipChannel.$testDefault.withValue(channel) {
            try await AdapterTestHarness(land, initialState: MailPathState())
        }
        #expect(harness.adapter.membershipChannel == channel)
        let joined = try await harness.join("p1", session: "s1")
        #expect(joined?.playerID == PlayerID("p1"))
        #expect(await harness.land.keeper.currentState().log == ["join p1"])
    }
    #endif

    @Test("a refused join is answered once and leaves nothing", arguments: [MembershipChannel.calls, .mail])
    func refused(channel: MembershipChannel) async throws {
        let refusals: [(@Sendable () throws -> JoinDecision, String)] = [
            ({ .deny(reason: "full") }, "nil"),
            ({ throw JoinError.banned }, "threw banned"),
            ({ throw LandsOwn() }, "threw LandsOwn()"),
        ]
        for (refusal, answer) in refusals {
            let f = await MailPath(channel: channel, refuses: refusal)
            #expect(await f.joinBounded("p1", session: "s1") == answer)
            #expect(await f.leftovers == "attempts 0, joining 0, records []")
            #expect(await f.adapter.joinHostTablesForTesting() == "")
            #expect(await f.keeper.currentState().log == [])
            await f.keeper.forceShutdown()
        }
    }

    /// Cell 4a: admitted in the keeper's step, then failed by its own OnJoin's events, before its
    /// answer. The entry leaves by the end this step posts, the answer waits for it, and the
    /// session, joined to nothing meanwhile and after, can join again. Mutants: the admission isn't
    /// undone (the session stays bound, and the keeper's notice closes its connection); the answer
    /// doesn't wait for the leave.
    @Test("4a: a join that fails after its admission leaves once, is told why after the leave, and may join again", arguments: [MembershipChannel.calls, .mail])
    func failsAfterTheAdmission(channel: MembershipChannel) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = await MailPath(channel: channel, floods: ["s1"], leaveGate: gate)
        let answer = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        if channel == .mail {
            // The window: the session is joined to nothing, its frame reaches no handler, and its
            // caller has no answer yet.
            #expect(await !f.adapter.isJoined(sessionID: SessionID("s1")))
            #expect(await f.leftovers == "attempts 0, joining 0, records [\"open\"]")
        }
        try await f.act(session: "s1")
        #expect(await f.keeper.currentState().log == ["join p1"])
        gate.open()
        #expect(await answer.value == "threw eventOverflow")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        try await f.act(session: "s1")
        #expect(await f.keeper.currentState().log == ["join p1", "leave p1"])
        #expect(await f.adapter.sessionsRemovedByHost == 0, "the keeper's notice of the entry closed the connection")
        if channel == .mail {
            #expect(await f.leftovers == "attempts 0, joining 0, records []")
            #expect(await f.adapter.joinHostTablesForTesting() == "")
            await f.adapter.setHeldEventsLimitForTesting(count: 10, bytes: 1 << 20)
            #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined p1 s1"))
        }
        await f.keeper.forceShutdown()
    }

    /// With events merged into the state frame, a failed join's targeted events are in two places:
    /// held for its flip, and still pending. Both are dropped with it, and counted. Through a join's
    /// own overflow every event is held or dropped by then; `pendingEventsAreCounted` has a pending one.
    @Test("4a: the events a failed join drops are counted as by calls, held and pending", arguments: [
        TransportEncodingConfig.json, TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack),
    ])
    func droppedEventsAreCounted(encoding: TransportEncodingConfig) async throws {
        var dropped: [MembershipChannel: Int] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let f = await MailPath(channel: channel, floods: ["s1"], floodOf: 6, encodingConfig: encoding)
            #expect(await f.joinBounded("p1", session: "s1") == "threw eventOverflow")
            #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
            dropped[channel] = await f.adapter.eventsDroppedForJoiningSessions
            await f.keeper.forceShutdown()
        }
        #expect(dropped[.mail] == dropped[.calls])
        #expect(dropped[.mail] == 6, "\(dropped)")
    }

    /// The hand-off of an undone admission with an event still pending for its session. Driven by hand:
    /// the overflow that fails a join takes every pending event with it, so no path leaves one here.
    /// Mutant: the undo counts the held ones only.
    @Test("an undone admission counts the events still pending for it")
    func pendingEventsAreCounted() async throws {
        let f = await MailPath(channel: .mail, encodingConfig: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack))
        await f.adapter.setJoinFlipHeldForTesting(true)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        await f.adapter.sendEvent(AnyServerEvent(PathEvent(n: 1)), to: .session(SessionID("s1")))
        let before = await f.adapter.eventsDroppedForJoiningSessions
        let facts = await f.adapter.sessionsRead { $0.membershipFacts(SessionID("s1")) }
        await f.adapter.runOwed([.attempts(AttemptCommands(), undone: UndoneAdmission(session: SessionID("s1"), startKey: 1, undo: .unbind, facts: facts, inboundDropped: 0))])
        #expect(await f.adapter.eventsDroppedForJoiningSessions == before + 1)
        await f.keeper.forceShutdown()
    }

    /// Cell 2: the session is superseded between its admission and its answer, here from its own
    /// OnJoin, in the keeper's step, by the call the keeper makes for a kick. The binding is gone
    /// before the reply; the answer is the supersede, and nothing of the join is left, in the host's
    /// tables either. Mutant: the hand-off leaves the failed flip waiter.
    @Test("cell 2: a join superseded before its answer is told so and leaves nothing", arguments: [MembershipChannel.calls, .mail])
    func supersededBeforeTheAnswer(channel: MembershipChannel) async throws {
        let adapterBox = Mutex<TransportAdapter?>(nil)
        let f = await MailPath(channel: channel, onJoin: { ctx in
            guard let adapter = adapterBox.withLock({ $0 }) else { return }
            // The land's first entry; another generation would retire nothing, and the join succeed.
            _ = adapter.retireSessionInStep(playerID: ctx.playerID, sessionID: ctx.sessionID, entryGeneration: Epoch(rawValue: 1),
                                            joiningSessionID: SessionID("newer"), recordsSyncStream: false)
        })
        adapterBox.withLock { $0 = f.adapter }
        #expect(await f.joinBounded("p1", session: "s1") == "threw superseded")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.joinHostTablesForTesting() == "")
        #expect(await f.keeper.currentState().log == ["join p1", "leave p1"])
        adapterBox.withLock { $0 = nil }
        await f.keeper.forceShutdown()
    }

    /// The adapter's land ends, for good or abandoned (its keeper hangs), or fails, before its
    /// teardown, while the keeper still has the join. The caller is answered at once, and the
    /// keeper's late reply finds nothing and changes only its counter. Mutants: the abandoned form
    /// answers nobody; the failure leaves the attempts to the teardown; the record stays.
    @Test("D2: a join in flight when the land ends or fails is answered once, and leaves nothing", arguments: LandEnding.allCases)
    func landEndsWithAJoinInFlight(ending: LandEnding) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = await MailPath(channel: .mail, joinGate: gate)
        let answer = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        await ending.end(f.adapter)
        #expect(await answer.value == "threw landShuttingDown")
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.joinHostTablesForTesting() == "")
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        // An answered entry takes the mailbox, the late reply with it.
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await f.adapter.sessionsRead { $0.attempts.counts.lateReplies } == 1)
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.joinHostTablesForTesting() == "")
        #expect(await !f.adapter.isJoined(sessionID: SessionID("s1")), "a late insert was admitted on an ended land")
        // The keeper may have let the late join in: its shutdown leaves no player, and nothing was sent.
        await f.keeper.forceShutdown()
        #expect(await f.keeper.playerCount() == 0)
        await f.adapter.waitForOutboundIdleForTesting()
        let sent = await f.transport.recordedMessages()
        #expect(sent.isEmpty, "\(sent.count) frames")
    }

    #if DEBUG
    /// The join is admitted, and its reply waits in the adapter's mailbox when the land ends. The
    /// teardown's entry takes the mailbox first, the failure's too, so the reply steps before the land's end: a flipped
    /// join is answered its success. One whose waiter failed is undone and waits for its end's
    /// reply; a land that didn't fail gives it the answer that was decided, a failed one its own. Neither leaves its admission behind.
    @Test("a join whose reply waits in the mailbox when the land ends is answered once and leaves nothing", arguments: LandEnding.allCases, [true, false])
    func replyWaitsAtTheLandsEnd(ending: LandEnding, flips: Bool) async throws {
        let wake = TestGate()
        defer { wake.open() }
        let f = await MailPath(channel: .mail, floods: flips ? [] : ["s1"])
        await f.adapter.holdMailboxWakes(wake)
        let answer = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await wake.waitForArrivals(1))
        #expect(await f.leftovers == "attempts 1, joining \(flips ? 0 : 1), records [\"open\"]", "control: the reply has stepped")
        await ending.end(f.adapter)
        wake.open()
        #expect(await answer.value.hasPrefix(flips ? "joined p1 s1" : ending == .failure ? "threw landShuttingDown" : "threw eventOverflow"))
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        // A flipped join's resolved waiter stays for `awaitJoined`, as by calls (j1).
        #expect(await f.adapter.joinHostTablesForTesting() == (flips ? "waiters 1" : ""))
        await f.keeper.forceShutdown()
        // The keeper's side: the join's entry went with its land, however the adapter's end came.
        #expect(await f.keeper.playerCount() == 0)
        #expect(await f.keeper.entrySession(for: PlayerID("p1")) == nil)
    }
    #endif

    /// The hand-off of a join the land's end answered before its flip: its waiter goes, told why;
    /// another admission's waiter stays. Driven by hand: the keeper replies in the segment that
    /// admits, so no entry of the adapter meets such a join.
    @Test("the land's end fails the waiter of an admitted join that hasn't flipped, by its ticket", arguments: [true, false])
    func landsEndFailsAnUnflippedWaiter(own: Bool) async throws {
        let f = await MailPath(channel: .mail)
        await f.adapter.setJoinFlipHeldForTesting(true)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined p1 s1"))
        #expect(await f.joinBounded("p2", session: "s2").hasPrefix("joined p2 s2"))
        let ticket = try #require(await f.adapter.sessionTicketForTesting(SessionID(own ? "s1" : "s2")))
        await f.adapter.runOwed([.attempts(AttemptCommands(failedFlips: [FailedFlip(session: SessionID("s1"), ticket: ticket)]), undone: nil)])
        #expect(await f.adapter.joinHostTablesForTesting() == "waiters \(own ? 1 : 2), joining 2")
        await f.keeper.forceShutdown()
    }

    /// The keeper's notice that the entry went is lost, the end's reply settles the record, and only
    /// then does the listing find the entry gone. Nothing is bound to it, so nothing is closed: not
    /// the session, nor the one it joined again as. Mutant: the undo leaves the session bound.
    @Test("4a: a lost notice, listed after the end's reply, closes no connection", arguments: [false, true])
    func listingAfterTheReply(joinsAgain: Bool) async throws {
        let f = await MailPath(channel: .mail, floods: ["s1"])
        let hold = f.adapter.holdEntryNoticesForTesting()
        #expect(await f.joinBounded("p1", session: "s1") == "threw eventOverflow")
        #expect(await f.leftovers == "attempts 0, joining 0, records []", "control: the end's reply hasn't settled the record")
        #expect(hold.parked.count == 1, "control: the notice wasn't parked: \(hold.parked)")
        if joinsAgain {
            await f.adapter.setHeldEventsLimitForTesting(count: 10, bytes: 1 << 20)
            #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined p1 s1"))
        }
        let refused = await f.adapter.fillThenRelease(hold)
        #expect(refused.after == refused.before + 1, "control: the notice wasn't refused")
        // An answered entry takes the mailbox: the sink recovers, and the listing comes back.
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(f.adapter.entryNoticeSink.phase == .live, "control: the sink didn't recover")
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(await f.adapter.isJoined(sessionID: SessionID("s1")) == joinsAgain)
        await f.keeper.forceShutdown()
    }

    /// The player comes back on another session while the entry of its failed join is still leaving. The
    /// first end's reply finds the player's new session on its way, and keeps the player's state. Mutant:
    /// the clear at that reply doesn't ask for another session of the player.
    @Test("4a: a player whose join failed joins on a new session while the old entry leaves: joined after it, its slot kept")
    func joinsOnANewSessionDuringTheLeave() async throws {
        let f = await MailPath(channel: .mail, floods: ["s1"])
        let gate = f.hold(leaveOf: "s1"), port = AdapterTestPort(adapter: f.adapter), player = PlayerID("p1")
        defer { gate.open() }
        let first = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1), "the failed join's entry never left")
        let posted = await port.attemptRequestsMade
        let second = Task { await f.joinBounded("p1", session: "s2") }
        try #require(await pollUntil { await port.attemptRequestsMade == posted + 1 }, "the second join was never posted") // wall-clock: the count has no event to wait on
        gate.open()
        #expect(await first.value == "threw eventOverflow")
        let joined = await second.value
        #expect(joined.hasPrefix("joined p1 s2 slot "))
        #expect(await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle().isSettled)
        #expect(await f.leftovers == "attempts 0, joining 0, records [\"member\"]", "control: the first end's reply hasn't stepped")
        #expect(await f.log == ["join p1", "leave p1", "join p1"])
        #expect(await f.keeper.entrySession(for: player)?.sessionID == SessionID("s2"))
        #expect(await f.adapter.membershipSessionIDs(for: player) == [SessionID("s2")])
        let slot = await f.adapter.getPlayerSlot(for: player)
        #expect(joined == "joined p1 s2 slot \(slot.map { "\($0)" } ?? "none")", "the first end's reply cleared the player")
        await f.keeper.forceShutdown()
    }

    /// Through the router, whose phase is still `joining` until the adapter answers. The wire is the
    /// same in both modes.
    /// S4 of the 1c-3 grouping: a join whose commit didn't flip it asks for its sync turn, and that
    /// request passes `.joinSyncRequested` on either path, so a row's hold there serves both. The
    /// owed-idle wait counts the request's task while it is held (the differential harness's
    /// `sync()` relies on it, Review). Mutant: drop the mail path's hold line; the gate never
    /// sees the mailed join.
    @Test("S4: a join's sync request passes .joinSyncRequested and keeps the owed-idle wait open, on either path", arguments: [MembershipChannel.calls, .mail])
    func joinSyncRequestedOnEitherPath(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        let requested = TestGate()
        defer { requested.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinSyncRequested) { await requested.arrive() }.hook)
        // Held, the flip doesn't happen in the commit's step, so the join asks for its sync turn.
        await f.adapter.setJoinFlipHeldForTesting(true)
        let join = Task { await f.join("p1", session: "s1") }
        #expect(await requested.waitForArrivals(1, within: testHangBound), "the join's sync request didn't pass .joinSyncRequested")
        #expect(await f.adapter.joinAnswerOwedInFlight == 1, "the owed-idle wait doesn't count the held request")
        await f.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
        requested.open()
        #expect(await withinHangBound { await f.adapter.waitForJoinAnswerOwedIdleForTesting() }, "the request's task never ended")
        #expect(await join.value.hasPrefix("joined p1 s1"))
        await f.keeper.forceShutdown()
    }

    /// S5/S6 of the 1c-3 grouping: a hold at `.joinAnswerStep` holds the join's answer on either
    /// path, under one name. By mail it is the reply's wake: the reply waits in the adapter's
    /// mailbox, untaken, until the hold opens. Mutant: don't install the wake holds; by mail the
    /// gate never sees the answer and the join is answered at once.
    /// The mail case needs the reply-wake hook, which only a DEBUG build has
    /// (`installJoinReplyWakeHolds`); a release build runs the calls case alone.
    static let answerHoldChannels: [MembershipChannel] = {
        #if DEBUG
        [.calls, .mail]
        #else
        [.calls]
        #endif
    }()

    @Test("S5/S6: a hold at .joinAnswerStep holds the join's answer until it opens, on either path", arguments: answerHoldChannels)
    func joinAnswerStepOnEitherPath(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        let outcome = TestGate(), step = TestGate()
        defer { outcome.open(); step.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcome) { await outcome.arrive() }
            .on(.joinAnswerStep) { await step.arrive() }.hook)
        let answered = EventLog()
        let join = Task {
            let answer = await f.join("p1", session: "s1")
            answered.append("answered")
            return answer
        }
        #expect(await outcome.waitForArrivals(1, within: testHangBound), "the answer didn't pass .keeperJoinOutcome")
        outcome.open()
        #expect(await step.waitForArrivals(1, within: testHangBound), "the answer didn't pass .joinAnswerStep")
        if channel == .mail {
            let waiting = f.adapter.mailbox?.queuedCountForTesting { if case .attemptReplied(_, .join) = $0 { true } else { false } }
            #expect(waiting == 1, "the reply isn't waiting in the mailbox while the hold is closed")
        }
        #expect(answered.events.isEmpty, "the caller was answered while the hold was closed")
        step.open()
        #expect(await join.value.hasPrefix("joined p1 s1"))
        await f.keeper.forceShutdown()
    }

    /// Review on 200d3b1cd: an entry that comes while the reply's wake is held takes the reply
    /// first, and then the wake passes no later answer hold: none may report an answer in hand
    /// that was taken. Mutant: read the replies once, at the wake's start; `.joinAnswerStep`
    /// then sees an arrival.
    #if DEBUG
    // The reply-wake hook is DEBUG-only (`installJoinReplyWakeHolds`).
    @Test("S5/S6, by mail: an entry during the held wake takes the reply, and no later answer hold is passed")
    func anEntryTakesTheHeldReply() async throws {
        let f = await MailPath(channel: .mail)
        let first = TestGate(), step = EventLog(), ended = EventLog()
        defer { first.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcomeBeforeReturn) { await first.arrive() }
            .on(.joinAnswerStep) { step.append("step") }
            .on(.joinReplyWakeEnded) { ended.append("ended") }.hook)
        let join = Task { await f.join("p1", session: "s1") }
        #expect(await first.waitForArrivals(1, within: testHangBound), "the reply's wake didn't hold")
        // An entry on the adapter: it takes the waiting reply before its own work.
        await f.adapter.onConnect(sessionID: SessionID("s2"), clientID: ClientID("c2"))
        #expect(await join.value.hasPrefix("joined p1 s1"), "the entry didn't take the reply")
        let waiting = f.adapter.mailbox?.queuedCountForTesting { if case .attemptReplied(_, .join) = $0 { true } else { false } }
        #expect(waiting == 0)
        first.open()
        #expect(await ended.waitFor("ended"), "the held wake never ended")
        #expect(step.events.isEmpty, "the wake passed .joinAnswerStep for a reply the entry had taken: \(step.events)")
        await f.keeper.forceShutdown()
    }
    #endif

    @Test("4a, routed: a second join sent before the answer is refused, and the first gets its one answer")
    func routedSecondJoinInTheWindow() async throws {
        var wires: [MembershipChannel: String] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let gate = TestGate()
            defer { gate.open() }
            let harness = try await MembershipChannel.$testDefault.withValue(channel) {
                try await RoutedLandHarness<MailPathState>(landType: "mail-path", definition: { _ in MailPath.land(floods: ["s1"]) }, initialState: { _ in MailPathState() })
            }
            let instance = "routed-\(channel)-\(UUID().uuidString)"
            LeaveGates.set(gate, "\(LandID(landType: "mail-path", instanceId: instance))")
            let container = try await harness.land(instance: instance)
            #expect(container.transportAdapter.membershipChannel == channel)
            await container.transportAdapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
            let connection = RecordingConnection()
            await harness.connect("s1", connection: connection)
            let first = try await harness.begin(join: "p1", session: "s1", instance: instance, requestID: "first", connect: false)
            try #require(await gate.waitForArrivals(1))
            let second = try await harness.begin(join: "p1", session: "s1", instance: instance, requestID: "second", connect: false)
            #expect(await withinHangBound { await second.value })
            gate.open()
            #expect(await withinHangBound { await first.value }, "\(channel): the first join was never answered")
            #expect(await connection.waitUntilClosed(), "\(channel): the session wasn't closed")
            #expect(await container.keeper.testPort.settle(within: .seconds(10)) == .settled)
            wires[channel] = "\(await connection.errorCodes) close \(await connection.closeCode.map { "\($0)" } ?? "-") log \(await container.keeper.currentState().log)"
            #expect(await container.transportAdapter.joinHostTablesForTesting() == "")
            #expect(await container.transportAdapter.sessionsRead { $0.attempts.records.isEmpty && $0.joinAttempts.isEmpty && $0.joining.isEmpty })
            await container.keeper.forceShutdown()
        }
        #expect(wires[.mail] == wires[.calls])
        #expect(wires[.mail]?.contains(ErrorCode.joinEventOverflow.rawValue) == true, "\(wires)")
    }

    /// The join overflowed and its answer is decided; the entry's OnLeave is held, so the answer waits
    /// for the leave. Then a host abandons the land: the decided answer. Or the land fails: 4016 alone.
    /// By calls that answer waits for a leave which the failed land ends only after its closes, so the
    /// close comes first; by mail the land's end answers at once, here before the failure's own close.
    /// Mutant: the land's end answers "retry", and nobody closes the connection.
    @Test("4a, routed: an overflow decided before the land ends: its error and its close; a failed land's 4016", arguments: [MembershipChannel.calls, .mail], [false, true])
    func decidedOverflowSurvivesTheLandsEnd(channel: MembershipChannel, fails: Bool) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let harness = try await MembershipChannel.$testDefault.withValue(channel) {
            try await RoutedLandHarness<MailPathState>(landType: "mail-path", definition: { _ in MailPath.land(floods: ["s1"]) }, initialState: { _ in MailPathState() })
        }
        let instance = "overflow-\(channel)-\(UUID().uuidString)"
        LeaveGates.set(gate, "\(LandID(landType: "mail-path", instanceId: instance))")
        let container = try await harness.land(instance: instance)
        #expect(container.transportAdapter.membershipChannel == channel)
        await container.transportAdapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let client = ClientEventLog()
        await harness.connect("s1", connection: client)
        let join = try await harness.begin(join: "p1", session: "s1", instance: instance, connect: false)
        try #require(await gate.waitForArrivals(1), "the refused join's entry never left")
        let before = await client.events
        #expect(before == [], "control: the join was answered before its leave ended")
        let close = TestGate()
        defer { close.open() }
        if fails {
            await container.transportAdapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
            await container.keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
            try #require(await close.waitForArrivals(1), "the land never failed")
            if channel == .mail {
                #expect(await withinHangBound { await join.value }, "the land's end didn't answer the join")
                #expect(await client.waitUntilClosed(), "the router made no close")
                let received = await client.events
                #expect(received == ["close 4016"])
            }
            close.open()
        } else {
            await container.transportAdapter.endSessionTicketsForTeardown(permanent: false)
        }
        gate.open()
        #expect(await withinHangBound { await join.value }, "the join was never answered")
        #expect(await client.waitUntilClosed(), "never closed")
        await container.transportAdapter.waitForOutboundIdleForTesting()
        let events = await client.events
        #expect(events == (fails ? ["close 4016"] : ["\(ErrorCode.joinEventOverflow.rawValue): Too many events were held for the joining session", "close 1000"]))
        #expect(await container.transportAdapter.joinHostTablesForTesting() == "")
        await container.keeper.forceShutdown()
    }
}

/// How the adapter learns that its land ends.
enum LandEnding: CaseIterable, Sendable {
    case permanent, abandoned, failure

    func end(_ adapter: TransportAdapter) async {
        switch self {
        case .permanent: await adapter.endSessionTicketsForTeardown(permanent: true)
        case .abandoned: await adapter.endSessionTicketsForTeardown(permanent: false)
        case .failure:
            await adapter.landDidFail(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        }
    }
}

extension TransportAdapter {
    #if DEBUG
    /// Mail posted from now on waits in the mailbox until an entry takes it, or `gate` opens.
    func holdMailboxWakes(_ gate: TestGate) { core.hooks.onEdgeWakeHoldForTesting = { { await gate.arrive() } } }
    #endif
    /// Fills this adapter's mailbox past its sink, then releases the parked notices into it, in one
    /// segment: the mailbox refuses them.
    func fillThenRelease(_ hold: EntryNoticeHold) -> (before: Int, after: Int) {
        var posted = 0
        while post(.entryRemoved(PlayerID("junk-\(posted)"), Epoch(rawValue: 1))), posted < 1 << 16 { posted += 1 }
        let before = entryNoticeSink.refusedDeliveries
        hold.release()
        return (before, entryNoticeSink.refusedDeliveries)
    }
}
