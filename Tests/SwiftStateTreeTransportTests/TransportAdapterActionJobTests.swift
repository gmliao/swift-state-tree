// Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
//
// On a tick land, the adapter submits an action on the session's inbound chain and answers an
// action with resolvers from a tracked request, so the chain moves on while the resolvers run.
// Responses come in completion order, each under its own requestID. A disconnect drops the
// session's pending responses: nothing is sent to it, no task stays tracked, and the keeper's
// slots are read. Every answer (a pending one, an ACK, an error) is checked against the
// connection's lifetime, so a reconnected player gets none of the old ones.
// Interleavings are forced with gates and hold points; waits are on continuations, bounded.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct AdapterJobTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var total: Int = 0
}

@Payload
struct AdapterJobAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct AdapterJobHeldAction: ActionPayload {
    typealias Response = AdapterJobAck
    /// Also the key of the resolver's gate (`AdapterJobGates`).
    let key: Int
}

@Payload
struct AdapterJobPlainAction: ActionPayload {
    typealias Response = AdapterJobAck
    let amount: Int
}

/// Not registered with the land: its intake throws `actionNotRegistered`.
@Payload
struct AdapterJobUnregisteredAction: ActionPayload {
    typealias Response = AdapterJobAck
    let amount: Int
}

@PlainData
struct AdapterJobOutput: ResolverOutput {}

/// A gate that code under test arrives at and waits on until it's opened; the test awaits the
/// arrival on a continuation, not a poll.
private final class HeldGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = false
    private var isOpen = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func arrive() async {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            arrived = true
            defer { arrivalWaiters = [] }
            return arrivalWaiters
        }
        toResume.forEach { $0.resume() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                guard !isOpen else { return true }
                openWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func waitUntilArrived() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                guard !arrived else { return true }
                arrivalWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func open() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { openWaiters = [] }
            return openWaiters
        }
        toResume.forEach { $0.resume() }
    }
}

/// One gate per action key: resolvers are static, and parallel tests must not share a gate.
/// Keys come only from `freshKey()`, never a literal.
private enum AdapterJobGates {
    private static let keys = KeyedGates(firstKey: 3_000) { HeldGate() }
    static func freshKey() -> Int { keys.freshKey() }
    static func gate(_ key: Int, sourceLocation: SourceLocation = #_sourceLocation) -> HeldGate { keys.gate(key, sourceLocation: sourceLocation) }
}

@PlainData
struct AdapterJobHeldResolver: Resolver {
    typealias Dependencies = NoServices
    let key: Int
    let fails: Bool

    typealias Output = AdapterJobOutput

    func resolve(_ deps: NoServices) async throws -> AdapterJobOutput {
        let key = key
        await AdapterJobGates.gate(key).arrive()
        if fails { throw AdapterJobFailure() }
        return AdapterJobOutput()
    }
}

/// Records frames in send order.
private actor AdapterJobTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var frames: [(data: Data, target: SwiftStateTreeTransport.EventTarget)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) { frames.append((message, target)) }
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { frames.append((data, target)) }
    }

    /// The connection generation each session frame was stamped with, by its index in `frames`.
    private var generations: [Int: UInt64] = [:]

    func sendSessionFrames(_ batch: [SessionFrame]) async {
        for frame in batch {
            generations[frames.count] = frame.connectionGeneration
            frames.append((frame.data, .session(frame.sessionID)))
        }
    }

    /// The action responses sent, in order, each with the generation it was stamped with: "A@1".
    func stampedResponses() -> [String] {
        frames.enumerated().compactMap { index, frame in
            guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame.data),
                  case .actionResponse(let payload) = message.payload else { return nil }
            return "\(payload.requestID)@\(generations[index].map(String.init) ?? "nil")"
        }
    }

    /// The requestIDs `sessionID` got an answer for, in order: "<id>" for an action response,
    /// "error:<id>" for an error.
    func answers(for sessionID: SessionID) -> [String] {
        frames.compactMap { frame -> String? in
            guard case .session(let s) = frame.target, s == sessionID,
                  let message = try? JSONDecoder().decode(TransportMessage.self, from: frame.data) else { return nil }
            switch message.payload {
            case .actionResponse(let payload):
                return payload.requestID
            case .error(let payload):
                return "error:\(payload.details?["requestID"]?.base as? String ?? "?")"
            default:
                return nil
            }
        }
    }
}

private struct Fixture {
    let keeper: LandKeeper<AdapterJobTestState>
    let adapter: TransportAdapter
    let transport: AdapterJobTransport

    func join(_ session: SessionID, _ client: ClientID, as player: String, connectionGeneration: UInt64? = nil) async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        // The adapter's in-turn join (#1333): its JoinResponse and firstSync go out at the flip.
        let result = try await joinSteppingTicksOnTickLand(keeper) { try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: PlayerSession(playerID: player, deviceID: "dev", metadata: [:]),
            clientID: client,
            sessionID: session,
            authInfo: nil,
            connectionGeneration: connectionGeneration,
            joinResponse: testJoinResponseBuilder(landID: "adapter-job")
        ) }
        _ = try #require(result)
    }

    func send(_ requestID: String, _ action: some ActionPayload, from session: SessionID) async throws {
        let envelope = ActionEnvelope(typeIdentifier: String(describing: type(of: action)), payload: AnyCodable(action))
        let message = TransportMessage.action(requestID: requestID, action: envelope)
        await adapter.onMessage(try JSONEncoder().encode(message), from: session)
    }

    func answers(for session: SessionID) async -> [String] {
        await adapter.waitForOutboundIdleForTesting()
        return await transport.answers(for: session)
    }
}

