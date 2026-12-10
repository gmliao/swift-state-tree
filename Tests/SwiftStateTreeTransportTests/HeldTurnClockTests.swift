// The shared test clock (`HeldTurnClock`, test support): a cancelled sleep leaves the clock at
// once, as `CoreDiffClock`'s do (Review on #1236).

import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurns
@testable import SwiftStateTree

@Suite("HeldTurnClock")
struct HeldTurnClockTests {
    @Test("a cancelled sleep returns and is no longer parked; the others keep their instants")
    func cancelledSleepLeaves() async {
        let clock = HeldTurnClock()
        let start = clock.now
        let instants = (1...3).map { start + .seconds($0) }
        let sleepers = instants.map { instant in Task { await clock.sleep(until: instant) } }
        for instant in instants {
            #expect(await clock.waitForSleep(until: instant))
        }
        // Each logged its sleep before parking: wait until all three are parked.
        while clock.parkedSleeps < 3 { await Task.yield() }
        sleepers[1].cancel()
        let cancelled = sleepers[1]
        let returned = await raceDeadline(.seconds(5)) { await cancelled.value }
        guard case .finished = returned else {
            Issue.record("the cancelled sleep didn't return")
            clock.advance(to: start + .seconds(3))
            return
        }
        #expect(clock.parkedSleeps == 2, "the cancelled sleep stayed parked")
        clock.advance(to: start + .seconds(3))
        for sleeper in sleepers { await sleeper.value }
        #expect(clock.parkedSleeps == 0)
    }
}
