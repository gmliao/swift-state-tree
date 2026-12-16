// Tests/SwiftStateTurnsMacrosTests/HarnessOnlyLintTests.swift
//
// #1637 (Review's F3 on #1650): `FlowAnswerToken.harness()` and `FlowStep(harnessCall:)` make a
// step's answer token and step outside the engine, for `FlowHarness` only. They are `package`
// because the harness is another module, and `@_spi` needs a public declaration. A host module
// that called them could answer a caller the engine didn't hand it, so this pins every call to
// `Sources/SwiftStateTurnsTesting`.

import Foundation
import Testing

enum HarnessOnlyLint {
    /// Where the calls may be: the harness's module, and the declarations' own file.
    static let allowed: [String] = ["Sources/SwiftStateTurnsTesting/", "Sources/SwiftStateTurns/FlowStep.swift"]

    /// The calls and references (an alias, `let make = FlowAnswerToken.harness`) on a line that
    /// isn't a comment.
    static func calls(in source: String) -> Int {
        source.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { count, line in
            let code = line.drop { $0 == " " || $0 == "\t" }
            if code.hasPrefix("//") { return count }
            return count + line.matches(of: /FlowAnswerToken\s*\.\s*harness\b|\.harness\s*\(\s*\)|harnessCall\s*:/).count
        }
    }
}

@Suite("FlowHarness's token and step factories are called only from the harness (#1637)")
struct HarnessOnlyLintTests {
    @Test("The counter finds each spelling and skips comments")
    func counter() {
        let fixture = """
        let token = FlowAnswerToken.harness()
        body(&m, &f, FlowStep(harnessCall: 1), wake, .harness())
        // FlowAnswerToken.harness() in a comment
        let make = FlowAnswerToken.harness
        """
        #expect(HarnessOnlyLint.calls(in: fixture) == 4)
    }

    @Test("The repository: no call outside the harness's module")
    func repository() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String: Int] = [:]
        for path in try swiftFiles(under: root, in: ["Sources", "Examples"]) {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let count = HarnessOnlyLint.calls(in: source)
            if count > 0 { found[path] = count }
        }
        // The harness calls them: a scan that finds nothing has lost its root.
        try #require(found.keys.contains { $0.hasPrefix("Sources/SwiftStateTurnsTesting/") }, "no harness call found: the scan's root moved")
        let outside = found.filter { path, _ in !HarnessOnlyLint.allowed.contains { path.hasPrefix($0) } }
        #expect(outside.isEmpty, """
            FlowAnswerToken.harness() / FlowStep(harnessCall:) called outside the harness: \(outside.sorted { $0.key < $1.key }). \
            They make an answer token the engine didn't hand out; only FlowHarness may (#1637).
            """)
    }
}