private struct AdapterJobFailure: Error {}

private func makeFixture(failingResolver: Bool = false, takeover: Bool = false) async -> Fixture {
    let definition = Land("adapter-job", using: AdapterJobTestState.self) {
        AccessControl { UnverifiedTakeover(takeover) }
        Rules {
            HandleAction(AdapterJobHeldAction.self).prepare { _, action, _ in
                AdapterJobHeldResolver(key: action.key, fails: failingResolver)
            } apply: {
                _, _, _, _ in
                AdapterJobAck(ok: true)
            }
            HandleAction(AdapterJobPlainAction.self) {
                state, action, _ in
                state.total += action.amount
                return AdapterJobAck(ok: true)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
    let transport = AdapterJobTransport()
    let keeper = LandKeeper(definition: definition, initialState: AdapterJobTestState(), autoStartLoops: false)
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "adapter-job")
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    return Fixture(keeper: keeper, adapter: adapter, transport: transport)
}

/// Runs `work`, recording an issue if it doesn't finish within 10 s (a backstop against a
/// broken build hanging the run; the interleavings themselves are forced by gates). Built on
/// `raceDeadline`: `work` runs in its own task, so one stuck past the deadline is left behind
/// instead of hanging the test, as a task group would.
@discardableResult
private func bounded<T: Sendable>(
    _ step: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T? {
    switch await raceDeadline(.seconds(10), work) {
    case .finished(let result):
        return try result.get()
    case .timedOut:
        Issue.record("Timed out: \(step)", sourceLocation: sourceLocation)
        return nil
    }
}

/// Sends, bounded: the send returns while the action's resolver is held, because the inbound
/// chain isn't blocked by it.
private func sendReturning(_ f: Fixture, _ requestID: String, _ action: some ActionPayload & Sendable, from session: SessionID) async throws {
    try await bounded("the send of \(requestID) returns while its resolver is held") {
        try await f.send(requestID, action, from: session)
    }
}

@Suite("Adapter: actions with resolvers don't block the session's chain (tick lands)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct TransportAdapterActionJobTests {
    let s1 = SessionID("s1"), c1 = ClientID("c1")

    @Test("Two held actions answer in completion order, each under its own requestID; a resolver-free action overtakes both")
    func outOfOrderResponses() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey(), b = AdapterJobGates.freshKey()
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await sendReturning(f, "B", AdapterJobHeldAction(key: b), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        try await bounded("B's resolver") { await AdapterJobGates.gate(b).waitUntilArrived() }
        try await f.send("C", AdapterJobPlainAction(amount: 1), from: s1)
        #expect(await f.answers(for: s1) == ["C"])

        AdapterJobGates.gate(b).open()
        try await bounded("B's answer") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == ["C", "B"])
        AdapterJobGates.gate(a).open()
        try await bounded("A's answer") { await f.adapter.waitForActionResponsesFinishedForTesting(2) }
        #expect(await f.answers(for: s1) == ["C", "B", "A"])
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 0)
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.keeper.actionJobCountsForTesting().slots == 0)
    }

    @Test("A disconnect with held actions: nothing is sent to the session, no task stays tracked, the keeper's slots are read")
    func disconnectDropsPendingResponses() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey(), b = AdapterJobGates.freshKey()
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await sendReturning(f, "B", AdapterJobHeldAction(key: b), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        try await bounded("B's resolver") { await AdapterJobGates.gate(b).waitUntilArrived() }
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 2)
        let before = await f.answers(for: s1)

        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 0)
        // The leave rejected both jobs at once; their tasks read the rejections and drop them.
        try await bounded("both answers finish") { await f.adapter.waitForActionResponsesFinishedForTesting(2) }
        #expect(await f.answers(for: s1) == before, "no answer reaches the closed session")
        AdapterJobGates.gate(a).open()
        AdapterJobGates.gate(b).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 2))
    }

    /// #546 B3-1c PR 4 plan D6, D10: the disconnect's commit ends its awaiting actions' keys in
    /// its own step (#1679 `endingKeys`), so at the keeper's leave, which the commit owes, no key
    /// of the old connection's actions is live and the model holds none of them: a result that
    /// comes back now finds its scope ended. (D10's old gap, between the commit and a later
    /// entry that retired them, no longer exists.) Mutant: end the keys in `.disconnectEnds`'
    /// step instead (after the leave was launched) or not at all.
    @Test("D6: at the keeper's leave the disconnected session's awaiting action keys are already ended")
    func awaitingActionKeysEndedBeforeTheKeeperLeave() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        let ids = await f.adapter.actionIDs(of: s1)
        try #require(ids.count == 1, "control: A isn't the session's one action")
        try #require(await f.adapter.isLiveKey(.action(ids[0])), "control: A's key isn't live before the disconnect")
        let leave = TestGate()
        defer { leave.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        let baseline = await f.answers(for: s1)
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try await bounded("the keeper's leave") { _ = await leave.waitForArrivals(1) }
        #expect(await !f.adapter.isLiveKey(.action(ids[0])), "A's key is live at the keeper's leave")
        #expect(await f.adapter.actionTablesEmpty(), "A is still in the model at the keeper's leave")
        leave.open()
        await disconnect.value
        AdapterJobGates.gate(a).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.answers(for: s1) == baseline, "an answer reached the closed session")
    }

    @Test("An old connection's pending answer, held until the player reconnected with a new pending action, is dropped")
    func staleAnswerAfterReconnect() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey(), b = AdapterJobGates.freshKey()
        let answerHold = HeldGate()
        // Only the first answer (A's) is held.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) {
            await answerHold.arrive()
        }.hook)
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        let baseline = await f.answers(for: s1)

        // The disconnect's leave rejects A at once; A's answer reaches the hold.
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        try await bounded("A's answer is held") { await answerHold.waitUntilArrived() }
        // The rejoin completes at the next tick (#954 5c), stepped once the keeper settles; A's
        // resolver, already rejected by the leave, finishes first so the keeper can settle. A's
        // answer stays held at the adapter, which is what this test pins.
        AdapterJobGates.gate(a).open()
        try await bounded("A's job") { await f.keeper.waitForActionJobsForTesting() }
        let s2 = SessionID("s2")
        try await f.join(s2, c1, as: "p1")
        try await sendReturning(f, "B", AdapterJobHeldAction(key: b), from: s2)
        try await bounded("B's resolver") { await AdapterJobGates.gate(b).waitUntilArrived() }
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 1, "B's task is tracked")
        #expect(await f.adapter.pendingActionCountForTesting(s2) == 1, "pendingActionCount: B's, by session (#555)")

        answerHold.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == baseline)
        #expect(await f.answers(for: s2).isEmpty, "the new connection gets no answer for A")
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 1, "B's task is still tracked")

        AdapterJobGates.gate(b).open()
        try await bounded("B's answer") { await f.adapter.waitForActionResponsesFinishedForTesting(2) }
        #expect(await f.answers(for: s2) == ["B"])
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 0)
        #expect(await f.adapter.pendingActionCountForTesting(s2) == 0)
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.keeper.actionJobCountsForTesting().slots == 0)
    }

    @Test("A disconnect while submitAction returns a pending job: no task is tracked, nothing is sent, the slot is read")
    func disconnectDuringSubmitReturn() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        let submitted = HeldGate()
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let baseline = await f.answers(for: s1)
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: a), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        #expect(await f.adapter.pendingActionCountForTesting(s1) == 0)

        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        submitted.open()
        try await bounded("the send") { try await sending.value }
        #expect(await f.adapter.actionResponseTaskCountForTesting() == 0, "no task is tracked for the ended connection")
        #expect(await f.adapter.actionTablesEmpty())
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == baseline)
        AdapterJobGates.gate(a).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 1))
    }

    /// #546 B3-1c PR 4 plan D11: an action still submitting at the disconnect's decision keeps
    /// its key (only awaiting ones end in the commit); its `connectionEnded` mark retires it when
    /// its pending submission arrives, before the job's answer comes back. The answer is held
    /// (`.actionResponse`), so the model is read at a fixed point. Mutant: drop the mark's check
    /// on the pending submission (AdapterMachine+Actions `.actionSubmitted`): the action stays in
    /// the model until the held answer returns.
    @Test("D11: a submission pending at the disconnect retires its action on arrival, before its answer returns")
    func pendingSubmissionRetiredOnArrival() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        let submitted = HeldGate(), answer = HeldGate()
        defer { submitted.open(); answer.open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) { await answer.arrive() }.hook)
        let baseline = await f.answers(for: s1)
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: a), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        submitted.open()
        try await bounded("the send") { try await sending.value }
        try await bounded("A's answer is held") { await answer.waitUntilArrived() }
        #expect(await f.adapter.actionTablesEmpty(), "the pending submission kept its action past its arrival")
        answer.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == baseline)
        AdapterJobGates.gate(a).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
    }

    @Test("An ACK or an intake error held on its way back from the keeper across a disconnect and a reconnect is dropped", arguments: [false, true])
    func staleIntakeAnswer(unregistered: Bool) async throws {
        try await checkStaleIntakeAnswer(unregistered: unregistered, reusingID: false)
    }

    /// With a generation-bearing reconnect on the same ID, removing finishActionResponse's
    /// early ticket guard and the send's ifCurrent check (MB) delivers the old answer.
    @Test("A held ACK or intake error cannot reach a new connection under the same session ID",
          arguments: [false, true])
    func staleIntakeAnswerOnReusedID(unregistered: Bool) async throws {
        try await checkStaleIntakeAnswer(unregistered: unregistered, reusingID: true)
    }

    private func checkStaleIntakeAnswer(unregistered: Bool, reusingID: Bool) async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let submitted = HeldGate()
        defer { submitted.open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let baseline = await f.answers(for: s1)
        let sending = Task {
            if unregistered {
                try await f.send("C", AdapterJobUnregisteredAction(amount: 1), from: s1)
            } else {
                try await f.send("C", AdapterJobPlainAction(amount: 1), from: s1)
            }
        }
        try await bounded("C's submit returns") { await submitted.waitUntilArrived() }
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        await f.keeper.installHolds(nil)
        let s2 = reusingID ? s1 : SessionID("s2")
        try await f.join(s2, c1, as: "p1", connectionGeneration: reusingID ? 2 : nil)
        let rejoined = await f.answers(for: s2)

        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        submitted.open()
        try await bounded("the send") { try await sending.value }
        #expect(!f.adapter.outputGate.isClosed)
        #expect(await f.adapter.actionTablesEmpty())
        #expect(await f.answers(for: s2) == rejoined, "the new connection gets no answer for C")
        #expect(rejoined.isEmpty)
        #expect(await f.answers(for: s1) == baseline)
    }
}

