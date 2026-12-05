// Probe P8 of Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md (#546, Review r1 should 1).
//
// Question: can the adapter's machine be generic over the land's `State`, as the keeper's is
// (`KeeperModel<State>`), with a `Query` that carries the state, a `SyncTableBroadcastDiff<State>`
// and a non-`Sendable` tools class, on a `package` generic actor that borrows another actor's
// executor? And does a nested query from that executor's other actor answer in place?
//
// What it compiles:
//   - `@PlainData struct ProbeAdapterMachine<State: StateNodeProtocol>: TurnMachine`, storing a
//     lag policy value set by a query after init (the shape MF5 asks for, instead of `Behavior`);
//   - `Query` cases carrying `State`, `SyncTableBroadcastDiff<State>?` and `ProbeCommitTools`
//     (a non-`Sendable` final class), `Answer` a plain struct;
//   - `package actor ProbeAdapter<State>: TurnActor` whose `unownedExecutor` is a host actor's;
//   - an `isInSegment`-style precondition is NOT compiled here: `TurnCore.inSegment` is
//     `@usableFromInline internal` (TurnCore.swift:146), so B1 adds a public read (plan §4.2).
//
// Run: copy into Tests/SwiftStateTreeTransportTests/ on a throwaway probe branch, then
//   swift test --filter AdapterTypeShapeProbe
// Fix only this file if it doesn't compile, and report each fix. Not part of the repository's tests.

import Foundation
import Testing
import SwiftStateTurns
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct TypeShapeProbeState: StateNodeProtocol {
    @Sync(.broadcast) var stamp: Int = 0
    init() {}
}

/// Stands in for `CommitTools`: a non-`Sendable` class that travels in the query value only.
package final class ProbeCommitTools {
    var written: [String] = []
}

@PlainData
package struct ProbeLagPolicy: Sendable, Equatable {
    var closeAfterMillis: Int = 0
}

@PlainData
package struct ProbeAdapterMachine<State: StateNodeProtocol>: TurnMachine {
    var commits: Int = 0
    var lagPolicy: ProbeLagPolicy = ProbeLagPolicy()

    package enum Input: Sendable {
        case noop
    }

    package enum Effect: Sendable {}

    @PlainData
    package enum Key: Hashable, Sendable {
        case land
    }

    package enum Query {
        case syncPhase(state: State, diff: SyncTableBroadcastDiff<State>?, tools: ProbeCommitTools)
        case setLagPolicy(ProbeLagPolicy)
    }

    package struct Answer {
        package let committed: Int
        package let stamp: Int?
    }

    package typealias Output = String
    package typealias Reply = Int

    package func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    package mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {}

    package mutating func answer(_ query: Query, _ turn: inout Turn<Self>) -> Answer {
        switch query {
        case let .syncPhase(state, _, tools):
            if !turn.isLive(.land) { _ = turn.start(.land) }
            commits += 1
            tools.written.append("commit \(commits)")
            turn.emit("committed \(commits)", for: .land)
            let stamp = (state as? TypeShapeProbeState)?.stamp
            return Answer(committed: commits, stamp: stamp)
        case let .setLagPolicy(policy):
            lagPolicy = policy
            return Answer(committed: commits, stamp: nil)
        }
    }
}

actor TypeShapeProbeHost {}

package actor ProbeAdapter<State: StateNodeProtocol>: TurnActor {
    package let core: TurnCore<ProbeAdapterMachine<State>>
    nonisolated let host: TypeShapeProbeHost
    private(set) var flushed: [String] = []

    package nonisolated var unownedExecutor: UnownedSerialExecutor { host.unownedExecutor }

    init(host: TypeShapeProbeHost) {
        self.host = host
        self.core = TurnCore(ProbeAdapterMachine<State>(), queueLimit: 64, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    }

    @concurrent package nonisolated func perform(_ effect: ProbeAdapterMachine<State>.Effect) async -> ProbeAdapterMachine<State>.Input? {}

    package func flush(_ outputs: consuming [String]) {
        for output in outputs { flushed.append(output) }
    }

    /// The nested call's shape: synchronous, from the host's executor, as the keeper's `callOut`
    /// reaches `runSyncPhaseInTurn` (LKT:104).
    func commit(_ state: State) -> (committed: Int, stamp: Int?, flushedNow: Int, written: [String]) {
        // The tools are built in the actor's segment and never leave it, as `CommitTools` is.
        let tools = ProbeCommitTools()
        let answer = query(.syncPhase(state: state, diff: nil, tools: tools))
        return (answer.committed, answer.stamp, flushed.count, tools.written)
    }

    func setLagPolicy(_ policy: ProbeLagPolicy) {
        _ = query(.setLagPolicy(policy))
    }

    func lagPolicy() -> ProbeLagPolicy {
        core.read { $0.lagPolicy }
    }
}

@Suite("Probe: the adapter machine's type shape (#546 P8)")
struct AdapterTypeShapeProbe {
    @Test("A generic machine with a State-typed query on a borrowed executor answers in place")
    func genericMachineAnswers() async {
        let host = TypeShapeProbeHost()
        let adapter = ProbeAdapter<TypeShapeProbeState>(host: host)
        var state = TypeShapeProbeState()
        state.stamp = 7
        let result = await adapter.commit(state)
        await adapter.setLagPolicy(ProbeLagPolicy(closeAfterMillis: 500))
        let policy = await adapter.lagPolicy()
        print("P8 answer=\(result.committed) stamp=\(String(describing: result.stamp)) flushedNow=\(result.flushedNow) tools=\(result.written) policy=\(policy.closeAfterMillis)")
        #expect(result.committed == 1)
        #expect(result.stamp == 7)
        #expect(result.flushedNow == 1, "the output left before query returned (adapter idle)")
        #expect(result.written == ["commit 1"])
        #expect(policy.closeAfterMillis == 500, "configuration set after init through a query")
    }
}
