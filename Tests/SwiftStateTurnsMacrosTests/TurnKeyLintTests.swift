// Tests/SwiftStateTurnsMacrosTests/TurnKeyLintTests.swift
//
// The turn-key rule (#1169, D47), on SwiftSyntax's tokens: a turn machine's `Key` and
// `BarrierKey` are `TurnKey`s, whose `==` and `hash` are the compiler's at every depth. The
// `@TurnKey` macro refuses a hand-written `==`, `hash(into:)` or `hashValue` in the declaration,
// and its field checks refuse a stored value that isn't a `TurnKey` (so a nested field's type
// is held to the same rule). What a macro can't see is this lint's:
//
// - a hand-written `TurnKey` conformance, its `_turnKeyCheck` witness, or a use of the macro's
//   `TurnKeyCheck` helper, outside the core (Sources/SwiftStateTurns/);
// - a `==`, `hash(into:)` or `hashValue` in an extension of a `@TurnKey` type, in any file of
//   the repository.
//
// Tests have one escape: a line under Tests/ marked with the rule's allow marker (`TurnKeyLint.marker`)
// may conform by hand (a key whose `==` counts its calls). The marker allows nothing under
// Sources/ or Examples/. Its count per file is listed with the other markers
// (`TurnRulesLint.allowMarkers`, scripts/lint-turns.sh's ALLOW_MARKERS).

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

enum TurnKeyLint {
    static let conformance = "a hand-written TurnKey conformance; use @TurnKey"
    static let witness = "a hand-written _turnKeyCheck; only @TurnKey writes it"
    static let helper = "TurnKeyCheck is for @TurnKey's expansion only: an alias or extension of it can add an overload that lets any type pass the checks"
    static let alias = "a typealias for TurnKey lets a type conform without @TurnKey"
    static func equality(_ name: String, of type: String) -> String {
        "a hand-written \(name) for the turn key \(type): a key's == and hash are the compiler's (#1169); normalize the value where it is made instead"
    }
    static let escapeOutsideTests = "the turn-key escape is for tests only: a line under Sources/ or Examples/ can't take it"

    static func isCore(_ path: String) -> Bool {
        path.hasPrefix("Sources/SwiftStateTurns/")
    }

    /// The allow marker for this rule, built in two parts so this file holds none itself.
    static let marker = "// lint-" + "allow: turns-turn-key:"

    static func isMarker(_ comment: String) -> Bool {
        guard comment.hasPrefix(marker) else { return false }
        return comment.dropFirst(marker.count).trimmingCharacters(in: .whitespaces).count >= 10
    }

    /// The names of the `@TurnKey` types `source` declares, dotted through the types that
    /// enclose them (`Machine.Key`).
    static func turnKeyNames(in source: String) -> Set<String> {
        let collector = TurnKeyNameCollector(viewMode: .sourceAccurate)
        collector.walk(Parser.parse(source: source))
        return collector.names
    }

    /// The findings in one file at `path`, given every `@TurnKey` type of the repository.
    static func findings(in source: String, path: String, turnKeys: Set<String>) -> [PlainDataFinding] {
        let tree = Parser.parse(source: source)
        let visitor = TurnKeyVisitor(converter: SourceLocationConverter(fileName: "", tree: tree), turnKeys: turnKeys)
        visitor.walk(tree)
        let allowsMarker = path.hasPrefix("Tests/")
        var seen: Set<Int> = []
        var result: [PlainDataFinding] = []
        for finding in visitor.found where seen.insert(finding.line).inserted {
            if visitor.markedLines.contains(finding.line) {
                if allowsMarker { continue }
                result.append(PlainDataFinding(line: finding.line, message: escapeOutsideTests))
                continue
            }
            result.append(finding)
        }
        return result
    }

