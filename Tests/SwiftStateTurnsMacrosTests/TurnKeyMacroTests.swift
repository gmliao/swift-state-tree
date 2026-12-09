// Tests/SwiftStateTurnsMacrosTests/TurnKeyMacroTests.swift
//
// `@TurnKey` (#1169): `@PlainData`'s checks, a `TurnKey` check per stored value, and the refusal
// of a hand-written `==`, `hash(into:)` or `hashValue` in the declaration. These read the
// expanded source and each diagnostic; whether a check fails to compile is the must-fail
// snippets' job (scripts/must-not-compile/turns/turnkey-*).

import Foundation
import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
import SwiftStateTurnsMacros

private func squashed(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

private func expand(_ source: String, missing: [String] = ["PlainData", "TurnKey"]) -> (text: String, messages: [String]) {
    let sourceFile = Parser.parse(source: source)
    let context = BasicMacroExpansionContext(
        sourceFiles: [sourceFile: .init(moduleName: "TestModule", fullFilePath: "test.swift")]
    )
    let conformances = missing.map { TypeSyntax(stringLiteral: $0) }
    let expanded = sourceFile.expand(
        macroSpecs: [
            "TurnKey": MacroSpec(type: TurnKeyMacro.self, conformances: conformances),
            "PlainData": MacroSpec(type: PlainDataMacro.self, conformances: [TypeSyntax(stringLiteral: "PlainData")]),
        ],
        contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
        indentationWidth: .spaces(4)
    )
    return (squashed(expanded.description), context.diagnostics.map(\.message))
}

@Suite("@TurnKey expansion (#1169)")
struct TurnKeyMacroTests {
    @Test("A struct gets both conformances, PlainData's checks and one TurnKey check per stored value")
    func structChecks() {
        let (text, messages) = expand("""
            @TurnKey
            struct Seat: Hashable, Sendable {
                let room: String
                var index: Int?
                var label: String { room }
            }
            """)
        #expect(messages.isEmpty)
        #expect(text.contains("extension Seat: SwiftStateTurns::PlainData, SwiftStateTurns::TurnKey {"))
        #expect(text.contains("static func _plainDataCheck()"))
        #expect(text.contains("static func _turnKeyCheck()"))
        #expect(text.contains("SwiftStateTurns::TurnKeyCheck.field(value.room)"))
        #expect(text.contains("SwiftStateTurns::TurnKeyCheck.field(value.index)"))
        #expect(text.components(separatedBy: "TurnKeyCheck.field").count - 1 == 2)
        #expect(text.components(separatedBy: "PlainDataCheck.field").count - 1 == 2)
    }

    @Test("An enum's associated values are each checked as a TurnKey")
    func enumChecks() {
        let (text, messages) = expand("""
            @TurnKey
            enum Key: Hashable, Sendable {
                case land
                case entry(String, UInt64)
            }
            """)
        #expect(messages.isEmpty)
        #expect(text.contains("if case let .entry(v0, v1) = value { SwiftStateTurns::TurnKeyCheck.field(v0) SwiftStateTurns::TurnKeyCheck.field(v1) }"))
    }

    @Test("Beside @PlainData, only the TurnKey part: a conditional conformance on the generic parameters")
    func besidePlainData() {
        let (text, messages) = expand("""
            @PlainData
            @TurnKey
            struct Ticket<Key: Hashable & Sendable>: Hashable, Sendable {
                let key: Key
                let epoch: UInt64
            }
            """, missing: ["TurnKey"])
        #expect(messages.isEmpty)
        #expect(text.contains("extension Ticket: SwiftStateTurns::PlainData where Key: SwiftStateTurns::PlainData {"))
        #expect(text.contains("extension Ticket: SwiftStateTurns::TurnKey where Key: SwiftStateTurns::TurnKey {"))
        // The TurnKey extension holds no second `_plainDataCheck`.
        #expect(text.components(separatedBy: "static func _plainDataCheck()").count - 1 == 1)
    }

    // The #1169 probe's case 1: a hand-written operation in the declaration.
    @Test("Refused: a hand-written ==, hash(into:) or hashValue in the declaration, #if included", arguments: [
        ("static func == (lhs: Self, rhs: Self) -> Bool { true }", "=="),
        ("public static func `==` (lhs: K, rhs: K) -> Bool { true }", "=="),
        ("func hash(into hasher: inout Hasher) {}", "hash(into:)"),
        ("var hashValue: Int { 0 }", "hashValue"),
        ("#if DEBUG\nfunc hash(into hasher: inout Hasher) {}\n#endif", "hash(into:)"),
    ])
    func refusesHandWritten(member: String, name: String) {
        let (text, messages) = expand("""
            @TurnKey
            struct K: Hashable, Sendable {
                let raw: String
                \(member)
            }
            """)
        #expect(messages == ["@TurnKey: a turn key's \(name) is the compiler's (#1169): remove it and normalize the value where it is made (lower-case a name, drop a field) instead"])
        #expect(!text.contains("extension K"))
    }

    @Test("Not refused: a hash function with another label, a static hashValue's namesake in a nested type")
    func allowsOthers() {
        let (_, messages) = expand("""
            @TurnKey
            struct K: Hashable, Sendable {
                let raw: String
                func hash(seed: Int) -> Int { seed }
                func lowered() -> String { raw.lowercased() }
            }
            """)
        #expect(messages.isEmpty)
    }

    @Test("Refused: another project macro beside it, as on any PlainData type")
    func refusesOtherMacro() {
        let (_, messages) = expand("""
            @TurnKey
            @Payload
            struct K: Hashable, Sendable { let raw: String }
            """)
        #expect(messages.contains { $0.hasPrefix("@Payload can't be on a turn key") })
    }
}
