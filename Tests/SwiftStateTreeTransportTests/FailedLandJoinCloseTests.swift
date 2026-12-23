// #1775: what a client is told whose join the land's end meets. The land FAILED after the join was
// admitted, and the join hasn't flipped: one close, 4016, and no frame. Every other join keeps its
// answer. Through the router, on a land with no host, by calls and by mail; the hosted order is in
// `FailedJoinResponseCloseTests` (NIO).

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Testing

private let retry = "\(ErrorCode.joinDenied.rawValue): Land is shutting down, retry the join"

private extension ClientEventLog {
    /// Expects the whole list to be `expected`. The list is read first, so a failure prints it: an
    /// `#expect` with the await inside shows "<not evaluated>".
    nonisolated func expectEvents(
        _ expected: [String], _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let received = await events
        #expect(received == expected, comment, sourceLocation: sourceLocation)
    }
}

@Suite("#1775: a join that a failed land had admitted is closed with 4016, and hears nothing else", .timeLimit(.minutes(2)))
struct FailedLandJoinCloseTests {
    private struct Fixture {
        let harness: RoutedLandHarness<MailPathState>
        let container: LandContainer<MailPathState>
        let landID: LandID
        let client = ClientEventLog()
        var adapter: TransportAdapter { container.transportAdapter }

        /// `resolves`: OnJoin has a resolver, which `LeaveGates` can hold.
        init(_ channel: MembershipChannel, resolves: Bool = false) async throws {
            landID = LandID(landType: "failed-land", instanceId: "\(channel)-\(UUID().uuidString)")
            harness = try await MembershipChannel.$testDefault.withValue(channel) {
                try await RoutedLandHarness<MailPathState>(landType: "failed-land", definition: { _ in Self.land(resolves: resolves) },
                                                           initialState: { _ in MailPathState() })
            }
            container = try await harness.land(instance: landID.instanceId)
            #expect(container.transportAdapter.membershipChannel == channel)
            await harness.connect("s1", connection: client)
        }

        static func land(resolves: Bool) -> LandDefinition<MailPathState> {
            Land("failed-land", using: MailPathState.self) {
                AccessControl { UnverifiedTakeover() }
                Rules {
                    if resolves {
                        OnJoin(resolvers: PathJoinResolver.self) { (state: inout MailPathState, _: PathLoaded?, ctx: LandContext) in
                            state.log.append("join \(ctx.playerID.rawValue)")
                        }
                    } else {
                        OnJoin { (state: inout MailPathState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue)") }
                    }
                }
            }
        }

        func join(_ session: String = "s1", _ player: String = "p1") async throws -> Task<Void, Never> {
            try await harness.begin(join: player, session: session, instance: landID.instanceId, connect: false)
        }

        func fail() async {
            await container.keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        }

        /// The land has ended, and nothing more goes out.
        func ended() async {
            #expect(await withinHangBound { await container.keeper.waitUntilDrained() }, "the land never drained")
            await adapter.waitForOutboundIdleForTesting()
        }
    }

    /// How a land fails with the join it was admitting.
    enum OwnFailure: CaseIterable, Sendable {
        /// The JoinResponse can't be encoded (C1).
        case joinResponse
        /// The player's first state can't be encoded (C6).
        case firstState
    }