    /// The name of a member that writes equality or hashing by hand, or nil.
    static func handWrittenEquality(_ decl: DeclSyntax) -> String? {
        if let function = decl.as(FunctionDeclSyntax.self) {
            let name = function.name.text.filter { $0 != "`" }
            if name == "==" { return "==" }
            if name == "hash", function.signature.parameterClause.parameters.first?.firstName.text == "into" { return "hash(into:)" }
            return nil
        }
        if let variable = decl.as(VariableDeclSyntax.self),
           variable.bindings.contains(where: { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text.filter({ $0 != "`" }) == "hashValue" }) {
            return "hashValue"
        }
        return nil
    }

    /// The `@TurnKey` type the extended type `extended` (dotted, as written) may name, or nil:
    /// one whose dotted name and `extended` agree on their shorter length's last components.
    /// The syntax shows no scopes, so `Key` matches every key named `Key`, and a module prefix
    /// (`SwiftStateTree.PlayerID`) matches the bare name: honest-mistake level, as the rule's
    /// other checks, erring towards a finding.
    static func names(_ extended: String, oneOf names: Set<String>) -> String? {
        let wanted = extended.split(separator: ".").map(String.init)
        for name in names.sorted() {
            let parts = name.split(separator: ".").map(String.init)
            let n = min(parts.count, wanted.count)
            if n > 0, Array(parts.suffix(n)) == Array(wanted.suffix(n)) { return name }
        }
        return nil
    }
}

private final class TurnKeyNameCollector: SyntaxVisitor {
    var names: Set<String> = []
    private var scope: [String] = []

    private func enter(_ name: TokenSyntax, _ attributes: AttributeListSyntax) {
        let bare = name.text.filter { $0 != "`" }
        let isKey = attributes.contains {
            guard case .attribute(let attribute) = $0 else { return false }
            return Array(attribute.attributeName.tokens(viewMode: .sourceAccurate)).last?.text == "TurnKey"
        }
        scope.append(bare)
        if isKey { names.insert(scope.joined(separator: ".")) }
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name, node.attributes); return .visitChildren }
    override func visitPost(_ node: StructDeclSyntax) { scope.removeLast() }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name, node.attributes); return .visitChildren }
    override func visitPost(_ node: EnumDeclSyntax) { scope.removeLast() }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name, node.attributes); return .visitChildren }
    override func visitPost(_ node: ClassDeclSyntax) { scope.removeLast() }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name, node.attributes); return .visitChildren }
    override func visitPost(_ node: ActorDeclSyntax) { scope.removeLast() }
    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        scope.append(node.extendedType.trimmedDescription)
        return .visitChildren
    }
    override func visitPost(_ node: ExtensionDeclSyntax) { scope.removeLast() }
}

private final class TurnKeyVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    let turnKeys: Set<String>
    var found: [PlainDataFinding] = []
    var markedLines: Set<Int> = []

    init(converter: SourceLocationConverter, turnKeys: Set<String>) {
        self.converter = converter
        self.turnKeys = turnKeys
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

    private func markers(in trivia: Trivia, from start: AbsolutePosition) {
        var position = start
        for piece in trivia {
            if case .lineComment(let text) = piece, TurnKeyLint.isMarker(text) {
                markedLines.insert(converter.location(for: position).line)
            }
            position += piece.sourceLength
        }
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        markers(in: token.leadingTrivia, from: token.position)
        markers(in: token.trailingTrivia, from: token.endPositionBeforeTrailingTrivia)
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

    /// An `==` anywhere (file scope, or a member of another type) whose operand names a
    /// `@TurnKey` type: the compiler finds a file-scope operator as the key's `Equatable`
    /// witness, so it replaces the synthesized one (Review r0 on #1180). One inside an extension
    /// of the key is the extension arm's.
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard node.name.text.filter({ $0 != "`" }) == "==" else { return .visitChildren }
        var parent = node.parent
        while let current = parent {
            if let ext = current.as(ExtensionDeclSyntax.self),
               TurnKeyLint.names(ext.extendedType.trimmedDescription, oneOf: turnKeys) != nil { return .visitChildren }
            parent = current.parent
        }
        for parameter in node.signature.parameterClause.parameters {
            if let key = TurnKeyLint.names(parameter.type.trimmedDescription, oneOf: turnKeys) {
                note(node, TurnKeyLint.equality("==", of: key))
                break
            }
        }
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let key = TurnKeyLint.names(node.extendedType.trimmedDescription, oneOf: turnKeys) else { return .visitChildren }
        func scan(_ members: MemberBlockItemListSyntax) {
            for member in members {
                if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                    for clause in ifConfig.clauses {
                        if case .decls(let nested) = clause.elements { scan(nested) }
                    }
                    continue
                }
                if let name = TurnKeyLint.handWrittenEquality(member.decl) {
                    note(member.decl, TurnKeyLint.equality(name, of: key))
                }
            }
        }
        scan(node.memberBlock.members)
        return .visitChildren
    }
}

