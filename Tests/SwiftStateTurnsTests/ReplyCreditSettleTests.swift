import Foundation
@testable import SwiftStateTurns
import Testing

// #1741 review (Codex r1): a reply credit's settle on the issuer's actor. MF1: the replier's
// accept, from outside the issuer's actor, must re-check the issuer's registered settle waiters;
// nothing else steps the issuer meanwhile. MF2: an ended issuer counts no outstanding reply
// (plan §5.3). S4: the unspent-credit backstop builds the issuer's mail (adopter code) outside
// the mailbox's lock.

/// A contract's reply for `String` mail (the `MailCountMachine` mailbox's).
public enum CountReply: ConversationReply, Equatable {
    case done(Int)
    case ended(ConversationEnd)

    public static func replierEnded(_ end: ConversationEnd) -> CountReply { .ended(end) }
}

extension String: RepliesTo {
    public typealias Reply = CountReply
    public init(reply: CountReply, for _: UInt64) { self = "reply \(reply)" }
}

/// A `MailCountMachine` actor whose mailbox takes reply credits.
actor ReplySettleActor: TurnActor {
    let core: TurnCore<MailCountMachine>
    nonisolated let mailbox: TurnMailbox<String>?
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        let core = TurnCore(MailCountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture),
                            replyCreditLimit: 2)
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
}

/// The issuer's mail for S4: its `init(reply:for:)` notes whether the mailbox's lock was free.
private struct LockSpyMail: RepliesTo {
    typealias Reply = CountReply
    nonisolated(unsafe) static var mailbox: TurnMailbox<LockSpyMail>?
    nonisolated(unsafe) static var lockWasFree: [Bool] = []
    let reply: CountReply

    init(reply: CountReply, for _: UInt64) {
        self.reply = reply
        if let lock = Self.mailbox?.lock {
            let free = lock.try()
            if free { lock.unlock() }
            Self.lockWasFree.append(free)
        }
    }
}

@Suite("#1741 review: a reply credit's settle on the issuer", .timeLimit(.minutes(3)), .serialized)
struct ReplyCreditSettleTests {
    @Test("MF1: the replier's accept re-checks the issuer's registered settle waiter")
    func acceptWakesSettleWaiter() async throws {
        let f = Fixture()
        let a = ReplySettleActor(fixture: f)
        let credit = try #require(a.reserveReply(for: nextTestReplyToken()))
        let settled = Task { await a.settle { $0.outstandingReplies == 0 ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        // The replier's step takes the request: off the issuer's actor, no issuer input.
        credit.accept()
        let outcome = await raceHangBound(settled)
        #expect(outcome == .success("settled"), "the issuer's settle waiter wasn't re-checked after the accept")
        credit.post(.done(1))
    }

    @Test("r2 MF: the issuer's withdraw re-checks its registered settle waiter")
    func cancelWakesSettleWaiter() async throws {
        let f = Fixture()
        let a = ReplySettleActor(fixture: f)
        let credit = try #require(a.reserveReply(for: nextTestReplyToken()))
        let settled = Task { await a.settle { $0.outstandingReplies == 0 ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        // The issuer's host withdraws outside a step (a refused post): no mail, no step follows.
        credit.cancel()
        let outcome = await raceHangBound(settled)
        #expect(outcome == .success("settled"), "the issuer's settle waiter wasn't re-checked after the cancel")
    }

    @Test("r2 MF: a withdraw through the replier's table re-checks the issuer's settle waiter")
    func tableWithdrawWakesSettleWaiter() async throws {
        let f = Fixture()
        let a = ReplySettleActor(fixture: f)
        let table = ReplyCreditTable<CountReply>()
        let credit = try #require(a.reserveReply(for: nextTestReplyToken()))
        table.register(credit)
        let settled = Task { await a.settle { $0.outstandingReplies == 0 ? "settled" : nil } }
        defer { settled.cancel() }
        guard await f.reach("registered #1") else { return }
        #expect(table.withdraw(credit.token))
        let outcome = await raceHangBound(settled)
        #expect(outcome == .success("settled"), "the issuer's settle waiter wasn't re-checked after the table's withdraw")
    }

    @Test("MF2: an ended issuer counts no outstanding reply, in transit or posted late")
    func endedIssuerCountsNone() async throws {
        let f = Fixture()
        let a = ReplySettleActor(fixture: f)
        let credit = try #require(a.reserveReply(for: nextTestReplyToken()))
        await a.go(.endAll)
        let inTransit = await a.settle { "\($0.outstandingReplies)" }
        #expect(inTransit == "0", "an ended issuer counted a credit in transit")
        credit.post(.done(1))
        let posted = await a.settle { "\($0.outstandingReplies)" }
        #expect(posted == "0", "an ended issuer counted a late reply")
    }

    @Test("S4: the backstop builds the issuer's mail outside the mailbox's lock")
    func backstopConvertsOutsideTheLock() throws {
        let mailbox = TurnMailbox<LockSpyMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        LockSpyMail.mailbox = mailbox
        LockSpyMail.lockWasFree = []
        defer { LockSpyMail.mailbox = nil }
        var credit = mailbox.reserveReply(for: nextTestReplyToken(), wake: {})
        #expect(credit != nil)
        credit = nil
        #expect(LockSpyMail.lockWasFree == [true], "the backstop's init(reply:for:) ran under the mailbox's lock")
        _ = mailbox.removeAll()
    }
}
