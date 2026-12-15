// #546 B3-3d 1c-2c: plan §R6.3's table as a total function, checked over the whole product of
// its flags against the table's rows and constraints.

import Testing
@testable import SwiftStateTreeTransport

@Suite("#546 B3-3d 1c-2c: the join answer's cell is a total function of its flags (§R6.3)")
struct JoinAnswerCellTests {
    /// Every combination of the eight flags.
    static let allFlags: [JoinAnswerFlags] = (0 ..< 256).map { bits in
        func bit(_ i: Int) -> Bool { bits & (1 << i) != 0 }
        return JoinAnswerFlags(inserted: bit(0), admitted: bit(1), ticketCurrent: bit(2), closed: bit(3), left: bit(4), failed: bit(5), waiterFailed: bit(6), landClosing: bit(7))
    }

    @Test("Each table row's flags select its cell, whatever the flags it leaves free")
    func rowsSelectTheirCells() {
        for f in Self.allFlags {
            let cell = JoinAnswerCell.of(f)
            let expected: JoinAnswerCell
            switch (f.inserted, f.admitted, f.ticketCurrent, f.closed, f.left, f.failed, f.waiterFailed || f.landClosing) {
            case (false, _, _, _, _, _, _): expected = .notInserted
            case (true, true, false, _, _, _, _): expected = .retired
            case (true, true, true, true, _, _, _): expected = .terminalAdmitted
            case (true, true, true, false, _, _, true): expected = .waiterFailed
            case (true, true, true, false, _, true, false): expected = .failedAfterAdmission
            case (true, true, true, false, _, false, false): expected = .bound
            case (true, false, _, _, true, _, _): expected = .detached
            case (true, false, _, true, false, _, _): expected = .terminalUnadmitted
            case (true, false, _, false, false, _, _): expected = .retryable
            }
            #expect(cell == expected, "\(f)")
        }
    }

    @Test("Z (the land closing) changes only an admitted, current, open answer's cell, to 4a (#548)")
    func landClosingChangesNoCell() {
        for f in Self.allFlags where !f.landClosing {
            var z = f
            z.landClosing = true
            let movesTo4a = f.inserted && f.admitted && f.ticketCurrent && !f.closed
            #expect(JoinAnswerCell.of(z) == (movesTo4a ? .waiterFailed : JoinAnswerCell.of(f)), "\(f)")
        }
    }

    @Test("Only bound commits the hold; every inserted cell but bound owes a leave; only the terminal cells owe the clear")
    func owedColumns() {
        for cell in JoinAnswerCell.allCases {
            #expect(cell.commitsHold == (cell == .bound))
            #expect(cell.owesLeave == (cell != .notInserted && cell != .bound))
            #expect(cell.owesLastSessionClear == (cell == .terminalAdmitted || cell == .terminalUnadmitted))
        }
    }
}