    /// The failure's own close is held until the router has answered: today's other order. By calls
    /// the client then hears JOIN_DENIED `landClosed` before the close (`firstState`), or nothing and
    /// no close at all when its host lists sessions (`joinResponse`, hosted). Mutants: the router
    /// doesn't close; the land's failure isn't asked where the keeper's join threw.
    @Test("the router answers before the failure's own close: one 4016, no frame", arguments: OwnFailure.allCases, [MembershipChannel.calls, .mail])
    func ownFailure(failure: OwnFailure, channel: MembershipChannel) async throws {
        struct EncodeFailed: Error {}
        let f = try await Fixture(channel)
        let close = TestGate()
        defer { close.open() }
        await f.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
        switch failure {
        case .joinResponse: await f.harness.failJoinResponses(EncodeFailed())
        case .firstState: await f.adapter.setSyncEncodeFaultForTesting { $0 == PlayerID("p1") }
        }
        let call = try await f.join()
        try #require(await close.waitForArrivals(1), "the land never failed")
        // The handler, and the flip's end if that brings the answer: a task of its own.
        _ = try await f.harness.reply(of: call, session: "s1")
        // Before the failure's own close, which could hide a router that made none.
        #expect(await f.client.waitUntilClosed(), "the router made no close")
        await f.client.expectEvents(["close 4016"])
        close.open()
        await f.ended()
        await f.client.expectEvents(["close 4016"])
        #expect(await f.adapter.joinHostTablesForTesting() == "")
        #expect(f.container.keeper.failure != nil)
    }

    /// The join was answered, and waits for its flip, when the land fails for another reason. Only the
    /// land's teardown ends that flip. A failed land's own teardown comes after its closes, so there
    /// the client hears the close alone, before the change too. A host that abandons the land
    /// (`NIOLandServer`) runs it first, `abandoned`: the failure's close is held until the router has
    /// answered the flip's end. Mutant: the failed flip isn't marked; `abandoned` hears "retry" first.
    @Test("admitted and waiting for its flip when the land fails: one 4016, no frame", arguments: [true, false], [MembershipChannel.calls, .mail])
    func failsBeforeTheFlip(abandoned: Bool, channel: MembershipChannel) async throws {
        let f = try await Fixture(channel)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let call = try await f.join()
        try #require(await withinHangBound { await call.value })
        await f.client.expectEvents([], "control: the join flipped")
        let close = TestGate()
        defer { close.open() }
        await f.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
        await f.fail()
        try #require(await close.waitForArrivals(1), "the land never failed")
        if abandoned {
            await f.adapter.endSessionTicketsForTeardown(permanent: false)
            _ = try await f.harness.reply(of: call, session: "s1")
            #expect(await f.client.waitUntilClosed(), "the router made no close")
            await f.client.expectEvents(["close 4016"])
        }
        close.open()
        #expect(await f.client.waitUntilClosed(), "never closed")
        await f.ended()
        await f.client.expectEvents(["close 4016"])
        // Abandoned: the router unbound the session, so its disconnect doesn't reach the adapter, and the
        // joining record goes with the adapter. Production abandons a land only at a host shutdown's
        // deadline, right before the transports stop. Nobody waits for anything in either form.
        let tables = await f.adapter.joinHostTablesForTesting()
        #expect(tables == "" || (abandoned && tables == "joining 1"))
    }

    /// What ends the flip of an answered join, other than its land.
    enum WaiterEnd: CaseIterable, Sendable {
        case timeout, inboundOverflow

        var answer: [String] {
            switch self {
            case .timeout: ["\(ErrorCode.joinDenied.rawValue): \(JoinTimeoutPhase.flip.message)", "close 1000"]
            case .inboundOverflow: ["\(ErrorCode.joinInboundOverflow.rawValue): Too many frames were sent before the join completed", "close 1000"]
            }
        }
    }

