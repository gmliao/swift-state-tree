import SwiftStateTreeTestSupport
import Testing

struct EventLogTests {
    @Test("Cancelling a task group ends an unsatisfied EventLog wait promptly")
    func cancelledEventLogWait() async {
        let start = ContinuousClock.now
        let result = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await EventLog().waitFor("never") }
            group.cancelAll()
            return await group.next()
        }
        let elapsed = start.duration(to: .now)
        #expect(result == false)
        #expect(elapsed < .seconds(5))
    }

    @Test("Append and cancellation settle a registered EventLog wait once", arguments: [true, false])
    func appendAndCancel(cancelFirst: Bool) async throws {
        let log = EventLog()
        let started = EventLog()
        let wait = Task {
            await log.waitFor { events in
                if events.isEmpty { started.append("checking") }
                return events.contains("ready")
            }
        }
        defer { wait.cancel() }
        try #require(await started.waitFor("checking"))
        // The predicate runs under the log lock. Taking it here observes completed registration.
        try #require(log.waiterCount == 1)
        if cancelFirst {
            wait.cancel()
            // A stale waiter would be resumed twice by the matching append.
            try #require(log.waiterCount == 0)
            log.append("ready")
        } else {
            log.append("ready")
            wait.cancel()
        }
        let result = await wait.value
        #expect(result == !cancelFirst)
        #expect(log.waiterCount == 0)
    }

    @Test("An already cancelled wait succeeds only if the event is present", arguments: [true, false])
    func alreadyCancelledWait(eventPresent: Bool) async {
        let log = EventLog()
        if eventPresent { log.append("ready") }
        let wait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let start = ContinuousClock.now
            let result = await log.waitFor("ready")
            return (result, start.duration(to: .now))
        }
        let (result, elapsed) = await wait.value
        #expect(result == eventPresent)
        #expect(elapsed < .seconds(5))
    }
}
