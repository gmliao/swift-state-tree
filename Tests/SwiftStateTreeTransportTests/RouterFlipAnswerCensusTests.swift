import Foundation
import Testing

// #546 B3-3c: the router answers an in-turn join's flip from the attempt's mailbox
// (`JoinAttemptEnd`), in its own segment; no router task waits for a flip.
@Suite("The router's flip answer: no task waits for a flip (#546 B3-3c)")
struct RouterFlipAnswerCensusTests {
    static let routerSource = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SwiftStateTreeTransport/LandRouter.swift")

    @Test("LandRouter.swift awaits no flip: no awaitJoined, no awaitFlip")
    func routerAwaitsNoFlip() throws {
        let text = try String(contentsOf: Self.routerSource, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .filter { _, line in
                let code = line.split(separator: "//", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                return code.contains("awaitJoined(") || code.contains("awaitFlip(")
            }
            .map { "LandRouter.swift:\($0.offset + 1): \($0.element.trimmingCharacters(in: .whitespaces))" }
        #expect(lines.isEmpty, "a router task waits for a flip:\n\(lines.joined(separator: "\n"))")
    }
}
