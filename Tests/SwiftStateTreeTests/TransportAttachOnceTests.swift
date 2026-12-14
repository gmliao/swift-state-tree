// #1522 (Notes/plans/2026-12-14-attach-transport-once.md §5.2): a keeper's transport is
// attached once. Rows R1–R4, R6, R7 on the keeper; R8 is LandManager's, in
// SwiftStateTreeTransportTests.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

/// A port that counts what the keeper asks of it. `@unchecked Sendable`: a lock guards the counts.
private final class AttachCountingPort: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var witnesses = 0
    private var destroyed = 0
    private var closes = 0
    private var phases = 0
    private var phaseHook: (@Sendable () -> Void)?

    /// Runs once, inside the next sync phase (a port call inside a keeper step).
    func armPhaseCallback(_ hook: @escaping @Sendable () -> Void) { lock.withLock { phaseHook = hook } }

    var witnessCount: Int { lock.withLock { witnesses } }
    var destroyedCount: Int { lock.withLock { destroyed } }
    var closeCount: Int { lock.withLock { closes } }
    var phaseCount: Int { lock.withLock { phases } }

    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async { lock.withLock { destroyed += 1 } }
    nonisolated func closeOutputs(for failure: LandFailure) { lock.withLock { closes += 1 } }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        lock.withLock { witnesses += 1 }
        return true
    }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        let hook: (@Sendable () -> Void)? = lock.withLock {
            phases += 1
            defer { phaseHook = nil }
            return phaseHook
        }
        hook?()
        return InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// R10b's value-type port: its counts live in a shared box, as a struct has no identity.
private struct ValueCountingPort: LandKeeperTransport, @unchecked Sendable {
    final class Counts: @unchecked Sendable {
        let lock = NSLock()
        var closes = 0
        var phaseHook: (@Sendable () -> Void)?
    }
    let counts = Counts()
    var closeCount: Int { counts.lock.withLock { counts.closes } }
    func armPhaseCallback(_ hook: @escaping @Sendable () -> Void) { counts.lock.withLock { counts.phaseHook = hook } }

    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    nonisolated func closeOutputs(for failure: LandFailure) { counts.lock.withLock { counts.closes += 1 } }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        let hook: (@Sendable () -> Void)? = counts.lock.withLock {
            defer { counts.phaseHook = nil }
            return counts.phaseHook
        }
        hook?()
        return InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// R11: a port whose `keeperAttached` stores the attachment, then calls back into the keeper.
private final class ReenteringAttachPort: KeeperAttachedPort, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: KeeperAttachment?
    weak var keeper: LandKeeper<AttachOnceState>?

    var storedAttachment: KeeperAttachment? { lock.withLock { stored } }

    func keeperAttached(_ attachment: KeeperAttachment) {
        lock.withLock { stored = attachment }
        // A synchronous call back into the keeper from inside its attach step: refused.
        keeper?.assumeIsolated { _ = $0.syncTurnNow(attachment: attachment, reason: .syncNow) } // lint-allow: turns-isolated: R11's port re-enters its keeper from keeperAttached, which the keeper refuses
    }
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

@StateNodeBuilder
private struct AttachOnceState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0
}

private let attachFailure = LandFailure(kind: .syncPlan, detail: "#1522 attach-once row", position: LandFailurePosition(stage: .syncPhase))

/// The attach's refusal, or nil when it attached (`Result<Void, _>` isn't `Equatable`).
private func refusal(_ answer: Result<Void, TransportAttachRefusal>) -> TransportAttachRefusal? {
    if case let .failure(refusal) = answer { return refusal }
    return nil
}

/// `recording`: a recorder is installed (a tickless land's turn records, Codex S1 on #1556).
private func makeAttachKeeper(_ name: String, transport: (any LandKeeperTransport)? = nil, recording: Bool = false) -> LandKeeper<AttachOnceState> {
    LandKeeper( // keeper-entry: allow the attach rows drive the keeper's own attach entry before any wiring
        definition: Land("attach-once-\(name)", using: AttachOnceState.self) { Rules {} },
        initialState: AttachOnceState(), enableLiveStateHashRecording: recording, autoStartLoops: false, transport: transport
    )
}

