import Foundation
import SwiftStateTurns
import Testing

// #1239, §4.8's tripwire (D27): no user code after a flow step's final check. The engine sets
// `FlowTripwire`'s flag from the check to the end of the commit or the settlement; the cases
// that trap run in a child process. Debug builds only. The deciding tripwire's cases are in
// FlowDecidingTripwireTests.

#if DEBUG
private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private func stderr(_ result: ExitTest.Result?) -> String {
    String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
}

@Suite("#1239: the D27 commit tripwire", .timeLimit(.minutes(1)))
struct FlowTripwireTests {
    // MARK: the commit flag (D27, §4.8): no user code after the final check

    @Test("D27: user code entered in a step's part 3 stops the process, naming the entry")
    func userCodeInPartThree() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            FlowTripwire.committing { FlowTripwire.userCode("a LandOps entry") }
        }
        #expect(stderr(result).contains("a LandOps entry entered after a flow step's final check"), "\(stderr(result))")
    }

    @Test("D27: an exit body run after the check (the mutation supersedeAfterCheck) stops the process")
    func anExitBodyAfterTheCheck() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let claim: FlowLink<FlowProbeMachine> = .validate(
                "intake", supersedes: { _ in FlowScope("p1") }, acquires: nil, decision: tripwireDecision)
            let wait: FlowLink<FlowProbeMachine> = .gate("leave", maxRuns: 2) { _, value, wake in
                wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
            }
            let flow = FlowDefinition<FlowProbeMachine>(
                name: "join", links: [claim, wait], commitLink: 1, kind: .flow,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in .failed(error) })
            let actor = FlowProbeActor([flow], mutations: .supersedeAfterCheck)
            let first = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
            _ = await actor.fixture.reach("barrier wait #1")
            _ = try? await actor.sendAndWait(.begin(definition: 0, value: 2), cancellation: .ignoresCancel)
            _ = await first.result
        }
        #expect(stderr(result).contains("an exit body entered after a flow step's final check"), "\(stderr(result))")
    }

    @Test("D27: a commit's hold release runs in part 3 (a host callback, allowed), and nothing else of the step does")
    func aCommitsReleaseIsPartThree() async throws {
        let reserve: FlowLink<FlowProbeMachine> = .validate(
            "reserve", supersedes: nil, acquires: "reservation",
            decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
                // Part 1: the flag is clear while user code runs.
                model.log.append("apply committing \(FlowTripwire.isCommitting)")
                model.reservations += 1
                return value
            }))
        let flow = FlowDefinition<FlowProbeMachine>(
            name: "sync", links: [reserve, .validate("insert", supersedes: nil, acquires: nil, decision: tripwireDecision)],
            commitLink: 1, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        let actor = FlowProbeActor([flow])
        #expect(try await actor.sendAndWait(.begin(definition: 0, value: 4), cancellation: .ignoresCancel) == 4)
        let log = await actor.log
        #expect(log.contains("apply committing false"), "\(log)")
        #expect(await actor.read { $0.releasesInPartThree } == [true])
        #expect(!FlowTripwire.isCommitting)
        await actor.send(.end)
    }

    @Test("D27: a failed check with a provisional hold settles in part 3: the hold is released there and no exit body runs")
    func aFailedCheckReleasesInPartThree() async throws {
        let exits = Count()
        let reserve: FlowLink<FlowProbeMachine> = .validate(
            "reserve", supersedes: nil, acquires: "reservation",
            decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
                model.reservations += 1
                return value
            }))
        let flow = FlowDefinition<FlowProbeMachine>(
            name: "sync", links: [reserve, .validate("insert", supersedes: nil, acquires: nil, decision: tripwireDecision)],
            commitLink: 1, kind: .flow,
            onDrain: { _, _ in exits.bump(); return .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in exits.bump(); return .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in exits.bump(); return .failed(CancellationError()) },
            onFailure: { _, _, error in exits.bump(); return .failed(error) })
        let actor = FlowProbeActor([flow])
        actor.board.fail("gate closed")
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 4), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("begun #1"))
        #expect(await actor.read { $0.releasesInPartThree } == [true])
        #expect(await actor.reservations == 0)
        #expect(exits.count == 0, "an exit body ran in a settled step")
        await actor.send(.end)
        _ = await raceHangBound(task)
    }
}
#endif
