import Testing
@testable import SwiftStateTurns

/// Real synchronous crossings, with no hop between the post, question and observation.
actor NestedSibling: TurnActor, DomainMember {
    nonisolated let domain: TurnDomain
    nonisolated let mailbox: TurnMailbox<MailNote>?
    nonisolated let events: Fixture
    let core: TurnCore<MailboxMachine>

    init(_ domain: TurnDomain, _ events: Fixture, name: String = "B", cap: Int = 8, bound: Bool = true) {
        self.domain = domain
        self.events = events
        let core = TurnCore(MailboxMachine(), queueLimit: 16, maxReleasesPerBatch: cap,
                            clock: TestClock(fixture: events), mailboxCapacity: 2, mailCreditLimit: 1)
        core.onDiagnostic = { events.observe($0) }
        core.hooks.onResumeForTesting = { _ in events.record("resume " + name) }
        core.hooks.onContinuationJobForTesting = { events.record("job") }
        self.core = core
        #if DEBUG
        core.hooks.onContinuationLaunchForTesting = { events.record("launch") }
        #endif
        if bound { core.bind(to: domain) }
        mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: MailboxMachine.Effect) async -> MailboxMachine.Input? {
        await events.wait("finish")
        return nil
    }

    func flush(_ outputs: consuming [MailboxMachine.Output]) {
        for output in outputs {
            if case .note(let line) = output {
                events.record(line)
                events.open(line)
                if line == "first" && sendFromFirstFlush { send(.control([.note("callback")])) }
            }
        }
    }

    var sendFromFirstFlush = false
    var log: [String] { core.read { $0.log } }
    func observePark(_ name: String) {
        core.onDiagnostic = { [events] event in
            if case .queued = event { events.open(name) }
        }
    }

    var queued: Int { core.stats.queued }
    var jobs: Int { core.stats.continuationJobs }

    nonisolated func enter(_ body: (isolated NestedSibling) -> Void) {
        assumeIsolated(body)
    }

    func outer(_ body: @escaping @Sendable () -> Void, clean: Bool = false) {
        StepHooks.$duringStep.withValue(body) {
            if clean { _ = query(.nestedHook) }
            else { send(.control([.start(0), .hook, .note("A")])) }
        }
    }

    func outerReply(_ body: @escaping @Sendable () -> Void) async throws -> Int {
        try await StepHooks.$duringStep.withValue(body) {
            try await sendAndWait(.control([.start(0), .hook, .note("A"), .reply(1)]), cancellation: .ignoresCancel)
        }
    }
}

