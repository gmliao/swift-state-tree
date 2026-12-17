import Foundation
@testable import SwiftStateTurns
import Testing

// #1154 (plan D1, D2): a settle wait whose check decides the whole answer in one read, and
// workers parked on a test gate by identity. The machine is `CountMachine`
// (UntrackedEffectCountMachines.swift).

/// A `CountMachine` actor whose workers park on the core's test gate. A label "p<n>" is an
/// untracked run parked as `.untracked(n)`, "f<n>" a tracked request's worker parked as
/// `.filing(n)`. Both park under owner 1, open "resumed <label>" once let go, then wait at
/// "finish <label>". Any other label works as `countPerform`.
actor SettleActor: TurnActor {
    let core: TurnCore<CountMachine>
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        core = TurnCore(CountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
        // Registrations of both waits open "registered #n".
        core.hooks.onQuiescenceRegistrationForTesting = { fixture.openCounted("registered") }
    }

    @concurrent nonisolated func perform(_ effect: CountEffect) async -> CountInput? {
        guard case let .work(label, returns, chain) = effect, let kind = label.first, kind == "p" || kind == "f",
              let n = UInt64(label.dropFirst()) else {
            return await countPerform(effect, fixture)
        }
        await parkTraced(kind == "p" ? .untracked(n) : .filing(n), label)
        fixture.open("resumed \(label)")
        await fixture.wait("finish \(label)")
        return returns ? .done(label, chain: chain) : nil
    }

    /// Opens "parked <label>" in the actor segment that parks it: no call of the test's runs
    /// between the two.
    func parkTraced(_ key: TurnParkKey, _ label: String) async {
        fixture.open("parked \(label)")
        await parkWorker(key, owner: 1)
    }

    private(set) var flushedWork: HostWork?
    func flush(_ outputs: consuming [String]) {
        if outputs.contains("ran host") {
            flushedWork = beginHostWork(category: hostCategory)
        }
    }

    func acceptDuringRegistration(_ work: HostWork) {
        core.hooks.onQuiescenceRegistrationForTesting = { [fixture] in
            work.accepted()
            fixture.open("accepted")
        }
    }

    // Deliver the cancellation hop in a known order relative to the end.
    func withdrawLastWaiter() { settleCancelled(core.nextQuiescenceWaiter) }
    func go(_ input: CountInput) async { await send(input) }
    func effects() -> Int { pendingWork(.effects) }
    func parked() -> Int { parkedWorkersForTesting }
    func settleWaiters() -> Int { settleWaitersForTesting }
    func quiescenceWaiters() -> Int { core.quiescenceWaitersForTesting }
    func lines() -> [String] { core.read { $0.log } }
    func settle(_ check: @escaping @Sendable (TurnSettleView<CountMachine>) -> String?) async -> String? { await waitForSettle(check) }
    func quietOnEffects() async -> Bool { await waitForQuiescence(.effects) }
    func release(_ key: TurnParkKey) { releaseParked(key) }
    func release(owner: UInt64) { releaseOwner(owner) }
}

/// A `MailCountMachine` actor (a core with a mailbox): an untracked worker that returns nil
/// is no mailbox entry and runs no segment, so its nil return is the only re-check there.
actor MailSettleActor: TurnActor {
    let core: TurnCore<MailCountMachine>
    nonisolated let mailbox: TurnMailbox<String>?
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        let core = TurnCore(MailCountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
        self.core = core
        self.mailbox = core.mailbox
        core.hooks.onQuiescenceRegistrationForTesting = { fixture.openCounted("registered") }
        core.onDiagnostic = { event in fixture.observe(event) }
    }

    @concurrent nonisolated func perform(_ effect: CountEffect) async -> CountInput? { await countPerform(effect, fixture) }
    func flush(_ outputs: consuming [String]) {}
    func go(_ input: CountInput) async { await send(input) }
    func settle(_ check: @escaping @Sendable (TurnSettleView<MailCountMachine>) -> String?) async -> String? { await waitForSettle(check) }
    func settleWaiters() -> Int { settleWaitersForTesting }
    func lines() -> [String] { core.read { $0.log } }
    #if DEBUG
    // The edge-wake seam is called in debug builds only, so the helper exists only there: a
    // release-built test can't call it and silently get no hold (#1112 r2).
    /// Holds each post's wake at its start: it opens "edge #n", then waits for "edge go".
    func holdEdgeWakes() {
        let fixture = self.fixture
        core.hooks.onEdgeWakeHoldForTesting = {
            fixture.openCounted("edge")
            return { await fixture.wait("edge go") }
        }
    }
    #endif
}