/// The repository's root, from this file's path.
private let turnKeyRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The findings in `paths` under `root`, as `path:line: message`, sorted: the `@TurnKey` names
/// from every file first (an extension may be in another file than its type), then each file
/// outside the core.
func scanTurnKeys(_ paths: [String], under root: URL) async throws -> [String] {
    let sources = try paths.map { ($0, try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8)) }
    let turnKeys = sources.reduce(into: Set<String>()) { $0.formUnion(TurnKeyLint.turnKeyNames(in: $1.1)) }
    return sources
        .filter { !TurnKeyLint.isCore($0.0) }
        .flatMap { path, text in TurnKeyLint.findings(in: text, path: path, turnKeys: turnKeys).map { "\(path):\($0)" } }
        .sorted()
}

@Suite("Turn-key rule (lint on SwiftSyntax, #1169)")
struct TurnKeyLintTests {
    @Test("The repository: no hand-written TurnKey conformance outside the core and the marked test escape, and no hand-written == or hash for a @TurnKey type")
    func repository() async throws {
        let files = try swiftFiles(under: turnKeyRepositoryRoot, in: ["Sources", "Tests", "Examples"])
        #expect(files.count > 300, "found \(files.count) Swift files under \(turnKeyRepositoryRoot.path)")
        let escape = "Tests/SwiftStateTurnsTests/Support/MeteredFlowMachine.swift"
        try #require(files.contains(escape))
        let report = try await scanTurnKeys(files, under: turnKeyRepositoryRoot)
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")

        // The escape was read, and its marker is what lets it pass.
        let text = try String(contentsOf: turnKeyRepositoryRoot.appendingPathComponent(escape), encoding: .utf8)
        let unmarked = text.replacingOccurrences(of: TurnKeyLint.marker, with: "// removed:")
        #expect(!TurnKeyLint.findings(in: unmarked, path: escape, turnKeys: []).isEmpty)
    }

    // The #1169 probe's cases the macro can't see. (`==` in the declaration is the macro's:
    // TurnKeyMacroTests. A nested field's type that isn't a TurnKey fails `TurnKeyCheck.field`;
    // one that is a `@TurnKey` type is held to these same rules.)

