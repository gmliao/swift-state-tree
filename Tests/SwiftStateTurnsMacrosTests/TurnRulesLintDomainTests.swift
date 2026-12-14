// Tests/SwiftStateTurnsMacrosTests/TurnRulesLintDomainTests.swift
//
// The `domain` rule (#1533, PR 2) on the SwiftSyntax reader of TurnRulesLintTests.swift: a type
// that conforms to DomainMember (on its own declaration, or through a protocol that refines it)
// declares `let domain` as a stored member outside any `#if`, no other `domain`, and no
// `unownedExecutor`: the conformance supplies it, so a member can't name another executor than
// its domain's (P11 of Notes/plans/2026-12-14-turn-execution-domain.md). A conformance in an
// extension is a finding. The files of the core targets are exempt: they declare the protocol
// and its default.
//
// The fixtures are files under Tests/Fixtures/DomainRule, and both readers are checked against the
// same expected findings: this suite (the gate) and `scripts/lint-turns.sh --self-test` (the line
// reader, best effort). `good/` has no finding; `bad/expected.txt` lists the findings of `bad/` read
// together with `good/`. A row ending `swift-only` is a finding the line reader is known to miss: this
// suite expects it, the self-test requires the script not to report it.

import Foundation
import Testing

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/DomainRule")

private let messages: [(kind: String, message: String)] = [
    ("declares", TurnRulesLint.domainDeclares),
    ("stored", TurnRulesLint.domainStored),
    ("executor", TurnRulesLint.domainExecutor),
    ("retroactive", TurnRulesLint.domainRetroactive),
]

/// The fixture files under `set`: the path each stands for (the file name without `.fixture`) and its text.
private func files(_ set: String) throws -> [String: String] {
    let root = fixtures.appendingPathComponent(set)
    var found: [String: String] = [:]
    let walker = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    for case let url as URL in walker where url.pathExtension == "fixture" {
        let path = String(url.path.dropFirst(root.path.count + 1)).replacingOccurrences(of: "\\", with: "/")
        found[String(path.dropLast(".fixture".count))] = try String(contentsOf: url, encoding: .utf8)
    }
    return found
}

private func findings(_ files: [String: String]) -> [String] {
    TurnRulesLint.check(files).filter { $0.contains("[domain]") }
}

@Suite("TurnRulesLint: domain")
struct TurnRulesLintDomainTests {
    @Test("The good fixtures have no finding, and are read")
    func good() throws {
        let good = try files("good")
        try #require(good.count >= 2, "found \(good.count) good fixture files under \(fixtures.path)")
        let report = findings(good)
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("The bad fixtures have the findings expected.txt lists, and no other")
    func bad() throws {
        let all = try files("good").merging(try files("bad")) { $1 }
        let text = try String(contentsOf: fixtures.appendingPathComponent("bad/expected.txt"), encoding: .utf8)
        var expected: [String] = []
        for row in text.split(separator: "\n") where !row.hasPrefix("#") && !row.isEmpty {
            let parts = row.split(separator: " ")
            let kind = try #require(messages.first { $0.kind == parts[1] }, "unknown kind in \(row)")
            expected.append("\(parts[0]): \(kind.message)")
        }
        try #require(expected.count > 20, "found \(expected.count) expected findings")
        let report = findings(all)
        // Compared as sets of lines: the report's text order puts line 10 before line 3.
        #expect(report.sorted() == expected.sorted(), "\(report.joined(separator: "\n"))")
    }
}
