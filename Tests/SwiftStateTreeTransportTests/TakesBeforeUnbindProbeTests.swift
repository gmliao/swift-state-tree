// The mailbox takes a session-ending site makes before its unbind (#546 B3-1c PR 1; #1069 r1):
// none. A take there steps the keeper's notices while the session is still bound, half ended,
// and a removal notice stepped there retires it a second time. Each row ends a joining session
// whose flip timer is armed (the waiter's `.cancelFlipTimeout` send was such a take) and reads
// the core's entry-take count at the site's start and at its unbind (`takeProbeForTesting`).
// Each row names its caller: an in-segment caller (a flush) takes nothing by construction, so a
// flush row's 0 says nothing about an act's or a host caller's.

#if DEBUG
import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct TakeProbeState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

private struct TakeProbeFixture {
    let harness: AdapterTestHarness<TakeProbeState>
    let clock: HeldTurnClock
    var keeper: LandKeeper<TakeProbeState> { harness.land.keeper }
    var adapter: TransportAdapter { harness.adapter }
    static let flipTimeout: Duration = .seconds(3600)

    init() async throws {
        let definition = Land("take-probe", using: TakeProbeState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let clock = HeldTurnClock()
        self.clock = clock
        harness = try await AdapterTestHarness(
            definition, initialState: TakeProbeState(), transport: UntypedPayloadTransport(),
            adapterOptions: AdapterTestOptions(clock: clock)
        ) { adapter in
            await adapter.setJoinFlipHeldForTesting(true)
            await adapter.setJoinFlipLimitsForTesting(timeout: Self.flipTimeout, budget: nil)
        }
    }

    /// A joining session of `player`, its flip held and its flip timer armed.
    func joining(_ session: String, as player: String) async -> HarnessCall<TransportAdapter.JoinResult?>? {
        let start = clock.now
        let call = harness.begin(join: player, session: session)
        guard await clock.waitForSleep(until: start + Self.flipTimeout) else { return nil }
        return call
    }

    /// The takes outside `site`'s one step, from the probe's lines: between its start and its
    /// step, and between its step's return and its end. Nil when the site didn't reach its start
    /// and its step.
    func takesBeforeUnbind(_ site: String) async -> UInt64? {
        let lines = await adapter.takeProbeForTesting.filter { $0.hasPrefix(site + " ") }
        func value(_ point: String) -> UInt64? {
            lines.last { $0.hasPrefix("\(site) \(point) ") }.flatMap { UInt64($0.split(separator: " ").last ?? "") }
        }
        guard let start = value("start"), let unbind = value("step") else { return nil }
        // After its step, the site's host part takes nothing either (#1711 r1 MF1): from "after"
        // (the query returned) to "end" (its host part done), where a site reports both.
        let afterStep = value("after").flatMap { after in value("end").map { $0 - after } } ?? 0
        print("TAKE-PROBE \(site): \(unbind - start) take(s) before the step, \(afterStep) after it; lines \(lines)")
        return (unbind - start) + afterStep
    }
}

@Suite("No mailbox take between a session end's start and its unbind (#546 B3-1c PR 1, #1069 r1)")
struct TakesBeforeUnbindProbeTests {
    /// Since #546 B3-1c PR 4 the disconnect decides and applies in its flow's `detach` link, one
    /// segment of the core: no host site is left to take the mailbox, and the probe records none.
    @Test("caller flow: a disconnect of a joining session with an armed flip timer (the detach) has no host site")
    func detach() async throws {
        let f = try await TakeProbeFixture()
        guard await f.joining("s1", as: "p1") != nil else {
            Issue.record("control: no flip timer was armed")
            await f.keeper.forceShutdown()
            return
        }
        await f.adapter.onDisconnect(sessionID: SessionID("s1"), clientID: ClientID("s1"))
        let takes = await f.takesBeforeUnbind("detach")
        #expect(takes == nil, "a host detach site reported \(String(describing: takes)) take(s)")
        #expect(await !f.adapter.isConnected(sessionID: SessionID("s1")), "the disconnect didn't end the session")
        await f.keeper.forceShutdown()
    }

    @Test("caller host: a supersede of a joining session with an armed flip timer")
    func supersede() async throws {
        let f = try await TakeProbeFixture()
        guard let first = await f.joining("s1", as: "p1") else {
            Issue.record("control: no flip timer was armed")
            await f.keeper.forceShutdown()
            return
        }
        _ = f.harness.begin(join: "p1", session: "s2")
        guard await withinHangBound({ _ = try? await first.reply }) else {
            Issue.record("control: the superseded join never ended")
            await f.keeper.forceShutdown()
            return
        }
        let takes = await f.takesBeforeUnbind("supersede")
        #expect(takes == 0, "the supersede took the mailbox \(String(describing: takes)) time(s) before its unbind")
        await f.keeper.forceShutdown()
    }

