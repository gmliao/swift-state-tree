// Probe P-B3-2 (#546 B3 plan rev 1): run once as a throwaway test in SwiftStateTurnsTests
// (`ZZB3HoldProbe.swift`, the `.out` says where and how), then deleted.
// (a) Is a hold exclusive, or a count? (b) Is a pinned `queue(behind:)` refused, and is it
// counted against the queue limit? (c) When a chain's hold ends between links, does a parked
// input step in between, with the next link's request filed in the same step or in a later one?

import SwiftStateTurns
import Testing

@PlainData
@TurnMachine
struct B3HoldProbe {
    enum Input: Sendable {
        case hold(key: Int, tag: Int)          // a request holding .k(key) until its worker returns
        case work(key: Int, n: Int)            // normal, waits for .k(key)
        case pin(key: Int, count: Int)         // queues `count` works behind .k(key) (pinned)
        case done(key: Int, tag: Int, refileSameStep: Bool)
        case refile(key: Int, tag: Int)        // a later step that files the next link's request
    }
    enum Effect: Sendable { case slow(key: Int, tag: Int, refileSameStep: Bool) }
    @TurnKey
    enum Key: Hashable, Sendable { case k(Int) }
    typealias Output = Never
    typealias Reply = Int

    var log: [String] = []
    var refileSameStep: Bool = true

    func inputPolicy(for input: Input) -> InputPolicy<Key> {
        switch input {
        case .work(let key, _): .normal(waitsFor: .k(key), belongsTo: nil)
        case .hold, .pin, .done, .refile: .normal(waitsFor: nil, belongsTo: nil)
        }
    }

    mutating func file(_ key: Int, _ tag: Int, _ turn: inout Turn<B3HoldProbe>) {
        let hold = Hold.untilWorkerReturns(Key.k(key), deadline: .seconds(600))
        let id = turn.request(.slow(key: key, tag: tag, refileSameStep: refileSameStep), for: .k(key), holding: hold)
        log.append("file k\(key) tag\(tag) -> \(id.map { "\($0)" } ?? "nil")")
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<B3HoldProbe>) {
        switch input {
        case .hold(let key, let tag):
            if !turn.isLive(.k(key)) { turn.start(.k(key)) }
            file(key, tag, &turn)
        case .work(let key, let n):
            log.append("step work(k\(key),\(n))")
            if let caller = turn.input { turn.reply(to: caller, .success(n)) }
        case .pin(let key, let count):
            for n in 0 ..< count {
                let queued = turn.queue(.work(key: key, n: 100 + n), behind: .k(key))
                log.append("pin k\(key) #\(n) queued=\(queued)")
            }
        case .done(let key, let tag, let same):
            log.append("step done(k\(key) tag\(tag))")
            // The chain's next link: its request filed in this completion step, or not.
            if tag == 1 {
                if same { file(key, 2, &turn) } else { log.append("next link deferred") }
            }
        case .refile(let key, let tag):
            file(key, tag, &turn)
        }
    }
}

actor B3HoldProbeActor: TurnActor {
    let core: TurnCore<B3HoldProbe>
    nonisolated let fixture: Fixture

    init(fixture: Fixture, queueLimit: Int, refileSameStep: Bool = true) {
        self.fixture = fixture
        var machine = B3HoldProbe()
        machine.refileSameStep = refileSameStep
        core = TurnCore(machine, queueLimit: queueLimit, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: B3HoldProbe.Effect) async -> B3HoldProbe.Input? {
        switch effect {
        case .slow(let key, let tag, let same):
            fixture.open("at k\(key)t\(tag)")
            await fixture.wait("k\(key)t\(tag)")
            return .done(key: key, tag: tag, refileSameStep: same)
        }
    }

    func flush(_ outputs: consuming [Never]) {}
    var log: [String] { core.read { $0.log } }
    var stats: TurnStats { core.stats }
}

@Suite("ZZ B3 hold probe (throwaway)", .timeLimit(.minutes(1)))
struct ZZB3HoldProbeTests {
    func settle(_ a: B3HoldProbeActor, count: Int) async {
        for _ in 0 ..< 400 {
            if await a.log.count >= count { return }
            await Task.yield()
        }
    }

    @Test("P-B3-2 (a): two requests hold one key at once; a parked input waits for both")
    func holdIsACount() async throws {
        let f = Fixture()
        let a = B3HoldProbeActor(fixture: f, queueLimit: 8)
        await a.send(.hold(key: 1, tag: 1))
        try #require(await f.reach("at k1t1"))
        await a.send(.hold(key: 1, tag: 7))
        try #require(await f.reach("at k1t7"))
        print("P-B3-2a log after two holds: \(await a.log)")
        print("P-B3-2a stats: heldKeys=\(await a.stats.heldKeys) openRequests=\(await a.stats.openRequests)")
        await a.send(.work(key: 1, n: 1))
        f.open("k1t7")
        await settle(a, count: 4)
        print("P-B3-2a log after the second holder returned: \(await a.log)")
        f.open("k1t1")
        f.open("k1t2")
        await settle(a, count: 7)
        print("P-B3-2a log after the first returned: \(await a.log)")
    }

    @Test("P-B3-2 (b): pinned queue(behind:) past the limit, and what it does to another key's input")
    func pinnedQueueCounts() async throws {
        let f = Fixture()
        let a = B3HoldProbeActor(fixture: f, queueLimit: 2)
        await a.send(.hold(key: 9, tag: 1))
        try #require(await f.reach("at k9t1"))
        await a.send(.hold(key: 1, tag: 5))
        try #require(await f.reach("at k1t5"))
        await a.send(.pin(key: 9, count: 3))
        print("P-B3-2b log after pinning 3 (limit 2): \(await a.log)")
        print("P-B3-2b stats: queued=\(await a.stats.queued)")
        do {
            let r = try await a.sendAndWait(.work(key: 1, n: 1), cancellation: .cancelsCall)
            print("P-B3-2b another key's parked input answered \(r)")
        } catch {
            print("P-B3-2b another key's parked input refused: \(error)")
        }
        f.open("k9t1"); f.open("k9t2"); f.open("k1t5")
        await settle(a, count: 9)
        print("P-B3-2b log at the end: \(await a.log)")
    }

    @Test("P-B3-2 (c): the hold between a chain's links, next request filed in the completion step or later", arguments: [true, false])
    func holdBetweenLinks(sameStep: Bool) async throws {
        let f = Fixture()
        let a = B3HoldProbeActor(fixture: f, queueLimit: 8, refileSameStep: sameStep)
        await a.send(.hold(key: 1, tag: 1))
        try #require(await f.reach("at k1t1"))
        await a.send(.work(key: 1, n: 1))
        f.open("k1t1")
        await settle(a, count: 3)
        if !sameStep { await a.send(.refile(key: 1, tag: 2)) }
        await settle(a, count: 4)
        print("P-B3-2c sameStep=\(sameStep) log: \(await a.log)")
        f.open("k1t2")
        await settle(a, count: 6)
        print("P-B3-2c sameStep=\(sameStep) log at the end: \(await a.log)")
    }
}
