import Foundation
import SwiftStateTurns

// The machines of `UntrackedEffectCountTests` (#1136), in a file of their own: a machine's file
// holds no task (the turn rules' lint), and the suite's waiter is one.

enum CountInput: Sendable {
    /// Runs an untracked effect that parks at "release `label`". `returns`: whether its worker
    /// returns an input. `chain`: whether the result's step runs "`label`2" (which returns nil).
    case run(String, returns: Bool, chain: Bool)
    case done(String, chain: Bool)
    case start(String)
    case endAll
}

enum CountEffect: Sendable {
    case work(String, returns: Bool, chain: Bool)
}

enum CountQuery: Sendable { case none }

func countHandle<M: TurnMachine>(_ input: CountInput, _ log: inout [String], _ turn: inout Turn<M>)
where M.Effect == CountEffect, M.Key == String {
    switch input {
    case let .run(label, returns, chain):
        turn.run(.work(label, returns: returns, chain: chain))
    case let .done(label, chain):
        log.append("done \(label)")
        if chain { turn.run(.work(label + "2", returns: false, chain: false)) }
    case let .start(key):
        _ = turn.start(key)
    case .endAll:
        turn.endAll()
    }
}

func countPerform(_ effect: CountEffect, _ fixture: Fixture) async -> CountInput? {
    switch effect {
    case let .work(label, returns, chain):
        fixture.open("entered \(label)")
        await fixture.wait("release \(label)")
        return returns ? .done(label, chain: chain) : nil
    }
}

/// No mailbox.
@PlainData
struct CountMachine: TurnMachine {
    typealias Input = CountInput
    typealias Effect = CountEffect
    typealias Query = CountQuery
    typealias Key = String
    typealias Output = String
    typealias Reply = Int
    typealias Answer = Int

    var log: [String] = []

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .control }
    mutating func handle(_ input: Input, _ turn: inout Turn<CountMachine>) { countHandle(input, &log, &turn) }
    mutating func answer(_ query: Query, _ turn: inout Turn<CountMachine>) -> Int { 0 }
}

/// With a mailbox: a completion with nothing to step is no entry there, and runs no segment.
@PlainData
struct MailCountMachine: TurnMachine {
    typealias Input = CountInput
    typealias Effect = CountEffect
    typealias Query = CountQuery
    typealias Key = String
    typealias Output = String
    typealias Reply = Int
    typealias Answer = Int
    typealias Mail = String

    var log: [String] = []

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .control }
    mutating func handle(_ input: Input, _ turn: inout Turn<MailCountMachine>) { countHandle(input, &log, &turn) }
    mutating func handleMail(_ mail: String, _ turn: inout MailTurn<MailCountMachine>) { log.append("mail \(mail)") }
    mutating func answer(_ query: Query, _ turn: inout Turn<MailCountMachine>) -> Int { 0 }
}

/// What the tests need of either actor.
protocol CountingActor: Actor {
    init(fixture: Fixture)
    nonisolated var fixture: Fixture { get }
    func go(_ input: CountInput) async
    func effects() -> Int
    func effects(of key: String) -> Int
    func requestsAndFollowUps() -> Int
    func quiet() async -> Bool
    func quiet(atMost: Int) async -> Bool
    func quietByDefault() async -> Bool
    func lines() -> [String]
}

actor CountActor: TurnActor, CountingActor {
    let core: TurnCore<CountMachine>
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        core = TurnCore(CountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: CountEffect) async -> CountInput? { await countPerform(effect, fixture) }
    func flush(_ outputs: consuming [String]) {}

    func go(_ input: CountInput) async { await send(input) }
    func effects() -> Int { pendingWork(.effects) }
    func effects(of key: String) -> Int { pendingWork(.effects, of: key) }
    func requestsAndFollowUps() -> Int { pendingWork([.requests, .followUps, .timers]) }
    func quiet() async -> Bool { await waitForQuiescence(.effects) }
    func quiet(atMost: Int) async -> Bool { await waitForQuiescence(.effects, atMost: atMost) }
    func quietByDefault() async -> Bool { await waitForQuiescence() }
    func lines() -> [String] { core.read { $0.log } }
}

actor MailCountActor: TurnActor, CountingActor {
    let core: TurnCore<MailCountMachine>
    nonisolated let mailbox: TurnMailbox<String>?
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        let core = TurnCore(MailCountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: CountEffect) async -> CountInput? { await countPerform(effect, fixture) }
    func flush(_ outputs: consuming [String]) {}

    func go(_ input: CountInput) async { await send(input) }
    func effects() -> Int { pendingWork(.effects) }
    func effects(of key: String) -> Int { pendingWork(.effects, of: key) }
    func requestsAndFollowUps() -> Int { pendingWork([.requests, .followUps, .timers]) }
    func quiet() async -> Bool { await waitForQuiescence(.effects) }
    func quiet(atMost: Int) async -> Bool { await waitForQuiescence(.effects, atMost: atMost) }
    func quietByDefault() async -> Bool { await waitForQuiescence() }
    func lines() -> [String] { core.read { $0.log } }
}
