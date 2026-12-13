// `TurnCore.isInSegment` and `TurnCore.isReading` (#546 B1; plan
// Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md §3), the two reads the adapter's
// guard combines with `isStepping` (plan §4.2): a call into a core from code that core is running
// is refused before it queues, nests or stops the process. Each step of `SteppingMachine`
// (IsSteppingTests.swift) records both under its kind; each check reads that after the event.
//
// `isInSegment` is the driver's segment: the steps it runs after an entry's own (follow-ups,
// abandonments, mail) and their products, `flush` included. An entry's own step (a `send`, a
// `query`, a completion, a timer) runs outside it, where `isStepping` is the read that says so. `isReading` is an open `read` borrow only.

import Foundation
import SwiftStateTurns
import Testing

@Suite("TurnCore.isInSegment and isReading")
struct InSegmentAndReadingTests {
    @Test("isInSegment: true in the segment's steps and in flush; false in an entry's own step, between entries and in a read")
    func inSegmentMarksTheDriversSegment() async {
        let fixture = Fixture()
        let actor = SteppingActor(fixture: fixture)
        #expect(await actor.segmentAndReadOutsideSteps() == (between: [false, false], inRead: [false, true]))

        // `go` is an entry's own step; its follow-up steps in the segment that follows it.
        await actor.go()
        await fixture.reach("input")
        #expect(await actor.inSegment("input") == false, "an entry's own step runs before the segment")
        await fixture.reach("follow-up")
        #expect(await actor.inSegment("follow-up") == true)
        await fixture.reach("work started")
        fixture.open("work go")
        await fixture.reach("completion")
        #expect(await actor.inSegment("completion") == false, "a completion is an entry")
        #expect(actor.post(.ping))
        await fixture.reach("mail")
        #expect(await actor.inSegment("mail") == true)
        // A query made between steps is an entry: its answer's step runs outside the segment.
        #expect(await actor.ask() == "answer")
        #expect(await actor.inSegment("answer") == false)
        await actor.arm(seconds: 5)
        actor.clock.advance(to: 5)
        await fixture.reach("timer")
        #expect(await actor.inSegment("timer") == false, "a timer is an entry")

        #expect(await actor.segmentAndReadOutsideSteps() == (between: [false, false], inRead: [false, true]))
        let atFlush = await actor.inSegmentAtFlush
        #expect(!atFlush.isEmpty)
        #expect(atFlush.allSatisfy { $0 }, "flush runs inside the segment that drained the step")
    }

    @Test("isReading: true only inside a read; false in the step kinds checked here and in flush, true in a read made in flush")
    func readingOnlyInsideARead() async {
        let fixture = Fixture()
        let actor = SteppingActor(fixture: fixture)
        await actor.go()
        await fixture.reach("input")
        await fixture.reach("follow-up")
        await fixture.reach("work started")
        await actor.stop()
        await fixture.reach("abandoned")
        fixture.open("work go")
        await fixture.reach("late")
        #expect(await actor.ask() == "answer")
        // A cancel's abandonment steps in the segment after the cancelling send.
        #expect(await actor.inSegment("abandoned") == true)
        for kind in ["input", "follow-up", "abandoned", "late", "answer"] {
            #expect(await actor.reading(kind) == false, "\(kind)")
        }
        #expect(await actor.segmentAndReadOutsideSteps().inRead == [false, true])
        let atFlush = await actor.readingAtFlush
        #expect(!atFlush.isEmpty)
        #expect(atFlush.allSatisfy { !$0 })
        let inReadAtFlush = await actor.readingInReadAtFlush
        #expect(inReadAtFlush.count == atFlush.count)
        #expect(inReadAtFlush.allSatisfy { $0 }, "a read nested in a read opened inside flush is a read")
    }
}
