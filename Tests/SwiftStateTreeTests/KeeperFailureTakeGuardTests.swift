import Testing
@testable import SwiftStateTree
import SwiftStateTurns

#if DEBUG
// #1371 (Review's nit): the failure take points at the step's `turn`, and a flow engine entry
// holds the same `&turn`. A closure take tripped exclusivity checking on that overlap; a
// pointer doesn't, so debug builds trap it with a flag the entry's frame sets and clears.
// Pinned by reading only: the set and the clear in `KeeperFlowFrame` have no row, so a mutant that
// drops the set would survive these tests (the guard's trap itself is what the rows pin).
@Suite("A failure take inside a flow engine entry traps in debug (#1371)")
struct KeeperFailureTakeGuardTests {
    /// A take that is never called through its pointer: the guard traps before the pointer is read.
    private static func take() -> KeeperFailureTake {
        KeeperFailureTake(turn: UnsafeMutablePointer<Turn<KeeperModel>>(bitPattern: 0x10)!)
    }

    @Test("a take run inside an engine entry stops the process, naming the overlap")
    func aTakeInsideAnEntryTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let take = KeeperFailureTakeGuardTests.take()
            take.entry.inEntry = true
            take.call()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("failure take ran inside a flow engine entry"), "\(text)")
    }

    @Test("outside an entry the guard lets the take through")
    func aTakeOutsideAnEntryPasses() {
        let take = Self.take()
        take.assertOutsideEngineEntry()
        take.entry.inEntry = true
        take.entry.inEntry = false
        take.assertOutsideEngineEntry()
    }
}
#endif