/// The check the rows share: settled once no untracked effect is in flight unparked.
private let settledWhenUnparkedRunsAreDone: @Sendable (TurnSettleView<CountMachine>) -> String? = { view in
    view.untrackedEffects - view.parkedUntracked == 0 ? "settled" : nil
}

// The time limit sits well above the shared hang bound (60 s), so a regression fails at the
// named expectation first, not at the limit.
@Suite("A settle wait in the core, with workers parked by identity (#1154)", .timeLimit(.minutes(3)))
struct SettleWaitTests {
    @Test("a check that waits on the model is answered by a step that only changed the model")
    func answeredByAModelOnlyStep() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let settled = Task { await a.settle { view in view.machine.log.contains { $0.hasPrefix("count") } ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(await a.settleWaiters() == 1, "a quiet core answered a check that is still nil")
        // `.read` appends a line and makes no products: no segment runs for it.
        await a.go(.read(running: nil))
        #expect(await answer(of: settled) == .some("settled"))
        #expect(await a.settleWaiters() == 0)
    }

    @Test("a terminal answer wins over work in flight: the check decides in one read")
    func terminalAnswerWinsOverWorkInFlight() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { f.open("release a") }
        await a.go(.run("a", returns: false, chain: false))
        guard await f.reach("entered a") else { return }
        let outcome = Task {
            await a.settle { view in
                if view.machine.log.contains(where: { $0.hasPrefix("count") }) { return "stopped" }
                return settledWhenUnparkedRunsAreDone(view)
            }
        }
        defer { outcome.cancel() }
        guard await f.reach("registered #1") else { return }
        await a.go(.read(running: nil))
        #expect(await answer(of: outcome) == .some("stopped"), "the run in flight held a terminal answer")
        #expect(await a.effects() == 1)
    }