    @Test("caller flush: the host's removal of a joining session's keeper entry (the retire)")
    func hostRemoval() async throws {
        let f = try await TakeProbeFixture()
        guard await f.joining("s1", as: "p1") != nil else {
            Issue.record("control: no flip timer was armed")
            await f.keeper.forceShutdown()
            return
        }
        guard let generation = await f.keeper.entryGenerationForRetireTests(PlayerID("p1")) else {
            Issue.record("control: the joining session's player has no keeper entry")
            await f.keeper.forceShutdown()
            return
        }
        try await f.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        let takes = await f.takesBeforeUnbind("serverClosed")
        #expect(await f.adapter.sessionsRemovedByHost == 1, "control: the removal didn't retire the session")
        #expect(takes == 0, "the host removal took the mailbox \(String(describing: takes)) time(s) before its unbind")
        await f.keeper.forceShutdown()
    }

    /// Review SHOULD-4 on #546 B3-1c PR 1: the router's final frame and close of a connected
    /// session. "start" follows the site's one query, its first statement (a take there is the
    /// mail arriving before the call); "step" follows its last act (the enqueue).
    @Test("caller host: a final frame and close (the router's error answer)")
    func finalFrame() async throws {
        let f = try await TakeProbeFixture()
        await f.adapter.onConnect(sessionID: SessionID("s1"), clientID: ClientID("s1"))
        await f.adapter.sendFinalFrameAndClose(Data("bye".utf8), kind: .text, to: SessionID("s1"))
        let takes = await f.takesBeforeUnbind("finalFrame")
        #expect(takes == 0, "the final frame took the mailbox \(String(describing: takes)) time(s) after its first read")
        await f.keeper.forceShutdown()
    }

    /// The cloud review on #546 B3-1c PR 1: `endServerClosedSession` also runs from host code,
    /// out of any segment, where its query takes the mailbox. The retirement's deferral is gone
    /// on main (#1625 PR C: `keeperStepDepth`, `deferredRetires`), so the row calls the
    /// retirement from host code directly.
    @Test("caller host: the host's removal from host code (out of the keeper's step)")
    func hostRemovalDeferred() async throws {
        let f = try await TakeProbeFixture()
        guard await f.joining("s1", as: "p1") != nil else {
            Issue.record("control: no flip timer was armed")
            await f.keeper.forceShutdown()
            return
        }
        guard let generation = await f.keeper.entryGenerationForRetireTests(PlayerID("p1")) else {
            Issue.record("control: the joining session's player has no keeper entry")
            await f.keeper.forceShutdown()
            return
        }
        await f.adapter.retireSessions(of: PlayerID("p1"), entry: generation)
        let takes = await f.takesBeforeUnbind("serverClosed")
        #expect(await f.adapter.sessionsRemovedByHost == 1, "control: the host retire didn't run")
        #expect(takes == 0, "the host removal took the mailbox \(String(describing: takes)) time(s) before its unbind")
        await f.keeper.forceShutdown()
    }

    /// The supersede from host code, out of any keeper step (a kick's retirement, the K1 rows'
    /// path): there its query is an entry that takes the mailbox, so a take moved before its
    /// writes shows here. The in-step supersede (row above) is nested and can't take at all.
    @Test("caller host: a supersede out of the keeper's step")
    func supersedeOutOfStep() async throws {
        let f = try await TakeProbeFixture()
        guard await f.joining("s1", as: "p1") != nil,
              let generation = await f.keeper.entryGenerationForRetireTests(PlayerID("p1")) else {
            Issue.record("control: no joining session with a keeper entry")
            await f.keeper.forceShutdown()
            return
        }
        await f.adapter.supersedeOutOfStep(PlayerID("p1"), SessionID("s1"), generation)
        let takes = await f.takesBeforeUnbind("supersede")
        #expect(await f.adapter.supersededSessionCount == 1, "control: the supersede didn't end the session")
        #expect(takes == 0, "the supersede took the mailbox \(String(describing: takes)) time(s) before its unbind")
        await f.keeper.forceShutdown()
    }
}

private extension TransportAdapter {
    /// The retirement a kick's step makes, called directly from host code.
    func supersedeOutOfStep(_ player: PlayerID, _ session: SessionID, _ generation: Epoch) {
        retireSessionIsolated(playerID: player, sessionID: session, entryGeneration: generation, joiningSessionID: SessionID("next"), clears: SyncStreamClearSink(recordsSyncStream: false))
    }
}
#endif
