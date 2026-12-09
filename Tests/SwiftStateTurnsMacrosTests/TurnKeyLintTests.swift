// Tests/SwiftStateTurnsMacrosTests/TurnKeyLintTests.swift
//
// The turn-key rule (#1169, D47), on SwiftSyntax's tokens: a turn machine's `Key`,
// `BarrierKey` and `FollowUpSlot` are `TurnKey`s, whose `==` and `hash` `@TurnKey` generates.
// Because the macro declares those members, the compiler refuses a second one for the type in
// an unconstrained extension (every key states `Hashable` on its declaration, so a constrained
// one is never the witness),
// and a file-scope or protocol-default `==` never becomes the witness (#1180's probe). The
// macro refuses one in the declaration, and its field checks refuse a stored value that isn't
// a `TurnKey`. What is left for this lint is a conformance that skips the macro: a hand-written
// `TurnKey` conformance, its `_turnKeyCheck` witness, an alias of `TurnKey`, or a use of the
// macro's `TurnKeyCheck` helper, outside the core (Sources/SwiftStateTurns/), where the
// built-in types' conformances live. There is no escape, in tests either (the maintainer's
// decision on #1180).

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

enum TurnKeyLint {
    static let conformance = "a hand-written TurnKey conformance; use @TurnKey"
    static let witness = "a hand-written _turnKeyCheck; only @TurnKey writes it"
    static let helper = "TurnKeyCheck is for @TurnKey's expansion only: an alias or extension of it can add an overload that lets any type pass the checks, or a more specific equal or hash the generated members would call"
    static let alias = "a typealias for TurnKey lets a type conform without @TurnKey"

    static func isCore(_ path: String) -> Bool {
        path.hasPrefix("Sources/SwiftStateTurns/")
    }

    /// The findings in one file at `path`; none in the core.
    static func findings(in source: String, path: String) -> [PlainDataFinding] {
        guard !isCore(path) else { return [] }
        let tree = Parser.parse(source: source)
        let visitor = TurnKeyVisitor(converter: SourceLocationConverter(fileName: "", tree: tree))
        visitor.walk(tree)
        var seen: Set<Int> = []
        return visitor.found.filter { seen.insert($0.line).inserted }
    }
}

private final class TurnKeyVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var found: [PlainDataFinding] = []

    init(converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    private func note(_ node: some SyntaxProtocol, _ message: String) {
        found.append(PlainDataFinding(line: node.startLocation(converter: converter).line, message: message))
    }

    private func identifier(_ token: TokenSyntax) -> String? {
        guard case .identifier(let text) = token.tokenKind else { return nil }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
    }

    private func namesTurnKey(_ type: some SyntaxProtocol) -> Bool {
        type.tokens(viewMode: .sourceAccurate).contains { identifier($0) == "TurnKey" }
    }

    private func conformsThrough(_ type: TypeSyntax) -> Bool {
        if let paren = type.as(TupleTypeSyntax.self), paren.elements.count == 1, let only = paren.elements.first {
            return conformsThrough(only.type)
        }
        if let composition = type.as(CompositionTypeSyntax.self) {
            return composition.elements.contains { conformsThrough($0.type) }
        }
        if let named = type.as(IdentifierTypeSyntax.self) { return identifier(named.name) == "TurnKey" }
        if let member = type.as(MemberTypeSyntax.self) { return identifier(member.name) == "TurnKey" }
        return false
    }

    /// `_turnKeyCheck` named by a macro declaration's `names:` (the `@TurnKey` declaration).
    private func namesMacroRoleMember(_ token: TokenSyntax) -> Bool {
        var node: Syntax? = token.parent
        while let current = node {
            if let attribute = current.as(AttributeSyntax.self) {
                return attribute.attributeName.trimmedDescription == "attached"
                    && attribute.parent?.parent?.is(MacroDeclSyntax.self) == true
            }
            node = current.parent
        }
        return false
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        switch identifier(token) {
        case "_turnKeyCheck" where !namesMacroRoleMember(token): note(token, TurnKeyLint.witness)
        case "TurnKeyCheck": note(token, TurnKeyLint.helper)
        default: break
        }
        return .visitChildren
    }

    override func visit(_ node: InheritanceClauseSyntax) -> SyntaxVisitorContinueKind {
        let conforms = node.parent.map {
            $0.is(StructDeclSyntax.self) || $0.is(ClassDeclSyntax.self) || $0.is(EnumDeclSyntax.self)
                || $0.is(ActorDeclSyntax.self) || $0.is(ExtensionDeclSyntax.self)
        } ?? false
        if conforms, node.inheritedTypes.contains(where: { namesTurnKey($0.type) }) {
            note(node, TurnKeyLint.conformance)
        }
        return .visitChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        if conformsThrough(node.initializer.value) { note(node.initializer, TurnKeyLint.alias) }
        return .visitChildren
    }

}