@Suite("A keeper's transport is attached once (#1522)", .timeLimit(.minutes(2)))
struct TransportAttachOnceTests {
    @Test("R1: a second attach is refused .alreadyAttached; the second port is never asked, the first still syncs")
    func secondAttachRefused() async throws {
        let keeper = makeAttachKeeper("r1")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        #expect(await refusal(keeper.attachTransport(b)) == .alreadyAttached)
        #expect(b.witnessCount == 0, "B is never asked")
        #expect((await keeper.transportForTesting as AnyObject?) === a)
        #expect(await keeper.transportAttachForTesting.refused == 1)
        let before = a.phaseCount
        _ = await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow)
        #expect(a.phaseCount == before + 1, "A still syncs")
    }

    @Test("R1: the same port twice is refused too")
    func samePortTwiceRefused() async throws {
        let keeper = makeAttachKeeper("r1-same")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        #expect(await refusal(keeper.attachTransport(a)) == .alreadyAttached)
        #expect(a.witnessCount == 1, "asked once, at its one attach")
    }

    @Test("R1: attach, detach, attach: the second attach is refused (once counts the first attach)")
    func attachAfterDetachRefused() async throws {
        let keeper = makeAttachKeeper("r1-detach")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.detachTransport()
        #expect(await keeper.transportForTesting == nil)
        #expect(await refusal(keeper.attachTransport(b)) == .alreadyAttached)
        #expect(b.witnessCount == 0)
        #expect(await keeper.transportForTesting == nil)
    }

    @Test("R2: an attach on a draining land is refused .landEnded, and the port hears nothing")
    func attachOnDrainingLandRefused() async throws {
        let keeper = makeAttachKeeper("r2")
        await keeper.awaitInitialization()
        await keeper.forceShutdown()
        let late = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(late)) == .landEnded)
        #expect(late.witnessCount == 0)
        #expect(late.destroyedCount == 0)
        #expect(await keeper.transportAttachForTesting.refused == 1)
    }

    @Test("R3: an attach after a failure is refused .landEnded; A's gate is closed once and A hears the end once; B is never asked")
    func attachAfterFailureRefused() async throws {
        let keeper = makeAttachKeeper("r3")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        await keeper.failLandForTesting(attachFailure)
        #expect(await refusal(keeper.attachTransport(b)) == .landEnded)
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        #expect(b.witnessCount == 0 && b.closeCount == 0 && b.destroyedCount == 0, "B never asked: \(b.witnessCount) \(b.closeCount) \(b.destroyedCount)")
        #expect(a.closeCount == 1, "A's gate closed once: \(a.closeCount)")
        #expect(a.destroyedCount == 1, "A hears the end once: \(a.destroyedCount)")
    }

    @Test("R3 (#1425's window): the failure lands in the attach's own prologue; the attach is refused .landEnded and B is never asked")
    func attachWhosePrologueFailsRefused() async throws {
        let keeper = makeAttachKeeper("r3-prologue")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        // Posted to the mailbox, taken by the next step's prologue: the attach's.
        keeper.notePendingFailure(attachFailure)
        #expect(await refusal(keeper.attachTransport(b)) == .landEnded)
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        #expect(b.witnessCount == 0 && b.closeCount == 0 && b.destroyedCount == 0)
        #expect(a.closeCount == 1 && a.destroyedCount == 1, "A: closes \(a.closeCount), destroyed \(a.destroyedCount)")
    }

    @Test("R4: the init's transport counts as the attach; its own step isn't refused, and a later attach is")
    func initTransportCounts() async throws {
        let first = AttachCountingPort(), later = AttachCountingPort()
        let keeper = makeAttachKeeper("r4", transport: first)
        #expect(await refusal(keeper.attachTransport(later)) == .alreadyAttached)
        #expect(later.witnessCount == 0)
        // The init's early check (#546 L2d, kept by #1522 §3.1) and the init's own attach step.
        #expect(first.witnessCount == 2, "the init's check and its step asked the witness: \(first.witnessCount)")
        let state = await keeper.transportAttachForTesting
        #expect(state.consumed && state.refused == 1, "\(state)")
        #expect((await keeper.transportForTesting as AnyObject?) === first)
        // The init's attachment is current: a request presenting it runs on the init's port
        // (Codex S2 on #1556).
        let attachment = try #require(await keeper.attachmentForTesting, "the init's step issued an attachment")
        let phasesBefore = first.phaseCount
        #expect(await keeper.syncTurnNow(attachment: attachment, reason: .syncNow) == .committed(clearDirtyFlags: true))
        #expect(first.phaseCount == phasesBefore + 1)
    }

    @Test("R4b (MA15): a keeper whose initialization is deferred, so the attach is the first entry: it binds the owner first, so the init's attach step runs ahead of it and the later attach is refused")
    func attachAsTheFirstEntryBindsFirst() async throws {
        let first = AttachCountingPort(), later = AttachCountingPort()
        // No eager start task: nothing binds the core before the attach does (Review on #1556).
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) { makeAttachKeeper("r4b", transport: first) }
        #expect(await refusal(keeper.attachTransport(later)) == .alreadyAttached)
        #expect(later.witnessCount == 0)
        #expect(first.witnessCount == 2, "the init's check and its step asked the witness: \(first.witnessCount)")
        #expect((await keeper.transportForTesting as AnyObject?) === first)
    }

    @Test("R6: the deprecated setTransport attaches, detaches with nil, and a second attach through it is refused")
    func forwarder() async throws {
        let keeper = makeAttachKeeper("r6")
        let a = AttachCountingPort(), b = AttachCountingPort()
        await keeper.setTransport(a)
        #expect((await keeper.transportForTesting as AnyObject?) === a)
        await keeper.setTransport(nil)
        #expect(await keeper.transportForTesting == nil)
        await keeper.setTransport(b)
        #expect(await keeper.transportForTesting == nil, "the second attach was refused")
        #expect(b.witnessCount == 0)
        #expect(await keeper.transportAttachForTesting.refused == 1)
    }

    @Test("R11: a port whose keeperAttached re-enters the keeper: the attach answers .landEnded, the land ends with .keeperReentry, nothing is committed, and the stored attachment is refused")
    func refusedKeeperAttached() async throws {
        let keeper = makeAttachKeeper("r11", recording: true)
        let tracker = await keeper.recorderSubmissionsForTesting
        tracker.startTraceForTesting()
        let port = ReenteringAttachPort()
        port.keeper = keeper
        // The failure's teardown is held, so the reads below see the side before the drain's
        // end installs the released stand-in (Codex S1 on #1556).
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        #expect(await refusal(keeper.attachTransport(port)) == .landEnded)
        #expect(keeper.failure?.kind == .keeperReentry, "\(String(describing: keeper.failure))")
        try #require(await teardown.waitForArrivals(1), "the teardown never reached its hold")
        // The refused callback ends the tickless land's turn record once, after the failure's.
        let trace = tracker.traceForTesting
        #expect(Array(trace.suffix(2)) == ["terminal", "endTurn"] && trace.filter { $0 == "endTurn" }.count == 1,
                "the failure's record, then one turn end: \(trace)")
        #expect(await keeper.transportForTesting == nil, "the port was never installed")
        #expect(await keeper.transportAttachForTesting.consumed == false, "the attach isn't consumed")
        let stored = try #require(port.storedAttachment, "keeperAttached ran")
        #expect(await keeper.syncTurnNow(attachment: stored, reason: .syncNow) == .skipped, "the stored attachment is refused")
        teardown.open()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
    }

    @Test("R10 (I6): an unattached adapter's nested refusal closes its own gate; the land ends with .keeperReentry, and the attached gate is closed once, by the failure", arguments: [false, true])
    func unattachedNestedRefusal(attachedFirst: Bool) async throws {
        let keeper = makeAttachKeeper("r10-\(attachedFirst)")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        a.armPhaseCallback { [weak keeper] in
            keeper?.assumeIsolated { keeper in // lint-allow: turns-isolated: R10's callbacks from the attached port's phase, which the keeper refuses
                // A then B: the attached port re-enters first (its gate closed, the box flag set).
                if attachedFirst { _ = keeper.syncTurnTicket(attachment: nil) }
                // B is refused with no attachment: its own gate closes, the flag is left alone.
                keeper.refuseNestedQuery(through: "R10.nested", closing: b, attachment: nil)
            }
        }
        _ = await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow)
        #expect(keeper.failure?.kind == .keeperReentry, "\(String(describing: keeper.failure))")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        #expect(b.closeCount == 1, "B's own gate closed: \(b.closeCount)")
        #expect(a.closeCount == 1, "A's gate closed exactly once: \(a.closeCount)")
    }

    @Test("R10b (I6): the attached port's nested refusal closes its gate exactly once (the sentinel's close, then failLand skips it), class and value-type ports alike", arguments: [false, true])
    func attachedNestedRefusalClosesOnce(valuePort: Bool) async throws {
        let keeper = makeAttachKeeper("r10b-\(valuePort)")
        let classPort = AttachCountingPort(), structPort = ValueCountingPort()
        let reenter: @Sendable () -> Void = { [weak keeper] in
            keeper?.assumeIsolated { _ = $0.syncTurnTicket(attachment: nil) } // lint-allow: turns-isolated: R10b's attached port re-enters its keeper during a step
        }
        if valuePort {
            #expect(await refusal(keeper.attachTransport(structPort)) == nil)
            structPort.armPhaseCallback(reenter)
        } else {
            #expect(await refusal(keeper.attachTransport(classPort)) == nil)
            classPort.armPhaseCallback(reenter)
        }
        await keeper.awaitInitialization()
        _ = await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow)
        #expect(keeper.failure?.kind == .keeperReentry, "\(String(describing: keeper.failure))")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        let closes = valuePort ? structPort.closeCount : classPort.closeCount
        #expect(closes == 1, "closed exactly once: \(closes)")
    }

    @Test("Codex M1 on #1556: another keeper's attachment is refused by the three sync queries, even when the two keepers issued their attachments in the same order")
    func foreignAttachmentRefusedByTheQueries() async throws {
        let k1 = makeAttachKeeper("m1-k1"), k2 = makeAttachKeeper("m1-k2")
        let a = AttachCountingPort(), b = AttachCountingPort()
        #expect(await refusal(k1.attachTransport(a)) == nil)
        #expect(await refusal(k2.attachTransport(b)) == nil)
        await k1.awaitInitialization()
        await k2.awaitInitialization()
        let foreign = try #require(await k1.attachmentForTesting)
        #expect(await k2.attachmentForTesting != foreign, "the two keepers' attachments are distinct")
        let phasesBefore = b.phaseCount
        #expect(await k2.syncTurnTicket(attachment: foreign) == nil, "K1's attachment got a K2 ticket")
        #expect(await k2.syncTurnNow(attachment: foreign, reason: .syncNow) == .skipped, "K1's attachment ran a K2 turn")
        #expect(await k2.debugFreeze(generation: 1, timeout: .seconds(10)))
        guard case .refused(.notCurrent) = await k2.settleTurn(attachment: foreign, fence: KeeperSettleFence(generation: 1, deadline: .now + .seconds(3600))) else {
            Issue.record("K1's attachment settled K2"); return
        }
        #expect(b.phaseCount == phasesBefore, "no K2 phase ran for K1's attachment")
    }

    @Test("Codex M1 on #1556 (I6): another keeper's attachment presented to a nested refusal closes the caller's own gate, not the receiving keeper's attached gate")
    func foreignAttachmentInANestedRefusal() async throws {
        let k1 = makeAttachKeeper("m1-i6-k1"), k2 = makeAttachKeeper("m1-i6-k2")
        let a = AttachCountingPort(), b = AttachCountingPort(), caller = AttachCountingPort()
        #expect(await refusal(k1.attachTransport(a)) == nil)
        #expect(await refusal(k2.attachTransport(b)) == nil)
        await k2.awaitInitialization()
        let foreign = try #require(await k1.attachmentForTesting)
        b.armPhaseCallback { [weak k2] in
            k2?.assumeIsolated { $0.refuseNestedQuery(through: "M1.nested", closing: caller, attachment: foreign) } // lint-allow: turns-isolated: Codex M1's foreign attachment in a nested refusal from the attached port's phase, which the keeper refuses
        }
        _ = await k2.syncTurnNow(attachment: k2.attachmentForTesting, reason: .syncNow)
        try #require(await withinHangBound { await k2.waitUntilDrained() }, "the land did not drain")
        #expect(caller.closeCount == 1, "the caller's own gate closed: \(caller.closeCount)")
        #expect(b.closeCount == 1, "K2's attached gate closed once, by the failure: \(b.closeCount)")
    }

    @Test("Codex M2 on #1556 (MA5): a detach whose own prologue fails the land is a no-op: the failure's teardown, captured in that step, still tells A")
    func detachInTheFailingStepKeepsThePort() async throws {
        let keeper = makeAttachKeeper("m2")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        // Posted to the mailbox, taken by the next step's prologue: the detach's.
        keeper.notePendingFailure(attachFailure)
        await keeper.detachTransport()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        #expect(a.closeCount == 1, "A's gate closed by the failure: \(a.closeCount)")
        #expect(a.destroyedCount == 1, "A hears the end: \(a.destroyedCount)")
    }

    @Test("Codex M2 on #1556: a detach on a draining land is a no-op: the port stays attached")
    func detachOnADrainingLandKeepsThePort() async throws {
        let keeper = makeAttachKeeper("m2-draining")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        await keeper.markDrainingForTesting(cause: .forceShutdown)
        await keeper.detachTransport()
        #expect((await keeper.transportForTesting as AnyObject?) === a, "the detach on a draining land changed nothing")
    }

    @Test("Review on #1556 (MA5): a detach between forceShutdown's flag and the drain's begin is a no-op: the begin captures A, and A hears the end once")
    func detachBeforeTheDrainBeginKeepsThePort() async throws {
        let keeper = makeAttachKeeper("ma5-shutdown")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        let drainStart = WatermarkGate()
        defer { drainStart.release() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            if point == .drainStart { await drainStart.enterAndWait() }
        }
        let shutdown = Task { await keeper.forceShutdown() }
        // The shutdown turn set the flag; the drain's begin, which captures the port, is held.
        guard await drainStart.waitUntilEntered("the drain after the shutdown turn starts") else { return }
        await keeper.detachTransport()
        drainStart.release()
        guard case .finished = await raceDeadline(.seconds(10), { await shutdown.value }) else {
            Issue.record("the stop never returned"); return
        }
        #expect(a.destroyedCount == 1, "A hears the end: \(a.destroyedCount)")
    }

    @Test("Review on #1556: a detach on a destroyed land is a no-op: the released stand-in stays")
    func detachOnADestroyedLandKeepsTheStandIn() async throws {
        let keeper = makeAttachKeeper("destroyed")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        await keeper.forceShutdown()
        let before = await keeper.transportForTesting
        await keeper.detachTransport()
        let after = await keeper.transportForTesting
        #expect(before is ReleasedLandTransport, "control: the drain's end installed the stand-in: \(String(describing: before))")
        #expect(after is ReleasedLandTransport, "the detach on a destroyed land changed nothing: \(String(describing: after))")
        #expect(a.destroyedCount == 1)
    }

    @Test("R7: a detach on a failed land is a no-op: the teardown still tells A")
    func detachOnEndedLandKeepsThePort() async throws {
        let keeper = makeAttachKeeper("r7")
        let a = AttachCountingPort()
        #expect(await refusal(keeper.attachTransport(a)) == nil)
        await keeper.awaitInitialization()
        await keeper.failLandForTesting(attachFailure)
        await keeper.detachTransport()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land did not drain")
        #expect(a.destroyedCount == 1, "the teardown told A: \(a.destroyedCount)")
    }
}