    @Test("a real end answers a registered settle while an untracked worker is still held")
    func endAllAnswersWithWorkerHeld() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { f.open("release a") }
        await a.go(.start("k"))
        await a.go(.run("a", returns: false, chain: false))
        guard await f.reach("entered a") else { return }
        let ended = Task {
            await a.settle { view in
                if !view.isLive("k") { return "ended" }
                return settledWhenUnparkedRunsAreDone(view)
            }
        }
        defer { ended.cancel() }
        guard await f.reach("registered #1") else { return }
        await a.go(.endAll)
        #expect(await answer(of: ended) == .some("ended"), "the end's step didn't re-check the settle")
        #expect(await a.effects() == 1, "the worker was let go before the answer")
    }

    @Test("on a core with a mailbox, an untracked worker's nil return answers a registered settle")
    func nilReturnOnAMailboxCoreAnswers() async {
        let f = Fixture()
        let a = MailSettleActor(fixture: f)
        defer { f.open("release a") }
        await a.go(.run("a", returns: false, chain: false))
        guard await f.reach("entered a") else { return }
        let settled = Task { await a.settle { view in view.untrackedEffects == 0 ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        // The worker returns nil: no mailbox entry, no segment; only its nil return re-checks.
        f.open("release a")
        #expect(await answer(of: settled) == .some("settled"), "the nil return didn't re-check the settle")
    }

    #if DEBUG
    @Test("a check that waits on stored mail is answered in the segment of the wake that takes it (#1105)")
    func storedMailIsAnsweredByItsWake() async {
        let f = Fixture()
        let a = MailSettleActor(fixture: f)
        defer { f.open("edge go") }
        await a.holdEdgeWakes()
        #expect(a.post("m"), "the mailbox refused the mail")
        guard await f.reach("edge #1") else { return }
        let settled = Task { await a.settle { view in view.hasMail ? nil : (view.machine.log.contains("mail m") ? "settled" : "no mail, not taken") } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(await a.settleWaiters() == 1, "the check answered with mail stored")
        f.open("edge go")
        #expect(await answer(of: settled) == .some("settled"), "the wake that took the mail didn't answer the check")
        #expect(await a.settleWaiters() == 0)
    }
    #endif

    @Test("an untracked run parked on the gate is credited; once released it counts until its worker returns")
    func parkedRunIsCreditedUntilReleased() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { f.open("finish p1") }
        await a.go(.run("p1", returns: false, chain: false))
        guard await f.reach("parked p1") else { return }
        #expect(await a.parked() == 1, "the park left no record")
        #expect(await answer(of: Task { await a.settle(settledWhenUnparkedRunsAreDone) }) == .some("settled"))
        // The park is retired before the worker resumes, in the release's entry.
        await a.release(.untracked(1))
        #expect(await a.parked() == 0)
        guard await f.reach("resumed p1") else { return }
        let after = Task { await a.settle(settledWhenUnparkedRunsAreDone) }
        defer { after.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(await a.settleWaiters() == 1, "a released run still out was read as parked")
        f.open("finish p1")
        #expect(await answer(of: after) == .some("settled"))
    }

    @Test("a tracked worker parks by its filing, and the park itself re-checks a registered settle")
    func trackedWorkerParksByFiling() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { f.open("finish f7") }
        await a.go(.start("k"))
        let settled = Task { await a.settle { view in view.isParked(.filing(7)) ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        await a.go(.request("f7", returns: false))
        #expect(await answer(of: settled) == .some("settled"), "the park didn't answer the settle it satisfied")
        await a.release(.filing(7))
        #expect(await a.parked() == 0)
    }

    @Test("a release before its park, and an owner released for good, leave nothing parked")
    func releasesBeforeTheParkLeaveNothing() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { for l in ["p6", "p7", "p8", "p9"] { f.open("finish \(l)") } }
        // Released before it parked: the park returns at once.
        await a.release(.untracked(9))
        await a.go(.run("p9", returns: false, chain: false))
        guard await f.reach("resumed p9") else { return }
        #expect(await a.parked() == 0)
        // The owner is released with p6 and p7 parked; p8 parks for that owner later and returns
        // at once.
        await a.go(.run("p6", returns: false, chain: false))
        await a.go(.run("p7", returns: false, chain: false))
        guard await f.reach("parked p6"), await f.reach("parked p7") else { return }
        #expect(await a.parked() == 2)
        await a.release(owner: 1)
        guard await f.reach("resumed p6"), await f.reach("resumed p7") else { return }
        await a.go(.run("p8", returns: false, chain: false))
        guard await f.reach("resumed p8") else { return }
        #expect(await a.parked() == 0, "a park after its owner's release stayed parked")
    }

    @Test("a cancelled settle returns nil and leaves no waiter")
    func cancelledSettleReturnsNil() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let settled = Task { await a.settle { _ in nil } }
        guard await f.reach("registered #1") else { settled.cancel(); return }
        settled.cancel()
        #expect(await answer(of: settled) == .some(nil))
        #expect(await a.settleWaiters() == 0)
    }

    @Test("waitForQuiescence keeps its meaning: a parked run is still an effect in flight")
    func quiescenceWaiterGetsNoParkedCredit() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        defer { f.open("finish p1") }
        await a.go(.run("p1", returns: false, chain: false))
        guard await f.reach("parked p1") else { return }
        let quiet = Task { await a.quietOnEffects() }
        defer { quiet.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(await a.quiescenceWaiters() == 1, "the legacy waiter took the park as quiet")
        await a.release(.untracked(1))
        guard await f.reach("resumed p1") else { return }
        #expect(await a.quiescenceWaiters() == 1)
        f.open("finish p1")
        #expect(await answer(of: quiet) == .some(true))
    }
}

/// A settle task's answer, or nil (an issue recorded) when it never ended within the hang bound.
private func answer<T: Sendable>(of task: Task<T, Never>, sourceLocation: SourceLocation = #_sourceLocation) async -> T? {
    guard case let .success(value)? = await firstOrBound(task, sourceLocation: sourceLocation) else { return nil }
    return .some(value)
}

private let hostCategory = HostWorkCategory()
private let hostAtRest: @Sendable (TurnSettleView<CountMachine>) -> String? = {
    $0.hostWork.isAtRest ? "idle" : nil
}

extension SettleWaitTests {
    @Test("C1: registration in flush blocks the segment's settle until the host ends")
    func hostWorkBegunInFlushBlocksSettle() async throws {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        await a.go(.start("k"))
        let waiter = Task {
            await a.settle { view in
                view.untrackedEffects == 1 ? hostAtRest(view) : nil
            }
        }
        defer { waiter.cancel(); f.open("release host") }
        guard await f.reach("registered #1") else { return }
        await a.go(.run("host", returns: false, chain: false))
        #expect(await a.settleWaiters() == 1)
        let work = try #require(await a.flushedWork)
        #expect(await a.endHostWork(work))
        #expect(await answer(of: waiter) == .some("idle"))
    }

    @Test("C1b: only the owning registration ends, even after endAll")
    func hostWorkEndIsScopedToItsRegistration() async {
        let a = SettleActor(fixture: Fixture())
        let other = SettleActor(fixture: Fixture())
        await a.go(.start("k"))
        let old = await a.beginHostWork(category: hostCategory)
        let sibling = await a.beginHostWork(category: hostCategory)
        let foreign = await other.beginHostWork(category: hostCategory)
        #expect(await !a.endHostWork(foreign))
        #expect(await a.endHostWork(old))
        #expect(await !a.endHostWork(old))
        let replacement = await a.beginHostWork(category: hostCategory)
        #expect(await !a.endHostWork(old))
        #expect(await a.hostWork.outstanding == 2)
        await a.go(.endAll)
        #expect(await a.hostWork.busy == 2)
        #expect(await a.settle { !$0.isLive("k") ? "ended" : nil } == "ended")
        #expect(await a.endHostWork(sibling))
        #expect(await a.endHostWork(replacement))
        #expect(await other.endHostWork(foreign))
        #expect(!old.accepted())
    }

    @Test("C2: a category completion waits for both parked items and ignores other categories")
    func categoryCompletionIncludesParkedWork() async throws {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let b = HostWorkCategory()
        let first = await a.beginHostWork(category: b)
        let second = await a.beginHostWork(category: b)
        let unrelated = await a.beginHostWork(category: hostCategory)
        try #require(await a.parkHostWork(first, owner: 1, while: { true }) != nil)
        try #require(await a.parkHostWork(second, owner: 2, while: { true }) != nil)
        let snapshot = await a.hostWork
        #expect(snapshot[b].busy == 0 && snapshot[b].outstanding == 2)
        try #require(!snapshot[b].isComplete)
        let waiter = Task { await a.settle { $0.hostWork[b].isComplete ? "done" : nil } }
        defer { waiter.cancel() }
        guard await f.reach("registered #1") else { return }
        await a.endHostWork(first)
        #expect(await a.settleWaiters() == 1)
        await a.endHostWork(second)
        #expect(await answer(of: waiter) == .some("done"))
        #expect(await a.hostWork[hostCategory].busy == 1)
        #expect(snapshot[b].outstanding == 2)
        await a.endHostWork(unrelated)
    }

    @Test("C2b: receiver acceptance wakes settle without a further input")
    func receiverOwnershipWakesWithoutAnotherInput() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let work = await a.beginHostWork(category: hostCategory)
        let waiter = Task { await a.settle(hostAtRest) }
        defer { waiter.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(work.accepted())
        #expect(await answer(of: waiter) == .some("idle"))
        #expect(work.replied())
        #expect(!work.accepted())
        #expect(await a.hostWork.busy == 1)
        #expect(!work.replied())
        await a.endHostWork(work)
        let refusal = await a.beginHostWork(category: hostCategory)
        #expect(refusal.replied())
        #expect(!refusal.accepted())
        #expect(await a.hostWork.busy == 1)
        await a.endHostWork(refusal)
    }

    @Test("A transfer between the final read and registration cannot lose its wake")
    func hostWorkAcceptedAtRegistration() async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let work = await a.beginHostWork(category: hostCategory)
        await a.acceptDuringRegistration(work)
        let waiter = Task { await a.settle(hostAtRest) }
        defer { waiter.cancel() }
        guard await f.reach("accepted") else { return }
        #expect(await answer(of: waiter) == .some("idle"))
        #expect(await a.settleWaiters() == 0)
        await a.endHostWork(work)
    }

    @Test("C2c: a receiver-owned parked item never discounts a sibling", arguments: [false, true])
    func overlappingExemptionsCountOnce(releaseFirst: Bool) async throws {
        let a = SettleActor(fixture: Fixture())
        let work = await a.beginHostWork(category: hostCategory)
        let sibling = await a.beginHostWork(category: hostCategory)
        #expect(work.accepted())
        let token = try #require(await a.parkHostWork(work, owner: 1, while: { true }))
        #expect(await a.hostWork.busy == 1)
        if releaseFirst { await a.releaseHostWorkPark(token) } else { work.replied() }
        #expect(await a.hostWork.busy == 1)
        if releaseFirst { work.replied() } else { await a.releaseHostWorkPark(token) }
        #expect(await a.hostWork.busy == 2)
        await a.endHostWork(work)
        await a.endHostWork(sibling)
    }

    @Test("C3: public effects quiescence ignores running and parked host work")
    func hostWorkNeverCountsAsEffects() async throws {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let work = await a.beginHostWork(category: hostCategory)
        #expect(await a.hostWork.busy == 1)
        #expect(await a.hostWork.outstanding == 1)
        try #require(await a.effects() == 0)
        #expect(await a.quietOnEffects())
        try #require(await a.parkHostWork(work, owner: 1, while: { true }) != nil)
        #expect(await a.hostWork.busy == 0)
        #expect(await a.hostWork.outstanding == 1)
        try #require(await a.effects() == 0)
        #expect(await a.quietOnEffects())
        await a.go(.run("real", returns: false, chain: false))
        defer { f.open("release real") }
        guard await f.reach("entered real") else { return }
        #expect(await a.effects() == 1)
        let quiet = Task { await a.quietOnEffects() }
        defer { quiet.cancel() }
        guard await f.reach("registered #1") else { return }
        f.open("release real")
        #expect(await answer(of: quiet) == .some(true))
        #expect(await a.hostWork.outstanding == 1)
        await a.endHostWork(work)
    }

    @Test("C4: open makes a parked item busy before the worker cleans up")
    func openedHostParkIsBusyBeforeCleanup() async throws {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let work = await a.beginHostWork(category: hostCategory)
        let worker = Task {
            let token = await a.parkHostWork(work, owner: 1, while: { !f.isOpen("gate") })
            f.open("parked")
            await f.wait("gate")
            f.open("past")
            await f.wait("cleanup")
            if let token { await a.releaseHostWorkPark(token) }
        }
        defer { f.open("gate"); f.open("cleanup") }
        guard await f.reach("parked") else { return }
        let held = await a.hostWork
        #expect(held.busy == 0)
        f.open("gate")
        guard await f.reach("past") else { return }
        let opened = await a.hostWork
        #expect(opened.busy == 1)
        #expect(opened.progress > held.progress)
        f.open("cleanup")
        await worker.value
        #expect(await a.hostWork.progress == opened.progress)
        await a.endHostWork(work)
    }

    @Test("C4b: late cleanup, early open and owner release are identity scoped")
    func hostParkReleaseIsIdentityScoped() async throws {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let one = await a.beginHostWork(category: hostCategory)
        let two = await a.beginHostWork(category: hostCategory)
        await a.release(owner: 3)
        #expect(await a.parkHostWork(one, owner: 3, while: { true }) == nil)
        #expect(await a.parkHostWork(one, owner: 1, while: { false }) == nil)
        #expect(await a.hostWork.busy == 2)
        let old = try #require(await a.parkHostWork(one, owner: 1, while: { !f.isOpen("old") }))
        try #require(await a.parkHostWork(two, owner: 2, while: { true }) != nil)
        f.open("old")
        let newer = try #require(await a.parkHostWork(one, owner: 1, while: { true }))
        #expect(await !a.releaseHostWorkPark(old))
        #expect(await a.hostWork.busy == 0)
        await a.release(owner: 2)
        #expect(await a.hostWork.busy == 1)
        #expect(await a.releaseHostWorkPark(newer))
        #expect(await a.hostWork.busy == 2)
        await a.endHostWork(one)
        await a.endHostWork(two)
    }

    @Test("C5: completed work advances progress across two idle reads")
    func hostWorkProgressDetectsAnIdleRoundTrip() async {
        let a = SettleActor(fixture: Fixture())
        let before = await a.hostWork
        let work = await a.beginHostWork(category: hostCategory)
        let launched = await a.hostWork
        #expect(work.accepted())
        let accepted = await a.hostWork
        #expect(work.replied())
        let replied = await a.hostWork
        await a.endHostWork(work)
        let after = await a.hostWork
        #expect(before.isAtRest && after.isAtRest)
        #expect(after.progress > before.progress)
        #expect(launched.progress > before.progress && accepted.progress > launched.progress)
        #expect(replied.progress > accepted.progress && after.progress > replied.progress)
        #expect(await a.hostWork.progress == after.progress)
    }

    @Test("C5b: cancellation and end each win once in their delivery order", arguments: [false, true])
    func hostSettleCancellationHasOneWinner(cancelFirst: Bool) async {
        let f = Fixture()
        let a = SettleActor(fixture: f)
        let work = await a.beginHostWork(category: hostCategory)
        let early = Task {
            await f.wait("start")
            return await a.settle(hostAtRest)
        }
        early.cancel()
        f.open("start")
        #expect(await answer(of: early) == .some(nil))
        let waiter = Task { await a.settle(hostAtRest) }
        defer { waiter.cancel() }
        guard await f.reach("registered #1") else { return }
        if cancelFirst {
            waiter.cancel()
            await a.withdrawLastWaiter()
            #expect(await a.settleWaiters() == 0)
            #expect(await a.hostWork.outstanding == 1)
        }
        await a.endHostWork(work)
        if !cancelFirst { waiter.cancel() }
        #expect(await answer(of: waiter) == .some(cancelFirst ? nil : "idle"))
        #expect(await a.settleWaiters() == 0)
    }
}