private extension TransportAdapter {
    func parkFullQueue(_ session: SessionID) {
        setDeferredInboundLimitForTesting(count: 1, bytes: 4096)
        coreSend("parkFullQueue", .inboundDrainStart(session, frames: [Data([1])], bytes: 1, runs: false))
    }

    func hasEndMarker(_ session: SessionID) -> Bool { isEnded(session) }

    func pendingSequence(_ session: SessionID) -> Int64? {
        lagRead("pendingSequence") { model -> Int64? in
            guard let ids = model.actionsBySession[session], ids.count == 1,
                  let id = ids.first, case .awaiting(let sequence) = model.actions[id]?.phase else { return nil }
            return sequence
        } ?? nil
    }
}

extension TransportAdapter {
    /// The session's actions in the model, by ID.
    func actionIDs(of session: SessionID) -> [UInt64] {
        lagRead("actionIDs") { $0.actionsBySession[session]?.sorted() ?? [] } ?? []
    }

    /// Whether `key` is live on the adapter's core, read at once (a settle check that answers).
    func isLiveKey(_ key: AdapterMachine.Key) async -> Bool {
        await waitForSettle { view in view.isLive(key) } ?? true
    }

    /// Whether the session's one action is still submitting and its connection has ended.
    func connectionEndedWhileSubmitting(_ session: SessionID) -> Bool {
        lagRead("connectionEndedWhileSubmitting") { model in
            guard let ids = model.actionsBySession[session], ids.count == 1,
                  let id = ids.first, let action = model.actions[id] else { return false }
            return action.connectionEnded && !action.awaiting
        } == true
    }

