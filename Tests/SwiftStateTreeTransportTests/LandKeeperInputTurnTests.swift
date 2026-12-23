// Tests/SwiftStateTreeTransportTests/LandKeeperInputTurnTests.swift
//
// In-turn sync on tickless lands: every entry point (action, client event, join, leave) runs as an
// input turn. One drain at a time, an ordered snapshot of at most `inputTurnBatchLimit` ready
// inputs per turn, per-input responses, a throwing input failing alone, and the sync-only turns that
// repair a failed plan or retry a deferred one.

import Foundation
import Logging
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

// MARK: - Land

@StateNodeBuilder
struct InputTurnTestState: StateNodeProtocol {
    @Sync(.broadcast) var total: Int = 0
    @Sync(.broadcast) var joined: Int = 0
    @Sync(.broadcast) var initialized: Int = 0
    init() {}
}

@Payload
struct InputTurnEvent: ServerEventPayload {
    let message: String
    init(message: String) {
        self.message = message
    }
}

/// Adds `amount`; `sync` requests a sync phase. A negative amount is added, then throws (a
/// partial write before the throw).
@Payload
struct InputTurnAddAction: ActionPayload {
    typealias Response = InputTurnAddResponse
    let amount: Int
    let sync: Bool
}

@Payload
struct InputTurnAddResponse: ResponsePayload {
    let amount: Int
}

@Payload
struct InputTurnBumpEvent: ClientEventPayload {
    let amount: Int
}

struct InputTurnHandlerError: Error {}

/// How many times a throwing bump (a negative amount) ran, by amount: tests run in parallel,
/// so each uses its own amount.
final class InputTurnEventRuns: @unchecked Sendable {
    static let shared = InputTurnEventRuns()
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]

    func increment(_ amount: Int) { lock.lock(); counts[amount, default: 0] += 1; lock.unlock() }
    func value(_ amount: Int) -> Int { lock.lock(); defer { lock.unlock() }; return counts[amount, default: 0] }
}

private func makeInputTurnLand() -> LandDefinition<InputTurnTestState> {
    Land("input-turn-test", using: InputTurnTestState.self) {
        ServerEvents { Register(InputTurnEvent.self) }
        ClientEvents { Register(InputTurnBumpEvent.self) }
        Lifetime {
            OnInitialize { state, _ in
                state.initialized = 1
            }
        }
        Rules {
            OnJoin { state, _ in
                state.joined += 1
            }
            OnLeave { state, _ in
                state.joined -= 1
            }
            HandleAction(InputTurnAddAction.self).validate { _, action, _ in
                Verdict {
                    // A negative amount is refused before anything is written (#586).
                    if action.amount < 0 {
                        throw InputTurnHandlerError()
                    }
                }
            } apply: { state, action, ctx in
                state.total += action.amount
                ctx.emitEvent(InputTurnEvent(message: "added-\(action.amount)"), to: .all)
                if action.sync {
                    ctx.requestSyncNow()
                }
                return InputTurnAddResponse(amount: action.amount)
            }
            HandleEvent(InputTurnBumpEvent.self).validate { _, event, _ in
                Verdict {
                    // A negative bump is refused (its validate runs are counted).
                    if event.amount < 0 {
                        InputTurnEventRuns.shared.increment(event.amount)
                        throw InputTurnHandlerError()
                    }
                }
            } apply: { state, event, _ in
                state.total += event.amount
            }
        }
    }
}

// MARK: - Helpers

