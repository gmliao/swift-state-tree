import Foundation
import Testing

/// Census rows for the join answer's decision (#546 B3-3d 1c-2e): the cell decides every answer,
/// so the old end chain's names are gone, the decision reads the transport's ledger once, and no
/// Transport source ends the adapter's core while a join's caller may wait in it.
@Suite("The join answer's decision: census (#546 B3-3d 1c-2e)")
struct JoinAnswerCensusTests {
    private static let transportSources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SwiftStateTreeTransport")

    private static func sources() throws -> [(name: String, text: String)] {
        let files = try FileManager.default.contentsOfDirectory(at: transportSources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// The code lines of `text`: a line whose first non-blank characters start a comment isn't one.
    private static func codeLines(_ text: String) -> [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: false).filter {
            !$0.drop { $0 == " " || $0 == "\t" }.hasPrefix("//")
        }
    }

    @Test("The old end chain's names are gone from the Transport sources")
    func deletedNamesAreGone() throws {
        let deleted = [
            "joinEndDecide", "joinEndBind", "pendingJoinEnds", "PendingJoinEnd", "nextJoinEndKey",
            "joinEndFinish", "checkJoinAnswerCell", "joinAnswerCellDisagreement", "needsEntryRead",
            "bindActRan", "proceedToBind", "answerJoinEnd", "refuseJoinEndAsStale",
            "sendingJoinResponse", "joinResponseSent", "sendingInitialSync", "sendJoinResponse",
            // #1333: the legacy join's entries.
            "syncStateForNewPlayer", "completedInTurn",
        ]
        var found: [String] = []
        for (name, text) in try Self.sources() {
            for line in Self.codeLines(text) {
                for word in deleted where line.contains(word) { found.append("\(name): \(word)") }
            }
        }
        #expect(found.isEmpty, "the old end chain's names are still in the sources: \(Set(found).sorted())")
    }

    @Test("The decision reads the transport's ledger once")
    func decisionReadsTheLedgerOnce() throws {
        let text = try #require(try Self.sources().first { $0.name == "TransportAdapter.swift" }?.text)
        let start = try #require(text.range(of: "    func decideJoinAnswer("), "the decision's function")
        let end = try #require(text.range(of: "// MARK: - The join answer's decision ends here", range: start.upperBound..<text.endIndex),
                               "the marker after the decision's helpers")
        let region = String(text[start.lowerBound..<end.lowerBound])
        let reads = Self.codeLines(region).reduce(0) { $0 + $1.matches(of: /\b(mappedConnectionEnded|connectionEnded)\(/).count }
        #expect(reads == 1, "the decision and its helpers read the ledger \(reads) times: one snapshot serves every branch (C-F6)")
    }

    @Test("No Transport source ends the adapter's core or the join answers' key")
    func noSourceEndsTheCore() throws {
        // Whoever adds such an end must first resume every caller in `joinAnswerCallers` with
        // `MembershipItemRefused.ended`, as the decision's missing-answer exit does: an ended core
        // steps no `.joinAnswered`, so a caller left there would wait forever.
        var found: [String] = []
        for (name, text) in try Self.sources() {
            for line in Self.codeLines(text) where line.contains(/\bturn\.(endAll|close)\(\)|\.end\(\.joinAnswers\b/) {
                found.append("\(name): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(found.isEmpty, "a Transport source ends the adapter's core; resume joinAnswerCallers there first: \(found)")
    }
}