    func actionTablesEmpty() -> Bool {
        lagRead("actionTablesEmpty") { $0.actions.isEmpty && $0.actionsBySession.isEmpty } == true
    }
}

extension TransportAdapterActionJobTests {
    #if DEBUG
    private enum ServerEnd: Sendable {
        case lag, overflowFallback, takeover
    }

    @Test("A lag close drops a held pending error before encoding")
    func serverEndLag() async throws { try await serverEndBeforeAnswer(.lag) }

    @Test("An overflow fallback drops a held pending error before encoding")
    func serverEndOverflow() async throws { try await serverEndBeforeAnswer(.overflowFallback) }

    @Test("A takeover drops a held pending error even after tombstone eviction")
    func serverEndTakeover() async throws { try await serverEndBeforeAnswer(.takeover) }

    private func serverEndBeforeAnswer(_ end: ServerEnd) async throws {
        let f = await makeFixture(failingResolver: true, takeover: end == .takeover)
        await f.adapter.setEndedSessionCapacityForTesting(1)
        try await f.join(s1, c1, as: "p1")
        let key = AdapterJobGates.freshKey()
        let held = HeldGate()
        defer { held.open(); AdapterJobGates.gate(key).open() }
        await f.adapter.installHolds(HoldRegistry.at(.actionResponse) { await held.arrive() })
        try await sendReturning(f, "A", AdapterJobHeldAction(key: key), from: s1)
        try await bounded("resolver started") { await AdapterJobGates.gate(key).waitUntilArrived() }
        AdapterJobGates.gate(key).open()
        try await bounded("failed result held") { await held.waitUntilArrived() }
        try await bounded("resolver retired") { await f.keeper.waitForActionJobsForTesting() }
        let baseline = await f.answers(for: s1)
        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        switch end {
        case .lag:
            await f.adapter.endAndCloseSessionForTesting(s1, code: 4010)
            #expect(await f.adapter.hasEndMarker(s1))
        case .overflowFallback:
            await f.adapter.parkFullQueue(s1)
            try await sendReturning(f, "overflow", AdapterJobPlainAction(amount: 1), from: s1)
            #expect(await f.adapter.inboundOverflowClosures == 1)
            #expect(await !f.adapter.hasEndMarker(s1))
        case .takeover:
            try await f.join(SessionID("replacement"), c1, as: "p1")
            #expect(await f.adapter.hasEndMarker(s1))
            await f.adapter.endAndCloseSessionForTesting(SessionID("another"), code: 4010)
            #expect(await f.adapter.actionTablesEmpty(), "the old answer is still held outside the actor")
            #expect(await !f.adapter.hasEndMarker(s1), "the superseded session's marker was evicted")
        }
        held.open()
        try await bounded("held error retired") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        // A takeover retires the request before flush. Only the other two reach the consumer.
        #expect(await f.adapter.staleActionAnswersDropped == (end == .takeover ? 0 : 1))
        #expect(!f.adapter.outputGate.isClosed)
        #expect(await f.answers(for: s1) == baseline)
        #expect(await f.adapter.actionTablesEmpty())
    }
    #endif