/// Records frames per session.
private actor InputTurnTransport: Transport {
    var delegate: TransportDelegate?
    private var sent: [(target: SwiftStateTreeTransport.EventTarget, data: Data)] = []
    private(set) var closes: [(sessionID: SessionID, code: UInt16)] = []

    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        closes.append((sessionID, close.code))
    }

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}

    private struct TextWaiter {
        let id: Int
        let sessionID: SessionID
        let text: String
        let after: Int
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var textWaiters: [TextWaiter] = []
    private var nextWaiterID = 0

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append((target, message))
        resumeTextWaiters()
    }

    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates {
            sent.append((target, data))
        }
        resumeTextWaiters()
    }

    private func hasText(_ text: String, for sessionID: SessionID, after: Int) -> Bool {
        texts(for: sessionID).dropFirst(after).contains { $0.contains(text) }
    }

    private func resumeTextWaiters() {
        let ready = textWaiters.filter { hasText($0.text, for: $0.sessionID, after: $0.after) }
        textWaiters.removeAll { waiter in ready.contains { $0.id == waiter.id } }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }

    /// Returns once a frame for `sessionID` after the first `after` ones contains `text`: true when
    /// one does, false when none arrived within `testHangBound` (the code never sent it). Resumed
    /// by the send itself, not by polling.
    func waitForText(_ text: String, for sessionID: SessionID, after: Int = 0) async -> Bool {
        if hasText(text, for: sessionID, after: after) { return true }
        let id = nextWaiterID
        nextWaiterID += 1
        return await withCheckedContinuation { continuation in
            textWaiters.append(TextWaiter(id: id, sessionID: sessionID, text: text, after: after, continuation: continuation))
            Task { [weak self] in
                guard (try? await Task.sleep(for: testHangBound)) != nil else { return }
                await self?.expireTextWaiter(id)
            }
        }
    }

    private func expireTextWaiter(_ id: Int) {
        guard let index = textWaiters.firstIndex(where: { $0.id == id }) else { return }
        textWaiters.remove(at: index).continuation.resume(returning: false)
    }

    /// Frames for `sessionID`, as UTF-8 text (JSON encoding).
    func texts(for sessionID: SessionID) -> [String] {
        sent.compactMap { entry in
            if case .session(let id) = entry.target, id == sessionID { return String(decoding: entry.data, as: UTF8.self) }
            return nil
        }
    }
}

/// Blocks the calling thread until `condition` holds or `timeout` passes (inside a probe); false
/// when the bound was hit, which the caller fails the row on.
///
/// It blocks the keeper's cooperative-pool thread while it waits for a Task, which needs a
/// second pool thread: with one (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`) the bound is hit and
/// the row fails instead of going on without the input it needs (#1721; listed in
/// scripts/blocking-waits-baseline.txt). The keeper has no synchronous input post a probe could
/// use instead.
private func blockUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) -> Bool {
    let deadline = ContinuousClock.now + timeout
    // wall-clock: a keeper probe blocks its own thread; the late intake is logged only after the turn (#1304), so no event exists to wait on yet
    while !condition() && ContinuousClock.now < deadline {
        usleep(100)
    }
    return condition()
}

/// An ordered, thread-safe log.
private final class InputTurnLog: @unchecked Sendable {
    private struct Waiter {
        let id: Int
        let predicate: @Sendable ([String]) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }
    private let lock = NSLock()
    private var entries: [String] = []
    private var waiters: [Waiter] = []
    private var nextWaiterID = 0

    func append(_ entry: String) {
        let ready = lock.withLock { () -> [Waiter] in
            entries.append(entry)
            let ready = waiters.filter { $0.predicate(entries) }
            waiters.removeAll { waiter in ready.contains { $0.id == waiter.id } }
            return ready
        }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }

    /// Returns once `predicate` holds for the entries: true when it does, false when it never did
    /// within `testHangBound`. Resumed by the append that makes it hold, not by polling.
    func wait(until predicate: @escaping @Sendable ([String]) -> Bool) async -> Bool {
        let id = lock.withLock { () -> Int in
            defer { nextWaiterID += 1 }
            return nextWaiterID
        }
        // The hang guard: cancelled once the wait resolves, so a successful wait leaves no sleeper.
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: testHangBound)) != nil else { return }
            self?.expire(id)
        }
        let result = await withCheckedContinuation { continuation in
            let holds = lock.withLock { () -> Bool in
                if predicate(entries) { return true }
                waiters.append(Waiter(id: id, predicate: predicate, continuation: continuation))
                return false
            }
            if holds { continuation.resume(returning: true) }
        }
        timer.cancel()
        return result
    }

    private func expire(_ id: Int) {
        let waiter = lock.withLock { () -> Waiter? in
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: index)
        }
        waiter?.continuation.resume(returning: false)
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// Sizes of the input turns' batches, in turn order.
    var batchSizes: [Int] {
        snapshot.compactMap { $0.hasPrefix("input-batch-") ? Int($0.dropFirst("input-batch-".count)) : nil }
    }
}