    @Test("Refused: == or hash in a same-file extension of a @TurnKey type, nested or not, #if included")
    func sameFileExtension() {
        let source = """
            @TurnKey
            struct Name: Hashable, Sendable { let raw: String }
            extension Name {
                static func == (lhs: Self, rhs: Self) -> Bool { lhs.raw.lowercased() == rhs.raw.lowercased() }
            }
            struct Machine {
                @TurnKey
                enum Key: Hashable, Sendable { case room }
            }
            extension Machine.Key {
                #if DEBUG
                func hash(into hasher: inout Hasher) {}
                #endif
                var hashValue: Int { 0 }
            }
            """
        let keys = TurnKeyLint.turnKeyNames(in: source)
        #expect(keys == ["Name", "Machine.Key"])
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/Keys.swift", turnKeys: keys) == [
            PlainDataFinding(line: 4, message: TurnKeyLint.equality("==", of: "Name")),
            PlainDataFinding(line: 12, message: TurnKeyLint.equality("hash(into:)", of: "Machine.Key")),
            PlainDataFinding(line: 14, message: TurnKeyLint.equality("hashValue", of: "Machine.Key")),
        ])
    }

    @Test("Refused: == in an extension in another file than the @TurnKey type")
    func otherFile() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("turn-key-lint-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
        try Data("@TurnKey\nstruct Name: Hashable, Sendable { let raw: String }\n".utf8)
            .write(to: root.appendingPathComponent("Sources/App/Name.swift"))
        try Data("extension Name {\n    static func == (lhs: Name, rhs: Name) -> Bool { true }\n}\n".utf8)
            .write(to: root.appendingPathComponent("Sources/App/NameEquality.swift"))
        let report = try await scanTurnKeys(try swiftFiles(under: root, in: ["Sources"]), under: root)
        #expect(report == ["Sources/App/NameEquality.swift:2: \(TurnKeyLint.equality("==", of: "Name"))"])
    }

    @Test("Refused: an == at file scope or in another type whose operand is a @TurnKey type (Review r0 on #1180)")
    func fileScopeEquality() {
        let source = """
            @TurnKey
            struct Name: Hashable, Sendable { let raw: String }
            func == (a: Name, b: Name) -> Bool { true }
            enum Helpers {
                static func == (lhs: Name, rhs: Name) -> Bool { true }
            }
            func == (a: Other, b: Other) -> Bool { true }
            """
        let keys = TurnKeyLint.turnKeyNames(in: source)
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/Keys.swift", turnKeys: keys) == [
            PlainDataFinding(line: 3, message: TurnKeyLint.equality("==", of: "Name")),
            PlainDataFinding(line: 5, message: TurnKeyLint.equality("==", of: "Name")),
        ])
    }

    @Test("Refused outside the core: a hand-written conformance, its witness, the helper, an alias", arguments: [
        ("struct K: Hashable, TurnKey { static func _turnKeyCheck() {} }", 1, TurnKeyLint.conformance),
        ("extension Other: SwiftStateTurns.TurnKey {}", 1, TurnKeyLint.conformance),
        ("extension Other {\n    static func _turnKeyCheck() {}\n}", 2, TurnKeyLint.witness),
        ("extension TurnKeyCheck { static func field<T>(_: T) {} }", 1, TurnKeyLint.helper),
        ("typealias Key = Sendable & TurnKey", 1, TurnKeyLint.alias),
    ])
    func refuses(source: String, line: Int, message: String) {
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/K.swift", turnKeys: []) == [PlainDataFinding(line: line, message: message)], "\(source)")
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

    @Test("The test escape: a marked line under Tests/ passes; the same line under Sources/ is refused, and so is one with a short reason")
    func escape() {
        let line = "extension MeteredKey: TurnKey { static func _turnKeyCheck() {} } "
        let marked = line + TurnKeyLint.marker + " a metered key that counts its calls"
        #expect(TurnKeyLint.findings(in: marked, path: "Tests/X/MeteredKey.swift", turnKeys: []).isEmpty)
        #expect(TurnKeyLint.findings(in: marked, path: "Sources/X/MeteredKey.swift", turnKeys: []) == [
            PlainDataFinding(line: 1, message: TurnKeyLint.escapeOutsideTests),
        ])
        #expect(TurnKeyLint.findings(in: line + TurnKeyLint.marker + " short", path: "Tests/X/MeteredKey.swift", turnKeys: []) == [
            PlainDataFinding(line: 1, message: TurnKeyLint.conformance),
        ])
    }

    @Test("Allowed: the macro, a constraint, a refining protocol, a non-key type's own ==, comments and strings", arguments: [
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
        #expect(TurnKeyLint.findings(in: source, path: "Sources/App/K.swift", turnKeys: TurnKeyLint.turnKeyNames(in: source)).isEmpty, "\(source)")
    }
}