    @Test("M2-7 control: encoding a current unencodable ACK closes the output gate")
    func currentUnencodableAck() async throws {
        let f = try await UntypedPayloadLand.make(makeUntypedResponseLand(), encoding: .json)
        try await bounded("current reply") { try await f.sendUnencodableAction(requestID: "C") }
        #expect(f.adapter.outputGate.isClosed)
    }

    @Test("M2-7: a stale successful intake skips encoding an unencodable ACK")
    func staleUnencodableAck() async throws {
        // A tick land's immediate ACK carries no handler payload. A tickless intake
        // returns the handler's response, so its encoding fault is observable.
        let f = try await UntypedPayloadLand.make(makeUntypedResponseLand(), encoding: .json)
        let submitted = HeldGate()
        defer { submitted.open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let sending = Task { try await f.sendUnencodableAction(requestID: "C") }
        try await bounded("submitted") { await submitted.waitUntilArrived() }
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        submitted.open()
        try await bounded("send") { try await sending.value }
        #expect(!f.adapter.outputGate.isClosed)
        #expect(await f.adapter.actionTablesEmpty())
    }

    @Test("M2-2: a stale pending answer whose error reply can't encode is dropped, and the land doesn't fail")
    func pendingStaleAnswerEncodeFaultDoesntFailTheLand() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let a = AdapterJobGates.freshKey()
        let answerHold = HeldGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) {
            await answerHold.arrive()
        }.hook)
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("A's resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        try await bounded("A's answer is held") { await answerHold.waitUntilArrived() }
        #expect(await f.keeper.actionJobCountsForTesting().slots == 0, "the held worker already read the slot")
        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        let before = await f.adapter.actionResponsesFinishedForTesting()
        #expect(before == 0, "M2-9: retirement alone cannot finish the answer")
        answerHold.open()
        try await bounded("A's answer finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.adapter.actionResponsesFinishedForTesting() == before + 1)
        #expect(!f.adapter.outputGate.isClosed, "a stale answer's encode failure failed the land")
        AdapterJobGates.gate(a).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
    }
}

extension TransportAdapterActionJobTests {
    @Test("M2-5: shutdown rejects a pending action and its slot is consumed")
    func pendingAtTeardown() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let answer = HeldGate()
        defer { answer.open() }
        await f.adapter.installHolds(HoldRegistry.at(.actionResponse) { await answer.arrive() })
        let a = AdapterJobGates.freshKey()
        defer { AdapterJobGates.gate(a).open() }
        try await sendReturning(f, "A", AdapterJobHeldAction(key: a), from: s1)
        try await bounded("resolver") { await AdapterJobGates.gate(a).waitUntilArrived() }
        // A submitted await may still be waiting to start. Shut down only once the
        // keeper has the reader whose rejection this row observes.
        let sequence = try #require(await f.adapter.pendingSequence(s1))
        let parked = await f.keeper.watchActionSlotForTesting(sequence, waiter: true)
        try await bounded("pending answer reader parked") {
            var iterator = parked.makeAsyncIterator()
            #expect(await iterator.next() != nil)
        }
        #if DEBUG
        await f.adapter.recordOutboundInputForTesting()
        #endif
        try await bounded("shutdown while held") { await f.keeper.forceShutdown() }
        try await bounded("rejection after slot read") { await answer.waitUntilArrived() }
        #expect(await f.adapter.teardownTicketEnds == 1)
        AdapterJobGates.gate(a).open()
        try await bounded("jobs") { await f.keeper.waitForActionJobsForTesting() }
        answer.open()
        try await bounded("answer") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #if DEBUG
        // The writer has finished. Observe the adapter's enqueue attempt at its input
        // boundary, before the finished writer drops the frame.
        let frames = await f.adapter.outboundInputForTesting?[s1] ?? []
        let rejections = frames.compactMap { frame -> String? in
            guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame.data),
                  case .error(let payload) = message.payload else { return nil }
            return payload.details?["requestID"]?.base as? String
        }
        #expect(rejections == ["A"])
        #endif
        #expect(await f.adapter.actionTablesEmpty())
        let counts = await f.keeper.actionJobCountsForTesting()
        #expect(counts == (jobs: 0, slots: 0, started: 1))
    }
}

#if DEBUG
/// #1312: what happens to an action's answer between the step that decides it and its flush.
extension TransportAdapterActionJobTests {
    /// Waits for `condition` while the domain's delivery is held. A core's settle waiters are
    /// re-checked in a batch of that same delivery, so a held domain wakes none of them.
    private func reachedBehindHeldDelivery(_ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        await withinHangBound {
            while await !condition(), !Task.isCancelled {
                await Task.yield() // wall-clock: not time: held delivery wakes no waiter, so there is no event to await; bounded, and a passing run leaves at once
            }
        }
    }

