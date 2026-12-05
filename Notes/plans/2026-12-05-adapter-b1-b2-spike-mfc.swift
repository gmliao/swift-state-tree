// Spike for #1083 Review r2 MF-C (throwaway; not for merge). Two cores on one executor, as the
// keeper and the adapter will be after B1: the keeper's step calls the adapter synchronously
// (the keeper's `callOut` into the sync phase), and the adapter answers a query on its own idle
// core (B2's nested commit). The keeper stand-in counts each submission it gets, with what each
// candidate witness reads at that moment.
//
// Claims settled at 3c728337:
//   (a) an idle core's answer runs with the adapter core's `inSegment` false and `isStepping`
//       true: a witness that reads `inSegment` misses a keeper call from an answer;
//   (b) the actor code right after a nested query runs while the keeper's core still steps, so
//       "submit right after the query" is refused there (the real keeper's `refusesDuringStep`);
//   (c) the same submit from an actor method outside any keeper step reaches an idle keeper;
//   (d) the adapter's `flush` of the nested answer runs with `inSegment` true and `isStepping`
//       false: a witness that reads only the borrow misses a keeper call from `flush`.
//
// Run: copy into Tests/SwiftStateTurnsTests/ on a throwaway branch off spike/1083-mf-bce, then
//   swift test --filter Spike1083NestedWitnessTests
// It uses that target's `Fixture` and hang-bound helpers; `@testable` for `TurnCore.inSegment`.


import Foundation
@testable import SwiftStateTurns
import Testing

actor SpikeSharedHost {}

/// Set once both actors exist; read only on the shared executor.
final class SpikeCoreRefs: @unchecked Sendable {
    weak var adapter: SpikeAdapterActor?
    weak var keeper: SpikeKeeperActor?
}

/// What a candidate witness reads when the keeper gets a submission.
struct SpikeSubmission: Sendable, Equatable, CustomStringConvertible {
    let route: String
    let adapterStepping: Bool
    let adapterInSegment: Bool
    let keeperStepping: Bool

    var description: String {
        "\(route): adapterStepping=\(adapterStepping) adapterInSegment=\(adapterInSegment) keeperStepping=\(keeperStepping)"
    }
}

/// Where the adapter calls the keeper in one drive.
@PlainData
enum SpikeRoute: Sendable, Equatable {
    case none
    case fromAnswer
    case fromFlush
    case afterQuery
}

struct SpikeAdapterBehavior: Sendable {
    /// Called by the answer, inside the adapter core's step.
    let inAnswer: @Sendable (_ route: SpikeRoute) -> Void
}

@PlainData
struct SpikeAdapterMachine: TurnMachine {
    @PlainData
    enum Key: Hashable, Sendable {
        case land
    }

    enum Input: Sendable {}
    enum Effect: Sendable {}

    enum Query: Sendable {
        case commit(SpikeRoute)
    }

    typealias Answer = Int
    typealias Output = SpikeRoute
    typealias Reply = Int
    typealias Behavior = SpikeAdapterBehavior

    var commits: Int = 0

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<SpikeAdapterMachine>) {}

    mutating func answer(_ query: Query, _ turn: inout Turn<SpikeAdapterMachine>) -> Int {
        guard case .commit(let route) = query else { return 0 }
        if !turn.isLive(.land) { _ = turn.start(.land) }
        commits += 1
        turn.behavior.inAnswer(route)
        // The flush gets the route: `.fromFlush` calls the keeper there.
        turn.emit(route, for: .land)
        return commits
    }
}

actor SpikeAdapterActor: TurnActor {
    let core: TurnCore<SpikeAdapterMachine>
    nonisolated let host: SpikeSharedHost
    nonisolated let refs: SpikeCoreRefs
    /// What the adapter read in its own code, by label.
    private(set) var reads: [String: SpikeSubmission] = [:]

    nonisolated var unownedExecutor: UnownedSerialExecutor { host.unownedExecutor }

    init(host: SpikeSharedHost, refs: SpikeCoreRefs) {
        self.host = host
        self.refs = refs
        let behavior = SpikeAdapterBehavior(inAnswer: { route in
            guard let adapter = refs.adapter else { return }
            adapter.assumeIsolated { adapter in
                adapter.reads["answer"] = adapter.witness("answer")
                if route == .fromAnswer { adapter.submitToKeeper("fromAnswer") }
            }
        })
        core = TurnCore(machine: SpikeAdapterMachine(), behavior: behavior, queueLimit: 64, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: SpikeAdapterMachine.Effect) async -> SpikeAdapterMachine.Input? {
        switch effect {}
    }

    func flush(_ outputs: consuming [SpikeRoute]) {
        for route in outputs {
            reads["flush"] = witness("flush")
            if route == .fromFlush { submitToKeeper("fromFlush") }
        }
    }

    /// The keeper's `callOut` into the sync phase: the nested query, then the actor code after it.
    func nestedCommit(_ route: SpikeRoute) {
        _ = query(.commit(route))
        reads["afterQuery"] = witness("afterQuery")
        if route == .afterQuery { submitToKeeper("afterQuery") }
    }

    /// An actor method outside any keeper step: the query, then a submit right after it.
    func outsideCommit() {
        _ = query(.commit(.none))
        reads["outside"] = witness("outside")
        submitToKeeper("outside")
    }

    func witness(_ route: String) -> SpikeSubmission {
        let keeperStepping = refs.keeper?.assumeIsolated { $0.core.isStepping } ?? false
        return SpikeSubmission(route: route, adapterStepping: core.isStepping, adapterInSegment: core.inSegment, keeperStepping: keeperStepping)
    }

    private func submitToKeeper(_ route: String) {
        let seen = witness(route)
        refs.keeper?.assumeIsolated { $0.noteSubmission(seen) }
    }
}

struct SpikeKeeperBehavior: Sendable {
    let callAdapter: @Sendable (_ route: SpikeRoute) -> Void
}

@PlainData
struct SpikeKeeperMachine: TurnMachine {
    @PlainData
    enum Key: Hashable, Sendable {
        case room
    }

    enum Input: Sendable {
        case drive(SpikeRoute)
    }

    enum Effect: Sendable {}

    typealias Output = String
    typealias Reply = Int
    typealias Behavior = SpikeKeeperBehavior

    var drives: Int = 0

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<SpikeKeeperMachine>) {
        guard case .drive(let route) = input else { return }
        if !turn.isLive(.room) { _ = turn.start(.room) }
        drives += 1
        // The keeper's synchronous call out, inside this core's step (`callOut` → sync phase).
        turn.behavior.callAdapter(route)
        turn.emit("drove", for: .room)
    }
}

