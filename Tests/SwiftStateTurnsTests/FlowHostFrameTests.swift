import Testing
@testable import SwiftStateTurns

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
}