    /// Sends `requestID` and lets its result step while the domain holds an earlier, empty batch:
    /// the answer is decided, and its flush waits. Opening the gate delivers.
    private func decideAnswerBehindHeldDelivery(_ f: Fixture, _ requestID: String) async throws -> TestGate {
        let key = AdapterJobGates.freshKey()
        let result = HeldGate(), delivery = TestGate()
        defer { result.open(); AdapterJobGates.gate(key).open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) { await result.arrive() }.hook)
        try await sendReturning(f, requestID, AdapterJobHeldAction(key: key), from: s1)
        AdapterJobGates.gate(key).open()
        try await bounded("the result is held") { await result.waitUntilArrived() }
        await f.adapter.waitForOutboundIdleForTesting()
        await f.keeper.domain.holdNextDequeueForTesting { await delivery.arrive() }
        await f.keeper.domain.enqueueHeldBatch {}
        try #require(await delivery.waitForArrivals(1))
        result.open()
        // The step that decides the answer retires the action.
        let decided = await reachedBehindHeldDelivery { await f.adapter.actionTablesEmpty() }
        if !decided { delivery.open() }
        try #require(decided, "the answer was never decided")
        #expect(await f.keeper.domain.deferredWork.count == 2, "the answer waits behind the held batch")
        return delivery
    }

    /// The session closes through the overflow fallback, which closes its inbound without an end
    /// marker, so only the flush's own read stops the frame. Mutant: drop the read of
    /// `actionOutboundEnded` in `flushActionAnswer`. The answer that encodes goes out; the one that
    /// doesn't fails the land for a session that is gone.
    @Test("An answer decided before an overflow fallback closes its session, and flushed after, isn't sent", arguments: [true, false])
    func answerFlushedAfterOverflowFallback(encodes: Bool) async throws {
        let f = await makeFixture(failingResolver: !encodes)
        try await f.join(s1, c1, as: "p1")
        let baseline = await f.answers(for: s1)
        let delivery = try await decideAnswerBehindHeldDelivery(f, "A")
        defer { delivery.open() }

        await f.adapter.setErrorReplyEncodingFaultForTesting(true)
        await f.adapter.parkFullQueue(s1)
        try await sendReturning(f, "overflow", AdapterJobPlainAction(amount: 1), from: s1)
        #expect(await f.adapter.inboundOverflowClosures == 1)
        #expect(await f.adapter.isInboundClosed(s1))
        #expect(await !f.adapter.hasEndMarker(s1), "enqueue's own check of ended sessions doesn't cover this close")
        if encodes { await f.adapter.setErrorReplyEncodingFaultForTesting(false) }

        delivery.open()
        await f.keeper.domain.waitForDelivery()
        #expect(await f.answers(for: s1) == baseline)
        #expect(await f.adapter.staleActionAnswersDropped == 1)
        #expect(!f.adapter.outputGate.isClosed, "the land goes on")
    }

    /// P-FIFO. The old connection's answer is the batch being delivered when the session
    /// disconnects and its ID comes back as generation 2. Delivery is strict FIFO, so the answer
    /// flushes before the new admission, while the session is still marked ended, and is dropped.
    /// Mutant: let later batches pass the answer's (`TurnDomain.continueDelivery` clears `held`
    /// and `scheduled` before its hold, for this row's second hold only): the new connection is admitted first and gets "old@2".
    @Test("P-FIFO: an old connection's answer never reaches the next connection of its session ID")
    func oldAnswerFlushesBeforeTheNextAdmission() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1", connectionGeneration: 1)
        let earlier = try await decideAnswerBehindHeldDelivery(f, "old")
        let answer = TestGate()
        defer { earlier.open(); answer.open() }
        // The next batch dequeued is the answer's own.
        await f.keeper.domain.holdNextDequeueForTesting { await answer.arrive() }
        earlier.open()
        try #require(await answer.waitForArrivals(1))

        let admitted = EventLog(), s1 = s1, c1 = c1
        let next = Task {
            await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
            try await f.join(s1, c1, as: "p1", connectionGeneration: 2)
            admitted.append("admitted")
            try await f.send("new", AdapterJobPlainAction(amount: 1), from: s1)
        }
        // Either the disconnect's own batches wait behind the answer (strict FIFO), or they pass
        // it and the next connection is admitted (the mutant).
        try #require(await reachedBehindHeldDelivery {
            if await f.keeper.domain.deferredWork.count >= 2 { return true }
            return !admitted.events.isEmpty
        })
        answer.open()
        try await bounded("the reconnect and its action") { try await next.value }
        await f.adapter.waitForOutboundIdleForTesting()
        let sent = await f.transport.stampedResponses(), dropped = await f.adapter.staleActionAnswersDropped
        #expect(sent == ["new@2"])
        #expect(dropped == 1)
    }

    /// `.actionResponse` is reached once by each reader of a pending answer, so its arrivals count
    /// the readers. Mutant: request `.actionAwait` twice in `.actionSubmitted`.
    @Test("A pending action has exactly one reader, also when its connection ended during the submit", arguments: [false, true])
    func oneReaderPerPendingAction(endsDuringSubmit: Bool) async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let readers = HoldRegistry<TransportAdapterHoldPoint>()
        await f.adapter.installHolds(readers.hook)
        let key = AdapterJobGates.freshKey(), submitted = HeldGate(), s1 = s1
        defer { submitted.open(); AdapterJobGates.gate(key).open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: key), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        if endsDuringSubmit { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        submitted.open()
        try await bounded("the send") { try await sending.value }
        AdapterJobGates.gate(key).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        let settled = await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle()
        #expect(settled.isSettled, "\(settled)")
        #expect(readers.arrivalCount(at: .actionResponse) == 1)
        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 1))
        #expect(await f.answers(for: s1) == (endsDuringSubmit ? [] : ["A"]))
    }

    /// After a pending action's end, once its delivery is let through: its one reader ran, read
    /// the keeper's slot, and nobody got an answer.
    private func expectReadOnceAndUnanswered(_ f: Fixture, _ readers: HoldRegistry<TransportAdapterHoldPoint>) async throws {
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        let settled = await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle()
        #expect(settled.isSettled, "\(settled)")
        #expect(readers.arrivalCount(at: .actionResponse) == 1, "the reader's launch was lost, or repeated")
        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 1), "the job's slot was never read")
        #expect(await f.transport.answers(for: s1) == [], "an answer reached the closed session")
    }

    /// #1729: the session's disconnect decides while the submit is on its way back, and both
    /// steps' products wait behind a held batch. The submission's step files the reader and ends
    /// the action's key, so the reader's request is closed by the time its launch is published.
    /// The launch must still run: only the reader takes the keeper's slot.
    /// Mutant: `TurnActor.drainProducts` skips a deferred launch whose request has closed, as it
    /// does a follow-up's gate. No reader runs, and the slot stays.
    @Test("A disconnect while a submit returns into a deferred batch: the action's reader still runs once, and nobody is answered")
    func disconnectDuringSubmitWithDeferredLaunch() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let readers = HoldRegistry<TransportAdapterHoldPoint>()
        await f.adapter.installHolds(readers.hook)
        let key = AdapterJobGates.freshKey(), submitted = HeldGate(), delivery = TestGate(), s1 = s1, c1 = c1
        defer { submitted.open(); delivery.open(); AdapterJobGates.gate(key).open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: key), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        await f.adapter.waitForOutboundIdleForTesting()
        await f.keeper.domain.holdNextDequeueForTesting { await delivery.arrive() }
        await f.keeper.domain.enqueueHeldBatch {}
        try #require(await delivery.waitForArrivals(1))

        let ending = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await reachedBehindHeldDelivery { await f.adapter.connectionEndedWhileSubmitting(s1) },
                     "the disconnect never marked the submitting action")
        submitted.open()
        try #require(await reachedBehindHeldDelivery { await f.adapter.actionTablesEmpty() }, "the submission never stepped")
        #expect(readers.arrivalCount(at: .actionResponse) == 0, "control: the reader's launch isn't deferred")

        delivery.open()
        try await bounded("the disconnect") { await ending.value }
        try await bounded("the send") { try await sending.value }
        AdapterJobGates.gate(key).open()
        try await expectReadOnceAndUnanswered(f, readers)
    }

    /// #1729: the submission stepped first, and its reader's launch waits behind more batches
    /// than one drain runs. The drain stops at its cap and goes on in a job of its own; there
    /// the launch's batch is taken from the queue and held, and the disconnect ends the action.
    /// Mutant: `DomainDelivery.drain` schedules no next drain when it stopped at the cap: what is
    /// queued past it is never delivered.
    @Test("An end before the launch, with the launch held past the drain's cap: the action's reader still runs once, and nobody is answered")
    func endBeforeALaunchPastTheDrainCap() async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let readers = HoldRegistry<TransportAdapterHoldPoint>()
        await f.adapter.installHolds(readers.hook)
        let key = AdapterJobGates.freshKey(), submitted = HeldGate(), s1 = s1, c1 = c1
        let delivery = TestGate(), launch = TestGate()
        defer { submitted.open(); delivery.open(); launch.open(); AdapterJobGates.gate(key).open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: key), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        await f.adapter.waitForOutboundIdleForTesting()
        await f.keeper.domain.holdNextDequeueForTesting { await delivery.arrive() }
        await f.keeper.domain.enqueueHeldBatch {}
        try #require(await delivery.waitForArrivals(1))
        // One whole drain of batches. The last one holds the dequeue after it: the launch's.
        let backlog = await f.keeper.domain.enqueueFullDrainForTesting(thenHold: { await launch.arrive() })
        submitted.open()
        try #require(await reachedBehindHeldDelivery { await f.adapter.pendingActionCountForTesting(s1) == 1 }, "the submission never stepped")
        #expect(await f.keeper.domain.deferredWork.count == backlog + 2, "control: the launch isn't the first batch past the cap")
        delivery.open()
        try #require(await launch.waitForArrivals(1), "the launch past the drain's cap was never delivered")

        let ending = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await reachedBehindHeldDelivery { await f.adapter.actionTablesEmpty() }, "the disconnect never ended the action")
        #expect(readers.arrivalCount(at: .actionResponse) == 0, "control: the reader was launched before the end")

        launch.open()
        try await bounded("the disconnect") { await ending.value }
        try await bounded("the send") { try await sending.value }
        AdapterJobGates.gate(key).open()
        try await expectReadOnceAndUnanswered(f, readers)
    }
}
#endif