actor SpikeKeeperActor: TurnActor {
    let core: TurnCore<SpikeKeeperMachine>
    nonisolated let host: SpikeSharedHost
    nonisolated let fixture: Fixture
    private(set) var submissions: [SpikeSubmission] = []

    nonisolated var unownedExecutor: UnownedSerialExecutor { host.unownedExecutor }

    init(host: SpikeSharedHost, refs: SpikeCoreRefs, fixture: Fixture) {
        self.host = host
        self.fixture = fixture
        let behavior = SpikeKeeperBehavior(callAdapter: { route in
            refs.adapter?.assumeIsolated { $0.nestedCommit(route) }
        })
        core = TurnCore(machine: SpikeKeeperMachine(), behavior: behavior, queueLimit: 64, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: SpikeKeeperMachine.Effect) async -> SpikeKeeperMachine.Input? {
        switch effect {}
    }

    func flush(_ outputs: consuming [String]) {
        for output in outputs { fixture.open(output) }
    }

    /// The keeper's submission entry (`submitSyncStream`, `submitLandFailure`): records what each
    /// witness reads. The real keeper refuses it while `keeperStepping` (`refusesDuringStep`).
    func noteSubmission(_ seen: SpikeSubmission) { submissions.append(seen) }
}

@Suite("Spike #1083 MF-C: which witness sees a keeper call from each adapter route", .timeLimit(.minutes(1)))
struct Spike1083NestedWitnessTests {
    private static func make() -> (SpikeKeeperActor, SpikeAdapterActor, Fixture) {
        let host = SpikeSharedHost()
        let refs = SpikeCoreRefs()
        let fixture = Fixture()
        let adapter = SpikeAdapterActor(host: host, refs: refs)
        let keeper = SpikeKeeperActor(host: host, refs: refs, fixture: fixture)
        refs.adapter = adapter
        refs.keeper = keeper
        return (keeper, adapter, fixture)
    }

    private static func drive(_ route: SpikeRoute) async -> (submissions: [SpikeSubmission], reads: [String: SpikeSubmission]) {
        let (keeper, adapter, fixture) = make()
        await keeper.send(.drive(route))
        #expect(await fixture.reach("drove"))
        let submissions = await keeper.submissions
        let reads = await adapter.reads
        print("P1083-C route=\(route) submissions=\(submissions) reads=\(reads.sorted { $0.key < $1.key }.map(\.value))")
        _ = (keeper, adapter)
        return (submissions, reads)
    }

    @Test("(a) A keeper call from a nested answer: the adapter core steps but is not in a segment")
    func fromAnswer() async {
        let (submissions, reads) = await Self.drive(.fromAnswer)
        #expect(reads["answer"]?.adapterInSegment == false, "an idle core's answer runs before any segment begins")
        #expect(reads["answer"]?.adapterStepping == true)
        #expect(submissions.count == 1)
        #expect(submissions.first?.adapterStepping == true, "the borrow witness sees it")
        #expect(submissions.first?.adapterInSegment == false, "an inSegment witness misses it")
        #expect(submissions.first?.keeperStepping == true)
    }

    @Test("(b) The actor code right after a nested query still runs inside the keeper's step")
    func afterQuery() async {
        let (submissions, reads) = await Self.drive(.afterQuery)
        #expect(reads["afterQuery"]?.keeperStepping == true, "a submit here meets refusesDuringStep")
        #expect(reads["afterQuery"]?.adapterStepping == false)
        #expect(reads["afterQuery"]?.adapterInSegment == false)
        #expect(submissions.count == 1)
        #expect(submissions.first?.keeperStepping == true)
    }

    @Test("(c) Outside any keeper step, a submit right after the query reaches an idle keeper")
    func outside() async {
        let (keeper, adapter, _) = Self.make()
        await adapter.outsideCommit()
        let submissions = await keeper.submissions
        print("P1083-C route=outside submissions=\(submissions)")
        #expect(submissions.count == 1)
        #expect(submissions.first?.keeperStepping == false)
        #expect(submissions.first?.adapterStepping == false)
        #expect(submissions.first?.adapterInSegment == false)
    }

    @Test("(d) A keeper call from the nested answer's flush: in a segment, not stepping")
    func fromFlush() async {
        let (submissions, reads) = await Self.drive(.fromFlush)
        #expect(reads["flush"]?.adapterInSegment == true, "flush runs in the query's segment")
        #expect(reads["flush"]?.adapterStepping == false, "a borrow-only witness misses it")
        #expect(submissions.count == 1)
        #expect(submissions.first?.keeperStepping == true)
    }
}