@Suite("Nested domain entries (#1625)")
struct NestedEntryTests {
    @Test("P1/P2 clean and dirty crossings preserve pending mail and publish after A", arguments: [false, true])
    func pending(clean: Bool) async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f, name: "A"), b = NestedSibling(d, f)
        await b.send(.control([.start(0)]))
        await a.outer({
            b.enter { actor in
                let budget = actor.core.mailBudget
                actor.core.hooks.onBeforeCloseCheckForTesting = { f.openCounted("close") }
                #expect(actor.post(MailNote("held", then: [.note("mail")])))
                let answered = actor.query(.ask("nested"))
                #expect(answered)
                actor.send(.control([.note("B")]))
                #expect(actor.log == ["answer nested"])
                #expect(actor.core.mailBudget == budget)
                #expect(f.count(of: "close") == 0)
                #expect(f.trace.isEmpty)
            }
        }, clean: clean)
        await f.reach("mail")
        #expect(await b.log == ["answer nested", "mail held"])
        #expect(f.trace == (clean ? ["B", "mail"] : ["A", "B", "mail"]))
        #if DEBUG
        #expect(f.count(of: "close") > 0)
        #endif
    }

    @Test("P7 committed sibling batches survive a later key end and keep encounter order")
    func products() async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f), c = NestedSibling(d, f)
        await a.outer {
            b.enter { $0.send(.control([.start(0), .note("first")])) }
            c.enter { $0.send(.control([.start(0), .note("middle")])) }
            b.enter { $0.send(.control([.end(0), .start(0), .note("last")])) }
            #expect(f.trace.isEmpty)
        }
        #expect(f.trace == ["A", "first", "middle", "last"])
    }

    @Test("P7a a capped release creates its job only after outer products", arguments: [1, 2])
    func capped(_ count: Int) async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f, cap: 1)
        await a.outer {
            b.enter { actor in
                actor.send(.control([.start(0)] + (1...count).map { .queueRelease(String($0)) }))
                #expect(actor.core.stats.continuationJobs == 0)
                #expect(actor.queued == count - 1)
                #expect(f.trace.isEmpty)
            }
        }
        await f.reach(String(count))
        #expect(await b.jobs == count - 1)
        #if DEBUG
        #expect(f.trace == (count == 1 ? ["A", "1"] : ["A", "1", "launch", "job", "2"]))
        #else
        #expect(f.trace == (count == 1 ? ["A", "1"] : ["A", "1", "job", "2"]))
        #endif
    }

    @Test("P7b publication of a released caller follows the outer reply", arguments: [false, true])
    func withdrawn(_ withdraw: Bool) async throws {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f, name: "A"), b = NestedSibling(d, f)
        let token = WithdrawToken()
        await b.send(.control([.start(1), .hold(gate: "work")]))
        defer { f.open("finish") }
        let call = Task { try await b.sendAndWait(.tokened("test", token), cancellation: .ignoresCancel) }
        await f.reach("park #1")
        if withdraw { token.withdraw() }
        #expect(await b.queued == 1)
        let result = try await a.outerReply {
            b.enter { $0.send(.control([.end(1)])) }
            #expect(f.trace.isEmpty)
        }
        #expect(result == 1)
        #expect(outcome(await boundedResult(call)) == (withdraw ? "withdrawn" : "success 7"))
        #expect(f.trace == ["A", "resume A", "resume B"])
        #expect(await b.log.contains("parked test") == !withdraw)
    }
    @Test("P2 explicit credit receive delivers only after the caller exits")
    func explicit() async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f)
        await b.send(.control([.start(0)]))
        await a.outer {
            b.enter { actor in
                let credit = actor.reserveMail()
                credit?.post(MailNote("credit", then: [.note("retire")]))
                let accepted = actor.checkedQuery(.ask("default"), in: d)
                #expect(accepted == true)
                #expect(actor.log == ["answer default"])
                let result = actor.receiveAndQuery(.ask("explicit"), in: d)
                #expect(result == true)
                #expect(actor.log == ["answer default", "mail credit", "answer explicit"])
                actor.afterDelivery { _ in f.record("mark removed") }
                #expect(f.trace.isEmpty)
            }
        }
        #expect(f.trace == ["A", "retire", "mark removed"])
    }

    @Test("P7 a one-batch drain fences callback and later work behind the tail")
    func boundedDrain() async {
        let d = TurnDomain(batchLimit: 1), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f)
        await a.outer {
            b.enter { actor in
                actor.sendFromFirstFlush = true
                actor.send(.control([.start(0), .note("first")]))
                actor.send(.control([.note("second")]))
            }
        }
        await b.send(.control([.note("fresh")]))
        await f.reach("fresh")
        await d.waitForDelivery()
        #expect(f.trace == ["A", "first", "second", "callback", "fresh"])
        #expect(await d.deferredWork.count == 0)
    }

    @Test("P8 a missing or foreign binding refuses before a pending take")
    func unbound() async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f, bound: false)
        await a.outer {
            b.enter { actor in
                #expect(actor.post(MailNote("kept")))
                let refused = actor.acceptsEntry(in: d, diagnoseOnly: true)
                #expect(!refused)
                #expect(actor.log.isEmpty)
                #expect(actor.mailbox?.isEmpty == false)
                actor.core.bind(to: d)
                let foreign = actor.acceptsEntry(in: TurnDomain(), diagnoseOnly: true)
                #expect(!foreign)
                let result = actor.receiveAndQuery(.ask("bound"), in: d)
                #expect(result == true)
                #expect(actor.log == ["mail kept", "answer bound"])
            }
        }
    }

    @Test("Nested mail recording and replay refuse even empty and explicit entries",
          arguments: [false, true], [false, true])
    func recording(replay: Bool, pending: Bool) async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f)
        await a.outer {
            b.enter { actor in
                let core = actor.core
                if replay {
                    core.replayMail([])
                    core.onReplayDivergence = { _ in f.openCounted("diverged") }
                } else {
                    core.onMailTaken = { _, _, _ in f.record("partial") }
                }
                if pending { _ = actor.post(MailNote("pending")) }
                let ordinal = core.nextOrdinal
                let ordinary = actor.checkedQuery(.ask("ordinary"), in: d)
                let explicit = actor.receiveAndQuery(.ask("explicit"), in: d)
                #expect(ordinary == nil && explicit == nil)
                #expect(core.nextOrdinal == ordinal)
                #expect(actor.log.isEmpty)
                #expect(actor.mailbox?.isEmpty == !pending)
                #expect(f.trace.isEmpty)
                #expect(actor.recordingInvalid == !replay)
                #expect(f.count(of: "diverged") == (replay ? 2 : 0))
            }
        }
    }
}