extension TransportAdapterActionJobTests {
    /// #1729: the first connection ends twice (its close and a late duplicate) with its action's
    /// resolver held, and its session ID comes back as generation 2 with a pending action of its
    /// own. The old action's outcome is held until then. Two mutants, one for each end:
    /// - the first: `retireActionsForDisconnect` neither marks nor retires. The old outcome goes to
    ///   the new connection as "error:old", since the session is open again;
    /// - the second, when it arrives after the reconnect: `AdapterSessions.isOlderConnection`
    ///   doesn't compare it with the bound generation. It ends the new connection, and "new" is
    ///   never answered.
    @Test("A connection ended twice with its resolver held, then a reconnect on its session ID: only the new action is answered, once",
          arguments: [false, true])
    func doubleEndThenReconnectOnTheSameID(secondEndAfterReconnect: Bool) async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1", connectionGeneration: 1)
        let old = AdapterJobGates.freshKey(), new = AdapterJobGates.freshKey()
        let outcome = HeldGate()
        defer { outcome.open(); AdapterJobGates.gate(old).open(); AdapterJobGates.gate(new).open() }
        // Only the first outcome (the old action's) is held.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) {
            await outcome.arrive()
        }.hook)
        try await sendReturning(f, "old", AdapterJobHeldAction(key: old), from: s1)
        try await bounded("the old resolver") { await AdapterJobGates.gate(old).waitUntilArrived() }

        await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1)
        try await bounded("the old outcome is held") { await outcome.waitUntilArrived() }
        if !secondEndAfterReconnect { await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1) }
        try await f.join(s1, c1, as: "p1", connectionGeneration: 2)
        try await sendReturning(f, "new", AdapterJobHeldAction(key: new), from: s1)
        try await bounded("the new resolver") { await AdapterJobGates.gate(new).waitUntilArrived() }
        if secondEndAfterReconnect { await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1) }
        #expect(await f.adapter.pendingActionCountForTesting(s1) == 1, "the session's pending actions aren't the new one alone")

        outcome.open()
        try await bounded("the old outcome finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(1) }
        #expect(await f.answers(for: s1) == [], "the new connection got the old one's answer")
        AdapterJobGates.gate(old).open()
        AdapterJobGates.gate(new).open()
        try await bounded("the new outcome finishes") { await f.adapter.waitForActionResponsesFinishedForTesting(2) }
        #expect(await f.answers(for: s1) == ["new"])
        #expect(await f.transport.stampedResponses() == ["new@2"])
        #expect(await f.adapter.actionTablesEmpty())
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 2))
    }
}

