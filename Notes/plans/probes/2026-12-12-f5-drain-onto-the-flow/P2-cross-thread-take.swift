import Foundation

// F5 plan probe P2 (throwaway): a post from another thread, made while a step runs, is taken
// by that step's `takeMail()`. The order is forced: the step blocks on a semaphore that the
// posting thread signals after its post.
@Suite("F5 P2: a cross-thread post seen by a mid-step take")
struct F5ProbeCrossThreadTake {
    @Test("a post from another thread during a step is taken by that step")
    func crossThreadPostIsTakenMidStep() async {
        let keeper = KeeperActor()
        await StepHooks.$duringStep.withValue({
            let posted = DispatchSemaphore(value: 0)
            let thread = Thread {
                _ = keeper.post(.transportFailed)
                posted.signal()
            }
            thread.start()
            posted.wait()
        }) {
            await keeper.send(.tick)
        }
        #expect(await keeper.failed == .transportFailed)
        #expect(await keeper.synced == 0, "the step's output went out after the post")
    }
}
