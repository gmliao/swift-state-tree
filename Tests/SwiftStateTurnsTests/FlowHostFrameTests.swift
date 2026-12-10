import Testing
@testable import SwiftStateTurns
import SwiftStateTurnsTesting

/// #954 plan §7.5 (the maintainer's F): a link's body runs in its host's frame.
@Suite("Flow host frame")
struct FlowHostFrameTests {
    @Test("a validate link reads the host's frame and its apply writes the frame the host passed")
    func validateLinkWritesTheFrame() async throws {
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.begin(0, value: 7), cancellation: .ignoresCancel) == 7)
        #expect(try await actor.sendAndWait(.begin(0, value: 8), cancellation: .ignoresCancel) == 8)
        // The second decision read the first apply's write: one frame, carried by the host.
        #expect(await actor.frame.log == ["applied 7 after 0", "applied 8 after 1"])
        #expect(await actor.settledEntries.isEmpty)
        await actor.send(.end)
    }

    @Test("a prepare link reads the frame, and the decision on its result writes it")
    func prepareLinkReadsAndWritesTheFrame() async throws {
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.begin(0, value: 1), cancellation: .ignoresCancel) == 1)
        let task = Task { try await actor.sendAndWait(.begin(1, value: 3), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("framed request"))
        actor.fixture.open("framed result")
        // The ask was 3 * 100 + the frame's log count when `prepare` ran (1).
        #expect(try await task.value == 301)
        #expect(await actor.frame.log == ["applied 1 after 0", "resolved 301"])
        await actor.send(.end)
    }

    @Test("a settled entry tells the host, which drops only what that entry's links wrote")
    func settledEntryDropsItsOwnFrameWrites() async throws {
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.begin(0, value: 1), cancellation: .ignoresCancel) == 1)
        await actor.send(.failChecks)
        // The second begin's apply writes the frame, then the final check fails: the step settles.
        _ = try? await actor.sendAndWait(.begin(0, value: 2), cancellation: .ignoresCancel)
        #expect(await actor.settledEntries == ["begin"])
        // The earlier entry's write stays; the settled one's is gone.
        #expect(await actor.frame.log == ["applied 1 after 0"])
        await actor.send(.end)
    }

    @Test("an entry that returns before its step clears a stale settled flag")
    func earlyReturnClearsTheSettledFlag() async throws {
        let actor = FramedFlowActor()
        await actor.send(.failChecks)
        _ = try? await actor.sendAndWait(.begin(0, value: 2), cancellation: .ignoresCancel)
        #expect(await actor.stepSettled)
        // A result for no instance: the entry returns before any step.
        await actor.send(.result(FlowSeam(instance: FlowInstanceID(raw: 99), generation: Generation(raw: 1), link: 0, filing: 1), 5))
        #expect(await actor.stepSettled == false)
        await actor.send(.end)
    }

    // MARK: - The frame pull request's red-first cases (plan §7.5, rev 0.5.17–0.5.18)

    @Test("a resolve link that parks nothing runs the commit link in the same entry")
    func resolveLinkRunsTheCommitLinkInOneEntry() async throws {
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.begin(2, value: 5), cancellation: .ignoresCancel) == 5)
        #expect(await actor.frame.log == ["resolved 5", "committed 5"])
        await actor.send(.end)
    }

    @Test("a refusal at the commit link keeps the resolve link's apply (an exit, not a settle)")
    func commitRefusalKeepsTheResolveLinksApply() async throws {
        let actor = FramedFlowActor()
        await #expect(throws: ProbeRefusal.self) {
            try await actor.sendAndWait(.begin(2, value: -1), cancellation: .ignoresCancel)
        }
        #expect(await actor.frame.log == ["resolved -1"])
        #expect(await actor.settledEntries.isEmpty)
        await actor.send(.end)
    }

    @Test("a definition that replies through its host hands its reply to the entry's caller")
    func repliesThroughHostHandsTheReplyOver() async throws {
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.begin(3, value: 6), cancellation: .ignoresCancel) == 6)
        // The host answered it from the entry's result, not the engine's `flowReply`.
        #expect(await actor.handedOff == [6])
        await actor.send(.end)
    }

    @Test("a refusal of a definition that replies through its host is handed over too")
    func repliesThroughHostHandsTheRefusalOver() async throws {
        let actor = FramedFlowActor()
        await #expect(throws: ProbeRefusal.self) {
            try await actor.sendAndWait(.begin(3, value: -1), cancellation: .ignoresCancel)
        }
        #expect(await actor.handedOff == [-1])
        await actor.send(.end)
    }

    @Test("a definition that replies through its host is refused at build if a link follows its commit")
    func repliesThroughHostRefusesALinkAfterTheCommit() {
        let definitions = FramedFlowMachine.makeDefinitions()
        #expect(definitions[3].buildRefusal == nil)
        #expect(definitions[4].buildRefusal != nil)
    }

    @Test("the engine refuses to begin a definition with a build refusal, before link 0")
    func beginRefusesARefusedDefinition() async throws {
        let actor = FramedFlowActor()
        await #expect(throws: FlowError.self) {
            try await actor.sendAndWait(.begin(4, value: 2), cancellation: .ignoresCancel)
        }
        // No link ran, and nothing was handed to the host.
        #expect(await actor.frame.log.isEmpty)
        #expect(await actor.handedOff.isEmpty)
        await actor.send(.end)
    }

    @Test("a frameless host can't declare a definition that replies through its host")
    func framelessHostRefusesRepliesThroughHost() {
        let definition = FlowDefinition<NoBarrierFlowMachine>(
            name: "frameless", links: [], commitLink: nil, repliesThroughHost: true,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        #expect(definition.buildRefusal?.contains("no frame") == true)
    }

    @Test("the harness runs a framed host's link in the frame its caller passes, and returns it")
    func harnessRunsAFramedLink() throws {
        let definitions = FramedFlowMachine.makeDefinitions()
        let run = FlowHarness.run(definitions[0], link: "decide", model: FramedFlowMachine(),
                                  frame: FramedFrame(log: ["earlier"]), carried: 3)
        guard case .next(let value) = run.outcome else {
            Issue.record("expected the link to accept, got \(run.outcome)")
            return
        }
        #expect(value as? Int == 3)
        // `validate` read the caller's frame (one entry in its log), and `apply` wrote it.
        #expect(run.frame.log == ["earlier", "applied 3 after 1"])
    }
}