#if !DEBUG
extension TransportAdapterActionJobTests {
    /// #1729: a pending submission steps with its action's key dead, so its reader can't be filed.
    /// No order of events does that, so the test drops the key from the core by hand, and only in
    /// release: a debug build stops at the assertion. The keeper's slot stays unread, as nothing
    /// is left to read it. Mutant: return without the answer, or without retiring the action.
    @Test("Release: a pending action whose reader can't be filed answers its client with one failure and leaves no record",
          arguments: [false, true])
    func unfiledReaderAnswersWithAFailure(connectionEnded: Bool) async throws {
        let f = await makeFixture()
        try await f.join(s1, c1, as: "p1")
        let readers = HoldRegistry<TransportAdapterHoldPoint>()
        await f.adapter.installHolds(readers.hook)
        let key = AdapterJobGates.freshKey(), submitted = HeldGate(), s1 = s1
        defer { submitted.open(); AdapterJobGates.gate(key).open() }
        await f.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await submitted.arrive() })
        let sending = Task { try await f.send("A", AdapterJobHeldAction(key: key), from: s1) }
        try await bounded("A's submit returns") { await submitted.waitUntilArrived() }
        let ids = await f.adapter.actionIDs(of: s1)
        try #require(ids.count == 1, "control: A isn't the session's one action")
        if connectionEnded { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await f.adapter.dropKeyKeepingItsRequestsForTesting(.action(ids[0])), "control: A's key wasn't live")

        submitted.open()
        try await bounded("the send") { try await sending.value }
        #expect(await f.answers(for: s1) == (connectionEnded ? [] : ["error:A"]))
        #expect(await f.adapter.staleActionAnswersDropped == 0, "the step answered an ended connection")
        #expect(await f.adapter.actionTablesEmpty(), "the action's record was left over")
        #expect(readers.arrivalCount(at: .actionResponse) == 0, "control: a reader was filed")
        AdapterJobGates.gate(key).open()
        try await bounded("the keeper's jobs") { await f.keeper.waitForActionJobsForTesting() }
        #expect(await f.answers(for: s1) == (connectionEnded ? [] : ["error:A"]), "a second answer")
    }
}
#endif