    /// The land failed: its gate is closed, in the failing segment, and its notice is still on the way
    /// (`landFirst`). Then the join's flip times out, or its client sends too much. The land's failure is
    /// the answer. The other order is the control: the router has its answer already. Mutant: only a
    /// waiter the teardown ends reads the gate; the client gets that error and close 1000.
    @Test("a flip that times out or overflows after the land failed: one 4016; before it: its own answer",
          arguments: WaiterEnd.allCases.flatMap { [($0, true), ($0, false)] }, [MembershipChannel.calls, .mail])
    func waiterEndsAroundTheFailure(order: (end: WaiterEnd, landFirst: Bool), channel: MembershipChannel) async throws {
        let (end, landFirst) = order
        let f = try await Fixture(channel)
        let close = TestGate()
        defer { close.open() }
        await f.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
        await f.adapter.setJoinFlipHeldForTesting(true)
        await f.adapter.setDeferredInboundLimitForTesting(count: 1, bytes: 1 << 20)
        let call = try await f.join()
        try #require(await withinHangBound { await call.value })
        await f.client.expectEvents([], "control: the join flipped")
        let failure = LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase))
        if landFirst { f.adapter.closeOutputs(for: failure) }
        switch end {
        case .timeout:
            let fire = try #require(await f.adapter.flipTimeoutForTesting(SessionID("s1")), "control: no waiter")
            #expect(await withinHangBound { await fire() })
        case .inboundOverflow:
            // Real frames: the router drops one it can't decode, and the adapter counts none.
            let action = try JSONEncoder().encode(TransportMessage.action(
                requestID: "a", action: ActionEnvelope(typeIdentifier: "PathAction", payload: AnyCodable([String: Int]()))))
            for _ in 0 ..< 2 { try await f.harness.send(action, from: "s1") }
            let failures = await f.adapter.inTurnJoinFailures
            #expect(failures == [.inboundOverflow: 1], "control: the join didn't overflow")
        }
        _ = try await f.harness.reply(of: call, session: "s1")
        #expect(await f.client.waitUntilClosed(), "never closed")
        let expected = landFirst ? ["close 4016"] : end.answer
        await f.client.expectEvents(expected)
        await f.container.keeper.failLandForTesting(failure)
        try #require(await close.waitForArrivals(1), "the land never failed")
        close.open()
        await f.ended()
        await f.client.expectEvents(expected, "the failure's own close added something")
    }

    /// The join was answered, its flip held, when a final frame closed the session; the writer still has
    /// that frame. Then the land fails and is abandoned, which ends the flip. Mutant: the session's ended
    /// mark isn't read where the teardown fails the flip; the router's 4016 comes before the frame.
    @Test("closed by a final frame before the flip, then the failed land is abandoned: the frame and its close, no 4016",
          arguments: [MembershipChannel.calls, .mail])
    func closedBeforeTheFlip(channel: MembershipChannel) async throws {
        let f = try await Fixture(channel)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let call = try await f.join()
        try #require(await withinHangBound { await call.value })
        await f.client.expectEvents([], "control: the join flipped")
        let writer = TestGate(), close = TestGate()
        defer { writer.open(); close.open() }
        AdapterTestPort.holdWriter(await f.adapter.outboundWriter) { await writer.arrive() }
        try #require(await writer.waitForArrivals(1))
        await f.adapter.sendFinalFrameAndClose(Data("last".utf8), kind: .text, to: SessionID("s1"))
        await f.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
        await f.fail()
        try #require(await close.waitForArrivals(1), "the land never failed")
        await f.adapter.endSessionTicketsForTeardown(permanent: false)
        _ = try await f.harness.reply(of: call, session: "s1")
        await f.client.expectEvents([], "a close overtook the frame in the writer")
        writer.open()
        #expect(await f.client.waitUntilClosed(), "never closed")
        close.open()
        await f.ended()
        await f.client.expectEvents(["state", "close 1000"])
    }

    /// Not admitted yet: it isn't this land's session, and may join the next one. Mutant: the mark is
    /// set for every join in flight.
    @Test("still in OnJoin's resolver when the land fails: told to retry, not closed", arguments: [MembershipChannel.calls, .mail])
    func notAdmitted(channel: MembershipChannel) async throws {
        let f = try await Fixture(channel, resolves: true)
        let gate = TestGate()
        defer { gate.open() }
        LeaveGates.set(gate, "join \(f.landID)")
        let call = try await f.join()
        try #require(await gate.waitForArrivals(1))
        await f.fail()
        #expect(await withinHangBound { await call.value }, "the router never answered")
        gate.open()
        await f.ended()
        await f.client.expectEvents([retry])
        #expect(await f.adapter.joinHostTablesForTesting() == "")
    }

    /// The land ends normally, for good or abandoned. Mutant: the land's end isn't told whether it
    /// failed.
    @Test("admitted and waiting for its flip when the land ends without failing: told to retry, not closed",
          arguments: [true, false], [MembershipChannel.calls, .mail])
    func endsNormally(permanent: Bool, channel: MembershipChannel) async throws {
        let f = try await Fixture(channel)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let call = try await f.join()
        try #require(await withinHangBound { await call.value })
        if permanent { await f.container.keeper.forceShutdown() } else { await f.adapter.endSessionTicketsForTeardown(permanent: false) }
        _ = try await f.harness.reply(of: call, session: "s1")
        await f.adapter.waitForOutboundIdleForTesting()
        await f.client.expectEvents([retry])
        if !permanent { await f.container.keeper.forceShutdown() }
    }

    /// The takeover's 4017 was made first. The newer session's flip ends at the land's teardown, after
    /// the failure's closes, so its one close needs no hold (`failsBeforeTheFlip`). Mutant: the failure's close replaces it.
    @Test("superseded before its flip, then the land fails: its 4017 stands", arguments: [MembershipChannel.calls, .mail])
    func supersededFirst(channel: MembershipChannel) async throws {
        let f = try await Fixture(channel)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let call = try await f.join()
        try #require(await withinHangBound { await call.value })
        let newer = ClientEventLog()
        await f.harness.connect("s2", connection: newer)
        let second = try await f.join("s2")
        #expect(await f.client.waitUntilClosed(), "never superseded")
        try #require(await withinHangBound { await second.value })
        await f.fail()
        #expect(await newer.waitUntilClosed(), "the newer session was never closed")
        await f.ended()
        let older = await f.client.events
        #expect(older.filter { $0.hasPrefix("close") } == ["close 4017"], "\(older)")
        await newer.expectEvents(["close 4016"])
    }

    /// Who took the session before the router acted on the join's answer.
    enum Taker: CaseIterable, Sendable { case landStop, hostShutdown }

    /// The answer carries the owed 4016, and the router holds it when a stop or a host shutdown takes
    /// the session. Taking it ends the attempt in the router (`removeSession`), so the handler closes
    /// nothing: the taker's code is the client's. The stop's is 4014 here, as for a close request
    /// issued before the failure. Mutant (`landStop`): the router closes without asking whether the
    /// attempt is current; its 4016 comes first. The shutdown has no hold between its take and its
    /// close, so there the connection is closed already, and the row shows only that nothing follows.
    @Test("a session a stop or a shutdown took first: its code alone, no 4016", arguments: Taker.allCases, [MembershipChannel.calls, .mail])
    func takenFirst(taker: Taker, channel: MembershipChannel) async throws {
        let f = try await Fixture(channel)
        let close = TestGate(), handler = TestGate(), snapshot = TestGate()
        defer { close.open(); handler.open(); snapshot.open() }
        await f.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await close.arrive() })
        await f.harness.installRouterHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await handler.arrive() }.on(.stopSnapshot) { await snapshot.arrive() }.hook)
        await f.adapter.setSyncEncodeFaultForTesting { $0 == PlayerID("p1") }
        let call = try await f.join()
        try #require(await handler.waitForArrivals(1), "the join never had its answer")
        try #require(await close.waitForArrivals(1), "the land never failed")
        let harness = f.harness, epoch = f.container.epoch
        switch taker {
        case .landStop:
            let stop = Task { await harness.closeSessions(boundTo: epoch, with: .landStopped) }
            try #require(await snapshot.waitForArrivals(1), "the stop never took the session")
            handler.open()
            try #require(await withinHangBound { await call.value }, "the handler never returned")
            await f.client.expectEvents([], "the router closed a session the stop had taken")
            snapshot.open()
            try #require(await withinHangBound { await stop.value }, "the stop never ended")
        case .hostShutdown:
            try #require(await withinHangBound { await harness.closeSessionsForShutdown(progress: ShutdownLeaveProgress()) }, "the shutdown never ended")
            handler.open()
            try #require(await withinHangBound { await call.value }, "the handler never returned")
        }
        close.open()
        await f.ended()
        await f.client.expectEvents(["close \(taker == .landStop ? 4014 : 1001)"])
    }

    /// What closed the session while its join's answer was on the way.
    enum EarlierClose: CaseIterable, Sendable { case takeover, finalFrame }

    /// By calls: closed while its answer is on the way, then the land fails, then the answer. The close
    /// and its frame are one writer element, held here. Mutants: the waiter's reason isn't asked
    /// (`takeover`); the attempt's closed mark isn't (`finalFrame`); the router's 4016 comes first.
    @Test("closed before the join's answer, then the land fails: that close and its frame, nothing else", arguments: EarlierClose.allCases)
    func closedBeforeTheAnswer(by earlier: EarlierClose) async throws {
        let f = try await Fixture(.calls)
        await f.adapter.setJoinFlipHeldForTesting(true)
        let outcome = TestGate(), close = TestGate(), writer = TestGate()
        defer { outcome.open(); close.open(); writer.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }
            .on(.landFailureClose) { await close.arrive() }.hook)
        let call = try await f.join()
        try #require(await outcome.waitForArrivals(1), "the join never had its outcome")
        // The earlier close's element waits in the writer, so a close that doesn't wait would overtake it.
        AdapterTestPort.holdWriter(await f.adapter.outboundWriter) { await writer.arrive() }
        try #require(await writer.waitForArrivals(1))
        switch earlier {
        case .takeover:
            await f.harness.connect("s2", connection: ClientEventLog())
            let second = try await f.join("s2")
            try #require(await withinHangBound { await second.value }, "the newer join was never answered")
        case .finalFrame:
            await f.adapter.sendFinalFrameAndClose(Data("last".utf8), kind: .text, to: SessionID("s1"))
        }
        await f.fail()
        try #require(await close.waitForArrivals(1), "the land never failed")
        outcome.open()
        try #require(await withinHangBound { await call.value }, "the router never answered")
        writer.open()
        #expect(await f.client.waitUntilClosed(), "never closed")
        close.open()
        await f.ended()
        let expected = switch earlier {
        case .takeover: ["\(ErrorCode.joinDenied.rawValue): Join superseded by a newer join of the player", "close 4017"]
        case .finalFrame: ["state", "close 1000"]
        }
        await f.client.expectEvents(expected)
    }

    /// By calls: the player's first state can't be encoded, so the keeper's join throws and the land has
    /// failed. Before the adapter decides the join's answer, a final frame closes the session. Mutant: the
    /// attempt's closed mark isn't read where a keeper's join threw; the router's 4016 comes first.
    @Test("closed by a final frame, then the failed land's join is answered: the frame and its close, nothing else")
    func closedBeforeTheFailedJoinsAnswer() async throws {
        let f = try await Fixture(.calls)
        let outcome = TestGate(), close = TestGate(), writer = TestGate()
        defer { outcome.open(); close.open(); writer.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }
            .on(.landFailureClose) { await close.arrive() }.hook)
        await f.adapter.setSyncEncodeFaultForTesting { $0 == PlayerID("p1") }
        let call = try await f.join()
        try #require(await outcome.waitForArrivals(1), "the join never had its outcome")
        try #require(await close.waitForArrivals(1), "the land never failed")
        AdapterTestPort.holdWriter(await f.adapter.outboundWriter) { await writer.arrive() }
        try #require(await writer.waitForArrivals(1))
        await f.adapter.sendFinalFrameAndClose(Data("last".utf8), kind: .text, to: SessionID("s1"))
        outcome.open()
        _ = try await f.harness.reply(of: call, session: "s1")
        await f.client.expectEvents([], "a close overtook the frame in the writer")
        writer.open()
        #expect(await f.client.waitUntilClosed(), "never closed")
        close.open()
        await f.ended()
        await f.client.expectEvents(["state", "close 1000"])
    }
}
