import Foundation
import SwiftStateTurns
import Testing

// #1227 round 2 (MF1): a host whose access is the default (`Never`) writes no `withAccess`, and
// its workers' plain act takes the engine's access-free path. Before, the plain act was built on
// the value act, which asked the host for its access: a `Never` host's `withAccess` can only trap.

/// The host's behavior: its two flows (0: the plain act; 1: a value act, a mistake on this
/// host), and what its worker's act saw.
final class PlainActBehavior: Sendable {
    let definitions: [FlowDefinition<PlainActMachine>]
    let acts = ActCount()

    init() {
        let acts = acts
        func flow(_ name: String, _ run: @escaping FlowRun<PlainActMachine>) -> FlowDefinition<PlainActMachine> {
            let link: FlowLink<PlainActMachine> = .prepare(
                "work", deadline: nil, runsIn: .completion, prepare: { _, value in value }, run: run,
                decision: FlowDecision(validate: { _, value in .accept(value) },
                                       apply: { model, value, _ in model.committed.append(value as! Int); return value }))
            return FlowDefinition(name: name, links: [link], commitLink: 0, kind: .flow,
                                  onDrain: { _, _ in .refused(TurnError.closed) },
                                  onSuperseded: { _, _ in .refused(TurnError.closed) },
                                  onCancelled: { _, _ in .failed(CancellationError()) },
                                  onFailure: { _, _, error in .failed(error) })
        }
        definitions = [
            flow("plain act") { ask, worker in
                let current = await worker.interimAct { acts.bump() }
                return current ? ask : 0
            },
            flow("value act") { ask, worker in
                _ = await worker.interimAct { _ -> Int in 1 }
                return ask
            },
        ]
    }
}

/// The acts a worker made, counted under a lock.
final class ActCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// The `Never`-access host: it conforms to `FlowFenceHost` and writes nothing for it.
actor PlainActActor: TurnActor, FlowFenceHost {
    let core: TurnCore<PlainActMachine>
    nonisolated let behavior: PlainActBehavior

    init() {
        let behavior = PlainActBehavior()
        self.behavior = behavior
        core = TurnCore(machine: PlainActMachine(), behavior: behavior, queueLimit: 64, maxReleasesPerBatch: 16,
                        clock: TestClock(fixture: Fixture()))
    }

    @concurrent nonisolated func perform(_ effect: PlainActMachine.Effect) async -> PlainActMachine.Input? {
        switch effect {
        case .flow(let seam, let call): .result(seam, await flowRun(seam, call, behavior: behavior))
        }
    }
    func flush(_: consuming [Int]) {}

    var committed: [Int] { core.read { $0.committed } }
}

@Suite("Flow: the plain act on a host with no access (#1227 round 2)")
struct FlowPlainActHostTests {
    @Test("A host whose access is Never writes no withAccess; its worker's plain act runs and the flow commits")
    func thePlainActRunsOnANeverHost() async throws {
        let actor = PlainActActor()
        let reply = try await actor.sendAndWait(.begin(definition: 0, value: 7), cancellation: .ignoresCancel)
        #expect(reply == 7)
        #expect(actor.behavior.acts.count == 1, "the plain act's body didn't run")
        #expect(await actor.committed == [7])
    }

    @Test("A value act on a host whose access is Never stops the process, naming the rule, before its body runs")
    func aValueActOnANeverHostStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let actor = PlainActActor()
            _ = try? await actor.sendAndWait(.begin(definition: 1, value: 7), cancellation: .ignoresCancel)
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("FlowAccess is Never"), "\(text)")
    }
}