private actor BarrierOuter: TurnActor, DomainMember {
    nonisolated let domain: TurnDomain
    let core: TurnCore<BarrierMachine>
    let events: Fixture

    init(_ domain: TurnDomain, _ events: Fixture) {
        self.domain = domain
        self.events = events
        let core = TurnCore(BarrierMachine(), queueLimit: 8, maxReleasesPerBatch: 8, clock: TestClock(fixture: events))
        core.bind(to: domain)
        core.hooks.onResumeForTesting = { _ in events.record("answer") }
        self.core = core
    }

    @concurrent nonisolated func perform(_ effect: BarrierMachine.Effect) async -> BarrierMachine.Input? { nil }

    func flush(_ outputs: consuming [Int]) { events.record("barrier") }
}

extension NestedEntryTests {
    @Test("P1 a mail-less barrier hook owns the outer borrow through three levels")
    func barrier() async throws {
        let d = TurnDomain(), f = Fixture()
        let a = BarrierOuter(d, f), b = NestedSibling(d, f), c = NestedSibling(d, f)
        await a.send(.emitOnEnd)
        let answer = try await StepHooks.$duringStep.withValue({
            b.enter { second in
                second.outer {
                    c.enter { third in
                        third.send(.control([.start(0), .note("C")]))
                        #expect(f.trace.isEmpty)
                    }
                }
                #expect(f.trace.isEmpty)
            }
        }) {
            try await a.sendAndWait(.waitThenReply("k", payload: 7, timeoutSeconds: 5), cancellation: .ignoresCancel)
        }
        #expect(answer == 7)
        #expect(f.trace == ["barrier", "answer", "C", "A"])
    }

    #if DEBUG
    @Test("P2 held edge and remainder keep ownership across a nested entry",
          arguments: [false, true], [false, true])
    func heldWake(remainder: Bool, credited: Bool) async throws {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f)
        defer { f.open("release") }
        await b.prepareWake(remainder: remainder, credited: credited)
        try #require(await f.reach("held wake"))
        await a.outer {
            b.enter { actor in
                let core = actor.core
                let budget = core.mailBudget
                let closes = f.count(of: "close")
                #expect(core.mailboxWakeScheduled == remainder)
                #expect(actor.mailbox?.checkingForTesting == false)
                actor.send(.control([.note("B")]))
                #expect(core.mailBudget == budget)
                #expect(core.mailboxWakeScheduled == remainder)
                #expect(actor.mailbox?.checkingForTesting == false)
                #expect(f.count(of: "close") == closes)
                #expect(!actor.log.contains("mail target"))
            }
        }
        f.open("release")
        try #require(await f.reach("received"))
        #expect(await b.log.filter { $0 == "mail target" }.count == 1)
        #expect(f.trace == ["A", "B", "received"])
    }
    #endif
}