/// Holds callers until released; counts the callers waiting.
private actor InputTurnGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = 0

    func wait() async {
        guard !isOpen else { return }
        waiting += 1
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// A thread-safe switch.
private final class InputTurnSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false

    func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

private struct InputTurnFixture {
    let keeper: LandKeeper<InputTurnTestState>
    let adapter: TransportAdapter
    let transport: InputTurnTransport
    let log = InputTurnLog()
    let session = SessionID("input-turn-session")
    let client = ClientID("input-turn-client")
    let player = PlayerID("input-turn-player")

    static func make(recording: Bool = false, logger: Logger? = nil) async throws -> InputTurnFixture {
        let transport = InputTurnTransport()
        let keeper = LandKeeper<InputTurnTestState>(
            definition: makeInputTurnLand(),
            initialState: InputTurnTestState(),
            enableLiveStateHashRecording: recording,
            autoStartLoops: false
        )
        let adapter = TransportAdapter(
            keeper: keeper,
            transport: transport,
            landID: "input-turn-test",
            logger: logger
        )
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let fixture = InputTurnFixture(keeper: keeper, adapter: adapter, transport: transport)
        let log = fixture.log
        await keeper.setInTurnProbeForTesting { log.append($0) }
        await adapter.onConnect(sessionID: fixture.session, clientID: fixture.client)
        try await simulateRouterJoin(
            adapter: adapter,
            keeper: keeper,
            sessionID: fixture.session,
            clientID: fixture.client,
            playerID: fixture.player
        )
        await adapter.waitForOutboundIdleForTesting()
        return fixture
    }

    @discardableResult
    func add(_ amount: Int, sync: Bool = false) async throws -> Int? {
        let response = try await keeper.handleActionEnvelope(
            ActionEnvelope(
                typeIdentifier: String(describing: InputTurnAddAction.self),
                payload: AnyCodable(InputTurnAddAction(amount: amount, sync: sync))
            ),
            playerID: player,
            clientID: client,
            sessionID: session
        )
        return (response.base as? InputTurnAddResponse)?.amount
    }

    /// Waits until a frame after the first `after` frames for the session contains `text`.
    func sendBump(_ amount: Int) async throws {
        try await keeper.handleClientEvent(
            AnyClientEvent(InputTurnBumpEvent(amount: amount)),
            playerID: player,
            clientID: client,
            sessionID: session
        )
    }

    /// Holds the inputs `start` sends at a freeze until `count` of them are held, then resumes:
    /// the core applies them in one batch (K2-3: the core takes no `.inputDrain` hold, and a
    /// resume releases the held inputs together). Returns `start`'s value and the batch sizes
    /// logged after the resume.
    func batchedBehindFreeze<T>(_ count: Int, generation: UInt64 = 1, _ start: () -> T) async throws -> (T, [Int]) {
        #expect(await keeper.debugFreeze(generation: generation, timeout: .seconds(2)))
        let held = ClosedGateProbeCounter(label: "input-held-frozen")
        await keeper.setInTurnProbeForTesting { [log] in log.append($0); held.probe($0) }
        let started = start()
        #expect(await held.wait(count: count), "inputs held by the freeze")
        let resumedAt = log.snapshot.count
        await keeper.debugResume(generation: generation)
        let sizes = { [log] in
            log.snapshot.dropFirst(resumedAt).compactMap { $0.hasPrefix("input-batch-") ? Int($0.dropFirst("input-batch-".count)) : nil }
        }
        return (started, sizes())
    }

    /// Returns whether a frame after the first `after` ones contains `text`, waiting for the send.
    func waitForFrame(containing text: String, after: Int = 0) async -> Bool {
        await transport.waitForText(text, for: session, after: after)
    }
}

// MARK: - Tests

@Suite(
    "In-turn sync: tickless input turns",
    .timeLimit(.minutes(2))
)
struct LandKeeperInputTurnTests {

    @Test("concurrent actions: each caller gets its own input's response")
    func perInputResponses() async throws {
        let f = try await InputTurnFixture.make()
        let results = try await withThrowingTaskGroup(of: (Int, Int?).self) { group in
            for amount in 1...20 {
                group.addTask { (amount, try await f.add(amount)) }
            }
            var collected: [(Int, Int?)] = []
            for try await result in group { collected.append(result) }
            return collected
        }
        #expect(results.count == 20)
        #expect(results.allSatisfy { $0.0 == $0.1 }, "responses: \(results)")
        #expect(await f.keeper.currentState().total == (1...20).reduce(0, +))
    }

    @Test("batching: every input turn applies at most inputTurnBatchLimit inputs; all inputs run once")
    func batchesAreBounded() async throws {
        let f = try await InputTurnFixture.make()
        let count = 150
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<count {
                group.addTask { try await f.add(1) }
            }
            try await group.waitForAll()
        }
        let sizes = f.log.batchSizes
        let limit = LandKeeper<InputTurnTestState>.inputTurnBatchLimit
        #expect(sizes.allSatisfy { $0 >= 1 && $0 <= limit }, "batch sizes: \(sizes)")
        #expect(sizes.reduce(0, +) == count + 1, "the join plus every action, once: \(sizes)")
        #expect(await f.keeper.currentState().total == count)
        #expect(await f.keeper.pendingItemSequencesForTesting().isEmpty)
    }

    @Test("an input arriving during a turn runs in the next turn of the same drain")
    func arrivalDuringTurnGoesToNextTurn() async throws {
        let f = try await InputTurnFixture.make()
        let spawned = InputTurnSwitch()
        let started = InputTurnSwitch()
        let late = InputTurnSwitch()
        let gaveUp = InputTurnSwitch()
        let log = f.log
        await f.keeper.setInTurnProbeForTesting { label in
            log.append(label)
            guard label == "turn-begin", !spawned.isOn else { return }
            spawned.set(true)
            Task {
                started.set(true)
                _ = try? await f.add(99)
                late.set(true)
            }
            // The task enqueues its job while this turn runs. Its arrival in the keeper's queue
            // can't be seen from here (an actor's job queue has no read), so the 5 ms after its
            // start stays, the row's one timing assumption: an input that arrives after the drain
            // fails "one drain", but one that arrives between its turns passes unnoticed.
            if !blockUntil({ started.isOn }) { gaveUp.set(true) }
            usleep(5_000)
        }
        let before = f.log.snapshot.count
        try await f.add(1)
        // The drain logs its end after it resumed the waiters: wait for an end after the last batch.
        func drainEnded() -> Bool {
            let entries = f.log.snapshot.dropFirst(before)
            guard let end = entries.lastIndex(of: "input-drain-end") else { return false }
            return !entries[end...].contains { $0.hasPrefix("input-batch-") }
        }
        for _ in 0..<400 where !(late.isOn && drainEnded()) {
            // wall-clock: the late intake has no off-keeper event to wait on (#1304); bounded by 400 rounds
            try await safeTaskSleep(for: .milliseconds(5))
        }
        #expect(!gaveUp.isOn, "the late input's task never started while the turn ran: it needs a second pool thread (#1721)")
        #expect(started.isOn && late.isOn)
        let entries = Array(f.log.snapshot.dropFirst(before))
        let sizes = entries.compactMap { $0.hasPrefix("input-batch-") ? Int($0.dropFirst("input-batch-".count)) : nil }
        #expect(sizes == [1, 1], "the late input ran in its own, later turn: \(entries)")
        // The drain yields between turns, so the late input joins it instead of a new drain.
        #expect(entries.filter { $0 == "input-drain-end" }.count == 1, "one drain: \(entries)")
        #expect(await f.keeper.currentState().total == 100)
    }

    /// The 64-input cap on the core (K2-3; it replaces the actor's `otherJobsRunBetweenInputTurns`,
    /// which held `.inputDrain`). A batch that applied an input ends its step at
    /// `.awaitRecordTaken`, and the next batch comes in a later step, after `.recordTaken`: other
    /// work reaches the core between the two batches. The first batch's record is held at
    /// `.turnRecord` (its effect, off the core); a read of the queue then runs and sees the 10
    /// inputs of the second batch still queued, and the hold is released (#1089 r1, S-3: no
    /// sleep or busy wait inside a step).
    ///
    /// The freeze holds all the inputs, so the resume puts them in the queue in one step and one
    /// drain takes them as a batch of 64 and a batch of 10.
    @Test("the 64-input cap on the core: work reaches the core between a batch's step and the next batch")
    func otherJobsRunBetweenInputTurnsOnTheCore() async throws {
        let f = try await InputTurnFixture.make()
        let keeper = f.keeper
        let log = f.log
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        let limit = LandKeeper<InputTurnTestState>.inputTurnBatchLimit
        let count = limit + 10
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(30)))
        let firstBatch = InputTurnSwitch()
        let held = ClosedGateProbeCounter(label: "input-held-frozen")
        await keeper.setInTurnProbeForTesting { label in
            log.append(label)
            held.probe(label)
            if label == "input-batch-\(limit)" { firstBatch.set(true) }
        }
        // The first record after the first batch's step: that batch's.
        let record = TestGate(), first = FirstArrivalOnly()
        await keeper.installHolds(HoldRegistry.at(.turnRecord) {
            if firstBatch.isOn, first.isFirst() { await record.arrive() }
        })
        let actions = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<count {
                    group.addTask { _ = try await f.add(1) }
                }
                try await group.waitForAll()
            }
        }
        // Every input is held by the freeze before the resume.
        guard await held.wait(count: count) else {
            Issue.record("the freeze never held all \(count) inputs: \(held.seen)"); return
        }
        await keeper.debugResume(generation: 1)
        guard await record.waitForArrivals(1) else {
            Issue.record("the first batch's record never reached its hold"); record.open(); return
        }
        let seen = await keeper.pendingItemSequencesForTesting().count
        record.open()
        try await actions.value
        await keeper.installHolds(nil)

        #expect(log.batchSizes.suffix(2) == [limit, count - limit], "control: one drain, a batch of \(limit) then \(count - limit): \(log.batchSizes)")
        #expect(seen == count - limit, "the read ran between the two batches (it saw \(count - limit) inputs queued), not after both (it saw \(seen))")
        #expect(await keeper.currentState().total == count)
    }

    @Test("a throwing tickless client event's error reaches its caller once, and the event isn't run again (#55)")
    func throwingClientEventFailsItsCallerOnce() async throws {
        let f = try await InputTurnFixture.make()
        let runs = InputTurnEventRuns.shared
        let bad = -11
        let before = await f.keeper.currentState().total
        // Bounded (Review r3 on #1074): each input is awaited at most the hang bound.
        guard case let .finished(.success(thrown)) = await raceDeadline(.seconds(10), { () async -> Bool in
            do { try await f.sendBump(bad); return false } catch { return error is InputTurnHandlerError }
        }) else {
            Issue.record("the throwing event never returned"); return
        }
        #expect(thrown, "the event's handler error didn't reach its caller")
        #expect(runs.value(bad) == 1)
        // A later input's turn doesn't run the failed event again.
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { () async -> Bool in
            do { try await f.sendBump(2); try await f.add(1); return true } catch { return false }
        }) else {
            Issue.record("the later inputs never returned, or threw"); return
        }
        #expect(runs.value(bad) == 1, "the failed event ran again")
        #expect(await f.keeper.currentState().total == before + 3)
        #expect(await f.keeper.pendingItemSequencesForTesting().isEmpty)
    }

    @Test("a client event the closing land rejects is logged below error level and sends no error frame")
    func rejectedClientEventSendsNoErrorFrame() async throws {
        let records = InputTurnLogRecords()
        let f = try await InputTurnFixture.make(logger: Logger(label: "input-turn-test") { _ in
            InputTurnRecordingLogHandler(records: records)
        })
        // The event waits at the freeze; the drain then rejects it with `landClosed`.
        #expect(await f.keeper.debugFreeze(generation: 1, timeout: .seconds(1)))
        let (heldInputs, held) = AsyncStream.makeStream(of: Void.self)
        var heldIterator = heldInputs.makeAsyncIterator()
        await f.keeper.setInTurnProbeForTesting { label in
            if label == "input-held-frozen" { held.yield() }
        }
        let framesBefore = await f.transport.texts(for: f.session).count
        let message = TransportMessage.event(event: .fromClient(event: AnyClientEvent(InputTurnBumpEvent(amount: 4))))
        let data = try JSONEncoder().encode(message)
        let adapter = f.adapter
        let session = f.session
        let sender = Task { await adapter.onMessage(data, from: session) }
        _ = await heldIterator.next()
        await f.keeper.forceShutdown()
        await sender.value
        await f.adapter.waitForOutboundIdleForTesting()

        let after = await f.transport.texts(for: f.session).dropFirst(framesBefore)
        #expect(!after.contains(where: { $0.contains(ErrorCode.eventHandlerError.rawValue) }),
                "a rejected event sent an error frame: \(Array(after))")
        let rejected = records.all.filter { $0.message == "Client event rejected" }
        #expect(rejected.count == 1 && rejected.allSatisfy { $0.level < .error },
                "records: \(records.all)")
        #expect(!records.all.contains(where: { $0.level >= .error }), "records: \(records.all)")
    }

    @Test("every tickless entry point runs as an input turn: join, action, client event, leave")
    func everyEntryPointIsATurn() async throws {
        let f = try await InputTurnFixture.make()
        #expect(await f.keeper.currentState().initialized == 1, "OnInitialize ran")
        #expect(await f.keeper.currentState().joined == 1)
        #expect(f.log.batchSizes == [1], "the join was a turn: \(f.log.snapshot)")

        try await f.add(2)
        try await f.keeper.handleClientEvent(
            AnyClientEvent(InputTurnBumpEvent(amount: 3)),
            playerID: f.player,
            clientID: f.client,
            sessionID: f.session
        )
        // A tickless land's `handleClientEvent` returns once the handler ran.
        #expect(await f.keeper.currentState().total == 5)
        try await f.keeper.leave(playerID: f.player, clientID: f.client)
        #expect(await f.keeper.currentState().joined == 0)
        #expect(f.log.batchSizes.count == 4, "join, action, client event, leave: \(f.log.snapshot)")
    }

    @Test("a throwing input fails alone: its caller's error, nothing pending, the inputs around it applied")
    func throwingInputFailsAlone() async throws {
        let f = try await InputTurnFixture.make()
        var errors = 0
        try await f.add(1)
        do { try await f.add(-5) } catch { errors += 1 }  // refused by validate, nothing written
        do { try await f.add(2) } catch { errors += 1 }   // -5 is not run again: this applies
        let pending = await f.keeper.pendingItemSequencesForTesting()
        let total = await f.keeper.currentState().total
        #expect(errors == 1, "only the throwing input's caller gets an error")
        #expect(pending.isEmpty, "the throwing input was removed; the one after it applied")
        // 1, then 2: -5 was refused before it wrote (#586).
        #expect(total == 3, "state \(total)")
    }

    @Test("a failed in-turn plan on a tickless land ends the land at its first throw (#535 row 15)")
    func failedPlanEndsTheLand() async throws {
        let f = try await InputTurnFixture.make()
        let failOnce = InputTurnSwitch()
        failOnce.set(true)
        await f.adapter.setSyncPlanFaultForTesting {
            if failOnce.isOn {
                failOnce.set(false)
                throw InputTurnHandlerError()
            }
        }
        let before = await f.transport.texts(for: f.session).count
        // The turn ends the land, so its caller gets landClosed, not the handler's outcome (#704).
        await #expect(throws: LandInputRejection.landClosed) { try await f.add(7, sync: true) }
        #expect(f.keeper.failure?.kind == .syncPlan, "failure \(String(describing: f.keeper.failure))")
        #expect(f.keeper.failure?.position.stage == .syncPhase)
        #expect(f.keeper.destructionCause == .failed)
        await f.keeper.waitUntilDrained()
        #expect(await f.transport.closes.map(\.code) == [SessionClose.Code.landFailed], "the session closed with 4016")
        // The turn's event went out before its sync phase; no state frame did.
        let after = await f.transport.texts(for: f.session).dropFirst(before)
        #expect(!after.contains { $0.contains("/total") }, "no state frame from the failed plan: \(after)")
        // Intake is closed: a later input is refused.
        await #expect(throws: (any Error).self) { try await f.add(1, sync: true) }
    }

    /// The core's version of `clientEventsInOneDrainGetTheirOwnOutcomes` (K2-3): the three
    /// inputs are batched behind a freeze instead of an `.inputDrain` hold.
    @Test("client events applied in one batch each get their own outcome; no in-flight work is left behind (core)")
    func clientEventsInOneBatchGetTheirOwnOutcomes() async throws {
        let f = try await InputTurnFixture.make()
        let before = await f.keeper.currentState().total
        let ((failing, bump, add), _) = try await f.batchedBehindFreeze(3) {
            (Task { try await f.sendBump(-1) }, Task { try await f.sendBump(5) }, Task { try await f.add(2) })
        }
        await #expect(throws: InputTurnHandlerError.self) { try await failing.value }
        try await bump.value
        #expect(try await add.value == 2)
        #expect(f.log.snapshot.contains("input-batch-3"), "one batch applied the three: \(f.log.snapshot)")
        #expect(await f.keeper.currentState().total == before + 7)
        #expect(await withinHangBound { await f.keeper.waitForInFlightWorkForTesting() }, "in-flight work left behind by the events' callers")
        #expect(await f.keeper.debugInFlightWorkForTesting() == 0)
    }

    /// The core's version of `throwAfterInnocentInputInOneBatch` (K2-3): both inputs batched
    /// behind a freeze.
    @Test("a throw at P in a batch: the input before P succeeds, P fails and is removed (core)")
    func throwAfterInnocentInputInOneBatchOnTheCore() async throws {
        let f = try await InputTurnFixture.make()
        // Sent in order: the second waits until the first is held, so P is second in the batch.
        #expect(await f.keeper.debugFreeze(generation: 1, timeout: .seconds(2)))
        let before = f.log.snapshot.count
        let held = ClosedGateProbeCounter(label: "input-held-frozen")
        await f.keeper.setInTurnProbeForTesting { [log = f.log] in log.append($0); held.probe($0) }
        let first = Task { try await f.add(1) }
        #expect(await held.wait(count: 1))
        let poison = Task { try await f.add(-5) }
        #expect(await held.wait(count: 2))
        await f.keeper.debugResume(generation: 1)
        let firstResult = (try? await first.value) ?? nil
        var failed = false
        do { _ = try await poison.value } catch { failed = true }
        let pending = await f.keeper.pendingItemSequencesForTesting()
        let total = await f.keeper.currentState().total
        #expect(f.log.snapshot.dropFirst(before).contains("input-batch-2"), "one batch: \(f.log.snapshot.dropFirst(before))")
        #expect(firstResult == 1, "the input before P succeeds: \(String(describing: firstResult))")
        #expect(failed, "P's caller gets its error")
        #expect(pending.isEmpty, "P is removed, not left pending: \(pending)")
        // 1 only: P was refused before it wrote (#586).
        #expect(total == 1, "state \(total)")
    }

    @Test("freeze and resume interleaved with a deferred writer retry: the change still goes out once")
    func freezeResumeWithDeferredRetry() async throws {
        let f = try await InputTurnFixture.make()
        let pressured = InputTurnSwitch()
        pressured.set(true)
        await f.adapter.setWriterBackPressureOverrideForTesting { pressured.isOn }
        try await f.add(4, sync: true)
        #expect(await f.keeper.inTurnDeferredTurns == 1, "deferred; one retry waits for the drain")

        let freeze = try await f.adapter.debugFreeze()
        pressured.set(false)  // the retry runs while frozen: skipped, deferred to resume
        try await safeTaskSleep(for: .milliseconds(50))
        _ = await f.adapter.debugResume(freezeToken: freeze.freezeToken)
        #expect(await f.waitForFrame(containing: "added-4"), "the deferred event went out")
        let texts = await f.transport.texts(for: f.session)
        #expect(texts.filter { $0.contains("added-4") }.count == 1, "once: \(texts)")
        await f.adapter.waitForOutboundIdleForTesting()
    }

    @Test("recorder: several drains in one tick merge into that tick's frame without overwriting events")
    func drainsInOneTickMerge() async throws {
        let f = try await InputTurnFixture.make(recording: true)
        try await f.add(1)
        try await f.add(2)
        let recorder = try #require(await f.keeper.getReevaluationRecorder())
        let frames = await recorder.getAllFrames()
        #expect(Set(frames.map(\.tickId)).count == frames.count, "one frame per tick: \(frames.map(\.tickId))")
        let actions = frames.flatMap(\.actions).map(\.sequence)
        let events = frames.flatMap(\.serverEvents).map(\.typeIdentifier)
        #expect(actions.count == 2)
        #expect(events.count == 2, "both drains' server events kept: \(events)")
    }
}


/// Log records, in order (`InputTurnRecordingLogHandler`).
private final class InputTurnLogRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(level: Logger.Level, message: String)] = []

    func append(_ level: Logger.Level, _ message: String) {
        lock.withLock { records.append((level, message)) }
    }

    var all: [(level: Logger.Level, message: String)] {
        lock.withLock { records }
    }
}

/// Records every log call at any level.
private struct InputTurnRecordingLogHandler: LogHandler {
    let records: InputTurnLogRecords
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        records.append(level, message.description)
    }
}