/// The repository's root, from this file's path.
private let turnKeyRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The findings in `paths` under `root`, as `path:line: message`, sorted.
func scanTurnKeys(_ paths: [String], under root: URL) async throws -> [String] {
    try paths
        .flatMap { path in
            TurnKeyLint.findings(in: try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), path: path)
                .map { "\(path):\($0)" }
        }
        .sorted()
}

@Suite("Turn-key rule (lint on SwiftSyntax, #1169)")
struct TurnKeyLintTests {
    @Test("The repository: no hand-written TurnKey conformance outside the core")
    func repository() async throws {
        let files = try swiftFiles(under: turnKeyRepositoryRoot, in: ["Sources", "Tests", "Examples", "Benchmarks"])
        #expect(files.count > 300, "found \(files.count) Swift files under \(turnKeyRepositoryRoot.path)")
        // Each top was walked: Sources alone has more than 300 files.
        for top in ["Sources/", "Tests/", "Examples/", "Benchmarks/"] {
            #expect(files.contains { $0.hasPrefix(top) }, "no Swift file under \(top)")
        }
        #expect(files.contains("Tests/SwiftStateTurnsTests/TurnKeyGeneratedTests.swift"))
        let report = try await scanTurnKeys(files, under: turnKeyRepositoryRoot)
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("Refused outside the core: a hand-written conformance, its witness, the helper, an alias", arguments: [
        ("struct K: Hashable, TurnKey { static func _turnKeyCheck() {} }", 1, TurnKeyLint.conformance),
        ("extension Other: SwiftStateTurns.TurnKey {}", 1, TurnKeyLint.conformance),
        ("extension Other {\n    static func _turnKeyCheck() {}\n}", 2, TurnKeyLint.witness),
        ("extension TurnKeyCheck { static func field<T>(_: T) {} }", 1, TurnKeyLint.helper),
        ("typealias Key = Sendable & TurnKey", 1, TurnKeyLint.alias),
    ])
    func refuses(source: String, line: Int, message: String) {
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/K.swift") == [PlainDataFinding(line: line, message: message)], "\(source)")
    }

    @Test("A hand-written TurnKey conformance in another module is refused, the core's aren't")
    func otherModule() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("turn-key-module-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        for dir in ["Sources/SwiftStateTurns", "Sources/SwiftStateTree"] {
            try files.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let conformance = "extension Ticket: TurnKey { static func _turnKeyCheck() {} }\n"
        try Data(conformance.utf8).write(to: root.appendingPathComponent("Sources/SwiftStateTurns/Core.swift"))
        try Data(conformance.utf8).write(to: root.appendingPathComponent("Sources/SwiftStateTree/Ticket.swift"))
        let report = try await scanTurnKeys(try swiftFiles(under: root, in: ["Sources"]), under: root)
        #expect(report == ["Sources/SwiftStateTree/Ticket.swift:1: \(TurnKeyLint.conformance)"])
    }

    @Test("Allowed: the macro, a constraint, a refining protocol, an ==, comments and strings", arguments: [
        "@TurnKey\nstruct Name: Hashable, Sendable { let raw: String }",
        "func use<K: TurnKey>(_ key: K) {}",
        "protocol RoomKey: TurnKey {}",
        "struct Box<T>: Sendable where T: TurnKey {}",
        "struct Plain: Hashable { static func == (a: Self, b: Self) -> Bool { true } }\nextension Plain { func hash(into h: inout Hasher) {} }",
        "// extension K: TurnKey {} in a comment",
        "let s = \"extension K: TurnKey { static func _turnKeyCheck() {} }\"",
        "@attached(extension, conformances: PlainData, TurnKey, names: named(_plainDataCheck), named(_turnKeyCheck))\npublic macro TurnKey() = #externalMacro(module: \"A\", type: \"B\")",
    ])
    func allows(source: String) {
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/K.swift").isEmpty, "\(source)")
    }
}