#if DEBUG
private extension NestedSibling {
    func prepareWake(remainder: Bool, credited: Bool) {
        send(.control([.start(0)]))
        let f = events
        let postTarget: @Sendable () -> Void = { [weak self] in
            let note = MailNote("target", then: [.note("received")])
            if credited { self?.reserveMail()?.post(note) }
            else { _ = self?.post(note) }
        }
        core.hooks.onBeforeCloseCheckForTesting = {
            f.openCounted("close")
            if remainder && f.count(of: "close") == 1 { postTarget() }
        }
        let hold: @Sendable () async -> Void = {
            f.open("held wake")
            await f.wait("release")
        }
        if remainder {
            core.hooks.onRemainderWakeForTesting = { hold }
            _ = post(MailNote("first"))
            _ = post(MailNote("second"))
        } else {
            core.hooks.onEdgeWakeHoldForTesting = { hold }
            postTarget()
        }
    }
}
#endif

private extension TurnDomain {
    func exercisePair(backlog: Bool, events: Fixture, pair: @escaping @Sendable () -> Void) {
        delivery.append {
            events.record("callback")
            if !backlog { pair() }
        }
        if backlog { delivery.append { events.record("older") } }
        delivery.drain(on: self)
        if backlog {
            // Observe the handoff synchronously, before the continuation can run (S3).
            #expect(delivery.scheduled && delivery.pending == 1)
            pair()
        }
    }
}

extension NestedEntryTests {
    @Test("M1 a fresh root publishes before its sibling during a callback or handoff",
          arguments: [false, true], [false, true])
    func pairDuringDelivery(backlog: Bool, reject: Bool) async throws {
        let d = TurnDomain(batchLimit: 1), f = Fixture()
        let a = NestedSibling(d, f, name: "A"), b = NestedSibling(d, f)
        defer { f.open("finish") }
        for actor in [a, b] {
            await actor.send(.control([.start(0), .start(1), .hold(gate: "work")]))
        }
        let outer = Task {
            try await a.sendAndWait(.parked("a", [.hook, .note("A"), reject ? .reject : .reply(1)]), cancellation: .ignoresCancel)
        }
        try #require(await f.reach("park #1"))
        await b.observePark("park #2")
        let inner = Task {
            try await b.sendAndWait(.parked("b", [.note("B"), .reply(2)]), cancellation: .ignoresCancel)
        }
        try #require(await f.reach("park #2"))
        await d.exercisePair(backlog: backlog, events: f) {
            StepHooks.$duringStep.withValue({
                b.enter { $0.send(.control([.end(1)])) }
            }) {
                a.enter { $0.send(.control([.end(1)])) }
            }
        }
        await d.waitForDelivery()
        #expect(outcome(await boundedResult(outer)) == (reject ? "closed" : "success 1"))
        #expect(outcome(await boundedResult(inner)) == "success 2")
        let prefix = backlog ? ["callback", "older"] : ["callback"]
        #expect(f.trace == prefix + ["A", "resume A", "B", "resume B"])
    }
}

#if DEBUG
private extension NestedSibling {
    func probeAppends(_ dirty: Bool) -> Int {
        let query: MailboxMachine.Query = dirty ? .emitNote("output") : .ask("clean")
        let before = domain.delivery.appendCount
        for _ in 0..<64 {
            let answer = receiveAndQuery(query, in: domain)
            #expect(answer == true)
        }
        return domain.delivery.appendCount - before
    }
}

extension NestedEntryTests {
    @Test("Only nested dirty answers append a delivery batch", arguments: [false, true])
    func rootAndNestedAppends(dirty: Bool) async {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f), b = NestedSibling(d, f)
        await b.send(.control([.start(0)]))
        let root = await b.probeAppends(dirty)
        #expect(root == 0)
        #expect(f.trace.count == (dirty ? 64 : 0))
        await a.outer({
            b.enter { actor in
                let nested = actor.probeAppends(dirty)
                #expect(nested == (dirty ? 64 : 0))
            }
        }, clean: true)
        await d.waitForDelivery()
        #expect(f.trace.count == (dirty ? 128 : 0))
    }
}
#endif
