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

    // MARK: - Review r1 on #1260

    @Test("a commit through a wake entry hands its reply to the host, answered once")
    func wakeEntryCommitHandsTheReplyOver() async throws {
        let actor = FramedFlowActor()
        let task = Task { try await actor.sendAndWait(.begin(5, value: 3), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("framed request"))
        actor.fixture.open("framed result")
        // The ask was 3 * 100 + the empty log's count; the result's entry ran the commit.
        #expect(try await task.value == 300)
        #expect(await actor.handedOff == [300])
        #expect(await actor.doubleAnswers == 0)
        await actor.send(.end)
    }

    @Test("a worker's failure before the commit is answered directly, even when onFailure maps it to done")
    func preCommitWorkerFailureRepliesDirectly() async throws {
        let actor = FramedFlowActor()
        // A negative ask fails the worker.
        let task = Task { try await actor.sendAndWait(.begin(6, value: -1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("framed request"))
        actor.fixture.open("framed result")
        // `onFailure`'s `.done(0)`, sent by the engine: nothing reached the host.
        #expect(try await task.value == 0)
        #expect(await actor.handedOff.isEmpty)
        #expect(await actor.doubleAnswers == 0)
        await actor.send(.end)
    }

    @Test("a failed final check drops a staged handoff; the caller is answered once, by the end")
    func settledStepDropsTheHandoff() async throws {
        let actor = FramedFlowActor()
        let task = Task { try await actor.sendAndWait(.begin(5, value: 3), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("framed request"))
        // The result's entry runs the commit, then its final check fails: the step settles.
        await actor.send(.failChecks)
        actor.fixture.open("framed result")
        // The request closes when its result steps.
        #expect(await actor.waitForQuiescence(.requests))
        #expect(await actor.settledEntries == ["result"])
        #expect(await actor.handedOff.isEmpty)
        await actor.send(.end)
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await actor.handedOff.isEmpty)
        #expect(await actor.doubleAnswers == 0)
    }

    @Test("the typed begin returns the handoff, and the builder's repliesThroughHost survives end and add")
    func typedBeginHandsTheReplyOver() async throws {
        let behavior = FramedBehavior()
        #expect(FramedFlowMachine.typedHandoff().definition.repliesThroughHost)
        #expect(behavior.definitions[behavior.typedStart.index].repliesThroughHost)
        let actor = FramedFlowActor()
        #expect(try await actor.sendAndWait(.beginTyped(value: 4), cancellation: .ignoresCancel) == 4)
        #expect(await actor.handedOff == [4])
        #expect(await actor.frame.log == ["typed 4"])
        await actor.send(.end)
    }

    @Test("a builder chain that replies through its host with a link after its commit is refused")
    func typedLinkAfterTheCommitIsRefused() {
        let definition = FramedFlowMachine.flow("typed-after", call: Int.self)
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, _, value in value }
            .apply("after", yields: Int.self) { _, _, value in value }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .unsuperseded()
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .repliesThroughHost()
            .end().definition
        #expect(definition.buildRefusal?.contains("follows its commit point") == true)
    }

    @Test("a commit link out of range is a build refusal, not a trap")
    func commitLinkOutOfRangeIsRefused() {
        let definition = FlowDefinition<FramedFlowMachine>(
            name: "out-of-range", links: [], commitLink: 3, repliesThroughHost: true,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        #expect(definition.buildRefusal?.contains("isn't one of its 0 links") == true)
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

extension FlowHostFrameTests {
    @Test("F5-core: a framed host's teardown on a failed land files its request and keeps its frame writes; an ordinary entry still settles")
    func aTeardownKeepsItsFrameOnAFailedLand() async throws {
        let actor = FramedFlowActor()
        await actor.send(.failChecks)
        await actor.send(.beginTeardown(value: 3))
        #expect(await actor.stepSettled == false, "the teardown's begin settled")
        // The request left the step.
        try #require(await actor.fixture.reach("framed request"))
        actor.fixture.open("framed result")
        #expect(await actor.waitForQuiescence(.requests))
        // An ordinary begin on the failed land settles.
        _ = try? await actor.sendAndWait(.begin(0, value: 1), cancellation: .ignoresCancel)
        #expect(await actor.settledEntries == ["begin"])
        // The ask was 3 * 100 + the log's count (0); the teardown's result and commit wrote the frame.
        #expect(await actor.frame.log == ["resolved 300", "committed 300"])
        await actor.send(.end)
    }
}
