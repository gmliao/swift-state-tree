// Tests/SwiftStateTurnsMacrosTests/TurnRulesLintTests.swift
//
// The turn core's source rules that scripts/lint-turns.sh used to hold alone, on SwiftSyntax's
// tree (#777), the way PlainDataLintTests reads plain-data. One shared reader parses each file
// once and keeps facts; one report applies the rules to them. A comment, a string, a raw string,
// a nested block comment or a tab can't hide code from it, and code inside an interpolation is
// still code.
//
//   let-core         a type that conforms to TurnActor (in its declaration or in an extension,
//                    in any file) declares `let core` as a member of its declaration, and no
//                    `var core` member anywhere.
//   let-mailbox      a TurnActor's `mailbox` member is a stored `nonisolated let` with no
//                    initial value, and every assignment to it reads `core.mailbox` (#725).
//                    No allow marker covers it.
//   machine-file     no task, `nonisolated(unsafe)` or `@unchecked Sendable` in a file that
//                    declares a TurnMachine, outside Sources/SwiftStateTurns.
//   isolated         no `assumeIsolated` outside the boundary files listed below, and no more
//                    calls in a listed file than its count.
//   unchecked-state  every stored var of TurnCore carries `@exclusivity(unchecked)` under
//                    exactly `#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED` (#621).
//
// Together with plain-data (PlainDataLintTests) these tests are the authoritative check.
// scripts/lint-turns.sh keeps the same rules on a line-oriented reader as a fast pre-filter for
// scripts/pre-push-checks.sh (no build): it can miss what a line reader can't see, never what
// this reads. The `facade` rule (inert until K2-2) stays in the script alone. The allow
// markers and the boundary list are listed here; the script holds a copy for its pre-filter,
// and `scriptListsMatch` keeps the two equal.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

enum TurnRulesLint {
    /// A file with its listed count and the reason it is listed.
    struct Listed: Equatable, Sendable {
        let path: String
        let count: Int
        let reason: String
    }

    /// Test files that carry allow markers, with their counts. A list grows only in a change
    /// that adds the rule or runtime path its markers witness, with each marker mapped to the
    /// code it guards; a marker goes when that code goes. A count below its listed value fails
    /// until the list is lowered in the same change.
    static let allowMarkers: [Listed] = [
        Listed(path: "Tests/SwiftStateTurnsTests/Support/DemoActor.swift", count: 6, reason: "the runtime stops (reentry, a replaced core, a class machine and its checks)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperReentryTrapTests.swift", count: 1, reason: "a handler that re-enters its keeper, to show the exclusivity trap of the model access (LandKeeper.withHandlerStep)"),
        Listed(path: "Tests/SwiftStateTreeTests/DecimalRegistrationTests.swift", count: 1, reason: "a Decimal in state for the registration walk (#597), which keeps guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperTurnSkeletonTests.swift", count: 8, reason: "the keeper refuses a synchronous re-entry from a transport or a staged effect during a turn body, its backstop applies one (and refuses the intake whose input it dropped), and an attach from the callback is refused (#700)"),
        Listed(path: "Tests/SwiftStateTreeTests/InTurnSyncFoldReportTests.swift", count: 5, reason: "a fold-recording transport calls back into its keeper from a tick turn port call, which the sentinel refuses (#700), and from the phase query of initialization (#901)"),
        Listed(path: "Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift", count: 19, reason: "the core differential ordered trace and its backstop case: a tracing port and a tick handler re-enter the keeper (or the source keeper of the core twin) mid-step, which the sentinel refuses (#700 K2-1); a sync draft factory and an OnJoin handler re-enter the same way, for the in-body re-entry and the failure of a frozen land, and the settle witness re-enters for its callOut case (#700 K2-2a); the OnInitialize body re-enters each path in turn, for the T11 late re-entry twin (#966); and a join report re-enters, for the refused report in a shutdown batch, and OnInitialize re-enters each path again, for a stop parked during the initialization, and the OnInitialize validate re-enters each path before it throws (#969); and a join admission re-enters, for its callOut case (#700 K2-2 commit 3b); and the fold read and the joins read re-enter, for the turn end of the refused calls (Review r1 on #990)"),
        Listed(path: "Tests/SwiftStateTreeTests/TickLandFailureBeforeFirstTickTests.swift", count: 1, reason: "a test body re-enters its keeper outside any call out, which the late backstop applies (#901)"),
        Listed(path: "Tests/SwiftStateTreeTests/InitAndDrainSegmentTests.swift", count: 1, reason: "OnInitialize re-enters its keeper outside any call out, which the late backstop applies after the body (T11, #700 K2-1b)"),
        Listed(path: "Tests/SwiftStateTreeTests/InputTurnHoldTests.swift", count: 1, reason: "a payload whose encode(to:) calls back into its keeper, to show the fallback record encode runs before the input turn holds the model (#700)"),
        Listed(path: "Tests/SwiftStateTreeTests/NestedNodePolicyTests.swift", count: 1, reason: "a class in state for the runtime walk (#464), which keeps guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncRegistrationTests.swift", count: 3, reason: "a class, open types and an Any in state for the runtime walks (#464, #535), which keep guarding hand-written witnesses"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncTableDiffTests.swift", count: 2, reason: "classes in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncTableFallbackFieldsTests.swift", count: 1, reason: "a class in state for the reference-type fallback of the sync tables (SyncTables.swift), which stays in every build"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncWrapperInPlaceTests.swift", count: 1, reason: "a shared box that tells a copy of a synced value from an in-place change (the probe is a class holder on purpose)"),
        Listed(path: "Tests/SwiftStateTreeTests/SyncValueSemanticsTests.swift", count: 9, reason: "classes in state for the runtime walk (#464), which keeps guarding hand-written witnesses"),
    ]

    /// Boundary files that enter another actor's isolation synchronously, with their call counts
    /// and the reason each may.
    static let isolatedBoundaries: [Listed] = [
        Listed(path: "Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift", count: 6, reason: "the keeper calls the adapter inside its turn (the settle phase included), on their shared executor"),
        Listed(path: "Sources/SwiftStateTreeTransport/TransportAdapter.swift", count: 3, reason: "the adapter submits sync streams into its keeper, on their shared executor"),
    ]

    /// The file whose stored vars the unchecked-state rule reads.
    static let turnCorePath = "Sources/SwiftStateTurns/TurnCore.swift"

    /// The rules an allow marker may name.
    static let markerRules: Set<String> = ["plain-data", "let-core", "machine-file", "isolated"]

    /// The allow marker's start, built in two parts so this file holds no marker itself (the
    /// script's marker count reads raw lines).
    static let markerStart = "// lint-" + "allow: turns-"
    static let markerBare = "// lint-" + "allow:"

    /// The core targets declare the requirements the rules enforce.
    static func isCore(_ path: String) -> Bool {
        path.hasPrefix("Sources/SwiftStateTurns/") || path.hasPrefix("Sources/SwiftStateTurnsMacros/")
    }

    // MARK: - Facts of one file

    enum Marker: Equatable, Sendable {
        case valid(String)
        case malformed
        case two
    }

    enum TypeKind: Sendable { case actor, extensionOf, other, protocolType }

    /// A type, extension or protocol and what its inheritance clause names.
    struct TypeFact: Sendable {
        let name: String
        let kind: TypeKind
        let turnActor: Bool
        let turnMachine: Bool
    }

    /// An actor or an extension: what the let-core and let-mailbox rules read, decided once the
    /// TurnActor names of every file are known.
    struct Candidate: Sendable {
        let name: String
        let isExtension: Bool
        let line: Int
        let hasLetCore: Bool
        let varCoreLines: [Int]
        let mailbox: [Located]
    }

    struct Located: Sendable {
        let line: Int
        let message: String
    }

    struct Facts: Sendable {
        var markers: [Int: Marker] = [:]
        var assumeIsolatedLines: [Int] = []
        var taskLines: [Int] = []
        var unsafeLines: [Int] = []
        var types: [TypeFact] = []
        var candidates: [Candidate] = []
        /// One entry per class named TurnCore: its findings and its count of stored vars.
        var turnCores: [(findings: [Located], stored: Int)] = []

        func allows(_ line: Int, _ rule: String) -> Bool {
            if case .valid(let r)? = markers[line] { return r == rule }
            return false
        }
    }

    static func facts(in source: String) -> Facts {
        let tree = Parser.parse(source: source)
        let visitor = FactsVisitor(converter: SourceLocationConverter(fileName: "", tree: tree))
        visitor.walk(tree)
        return visitor.facts
    }

    /// The marker a `//` comment holds, wherever in the comment it starts (a line reader sees
    /// it there, so a marker is counted there too), or nil.
    static func marker(in comment: String) -> Marker? {
        guard let start = comment.range(of: markerStart) else { return nil }
        let rest = comment[start.upperBound...]
        guard let first = rest.first, first == "-" || ("a"..."z").contains(first) else { return nil }
        if rest.contains(markerBare) { return .two }
        let rule: Substring
        let reason: String
        if let colon = rest.firstIndex(of: ":") {
            rule = rest[..<colon]
            reason = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        } else {
            rule = rest
            reason = ""
        }
        return markerRules.contains(String(rule)) && reason.count >= 10 ? .valid(String(rule)) : .malformed
    }

    static func lastComponent(_ name: String) -> String {
        name.split(separator: ".").last.map(String.init) ?? name
    }

    // MARK: - The report

    static let markerMessage = "[allow] a lint-allow marker names a rule (plain-data|let-core|machine-file|isolated) and a reason of at least ten characters"

    /// The findings over `files` (path to source), as `path:line: [rule] message` or
    /// `path: [rule] message`, sorted.
    static func report(
        _ files: [String: Facts],
        allowMarkers: [Listed] = TurnRulesLint.allowMarkers,
        isolatedBoundaries: [Listed] = TurnRulesLint.isolatedBoundaries
    ) -> [String] {
        var out: [String] = []

        // The names that conform to TurnActor, outside the core.
        var actors: Set<String> = []
        var qualified: Set<String> = []
        var declared: Set<String> = []
        for (path, facts) in files where !isCore(path) {
            for type in facts.types where type.turnActor {
                actors.insert(lastComponent(type.name))
                if type.kind == .extensionOf { qualified.insert(type.name) } else { declared.insert(lastComponent(type.name)) }
            }
        }

        var markerCounts: [String: Int] = [:]
        var isolatedCounts: [String: Int] = [:]
        for (path, facts) in files {
            // Allow markers: well-formed, one per line, and only under Tests/.
            for (line, marker) in facts.markers {
                switch marker {
                case .malformed: out.append("\(path):\(line): \(markerMessage)")
                case .two: out.append("\(path):\(line): [allow] one lint-allow marker per line")
                case .valid:
                    if path.hasPrefix("Tests/") { markerCounts[path, default: 0] += 1 }
                    else { out.append("\(path):\(line): [allow] lint-allow markers are accepted only under Tests/") }
                }
            }

            // isolated: unmarked calls per file, against the list.
            let calls = facts.assumeIsolatedLines.filter { !facts.allows($0, "isolated") }.count
            if calls > 0 { isolatedCounts[path] = calls }

            if isCore(path) { continue }

            // machine-file
            if facts.types.contains(where: { $0.turnMachine && $0.kind != .protocolType }) {
                let lines = Set((facts.taskLines + facts.unsafeLines).filter { !facts.allows($0, "machine-file") })
                for line in lines.sorted() {
                    out.append("\(path):\(line): [machine-file] no task, nonisolated(unsafe) or @unchecked Sendable in a machine's file")
                }
            }

            // let-core and let-mailbox, on the types that conform to TurnActor by name.
            for candidate in facts.candidates {
                let bare = lastComponent(candidate.name)
                guard actors.contains(bare) else { continue }
                if candidate.isExtension, candidate.name.contains("."),
                   !qualified.contains(candidate.name), !declared.contains(bare) { continue }
                var marked = false
                for line in candidate.varCoreLines {
                    if facts.allows(line, "let-core") { marked = true }
                    else { out.append("\(path):\(line): [let-core] a TurnActor's core is a stored let, not a var") }
                }
                if !candidate.isExtension, !candidate.hasLetCore, !marked {
                    out.append("\(path):\(candidate.line): [let-core] a TurnActor declares 'let core' as a member")
                }
                for item in candidate.mailbox { out.append("\(path):\(item.line): \(item.message)") }
            }
        }

        // Allow markers against their list.
        let listedMarkers = Dictionary(allowMarkers.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
        for (path, count) in markerCounts where count > listedMarkers[path, default: 0] {
            out.append("\(path): [allow] \(count) marker(s), \(listedMarkers[path, default: 0]) listed in ALLOW_MARKERS")
        }
        for (path, listed) in listedMarkers where markerCounts[path, default: 0] < listed {
            out.append("\(path): [allow] \(markerCounts[path, default: 0]) marker(s), listed \(listed): lower ALLOW_MARKERS")
        }

        // assumeIsolated calls against the boundary list.
        let listedBoundaries = Dictionary(isolatedBoundaries.map { ($0.path, $0.count) }, uniquingKeysWith: { $1 })
        for (path, count) in isolatedCounts where count > listedBoundaries[path, default: 0] {
            out.append("\(path): [isolated] \(count) assumeIsolated call(s), \(listedBoundaries[path, default: 0]) allowed: a step doesn't call out; list a boundary file only with a reason")
        }
        for (path, listed) in listedBoundaries where isolatedCounts[path, default: 0] < listed {
            out.append("\(path): [isolated] \(isolatedCounts[path, default: 0]) assumeIsolated call(s), listed \(listed): lower the list in TurnRulesLintTests.swift")
        }

        // unchecked-state, over TurnCore.swift.
        if let core = files[turnCorePath] {
            let runs = core.turnCores
            if runs.reduce(0, { $0 + $1.stored }) == 0 {
                out.append("\(turnCorePath): [unchecked-state] no stored var of TurnCore found: the rule matches nothing")
            }
            for run in runs { for item in run.findings { out.append("\(turnCorePath):\(item.line): \(item.message)") } }
        } else {
            out.append("\(turnCorePath): [unchecked-state] not found: the rule checks TurnCore's stored vars there")
        }
        return out.sorted()
    }

    /// The report over sources held in memory.
    static func check(
        _ sources: [String: String],
        allowMarkers: [Listed] = TurnRulesLint.allowMarkers,
        isolatedBoundaries: [Listed] = TurnRulesLint.isolatedBoundaries
    ) -> [String] {
        report(sources.mapValues { facts(in: $0) }, allowMarkers: allowMarkers, isolatedBoundaries: isolatedBoundaries)
    }

    static let uncheckedOutside = "[unchecked-state] @exclusivity(unchecked) outside #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: debug builds and that flag keep the checks"
    static let uncheckedInline = "[unchecked-state] @exclusivity(unchecked) on a line of its own only, under #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED: inline it is unchecked in debug builds too"
    static let uncheckedMissing = "[unchecked-state] a stored var of TurnCore without #if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED / @exclusivity(unchecked) / #endif on the lines above it"
}

private final class FactsVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var facts = TurnRulesLint.Facts()

    init(converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    private func line(_ node: some SyntaxProtocol) -> Int {
        node.startLocation(converter: converter).line
    }

    private func identifier(_ token: TokenSyntax) -> String? {
        guard case .identifier(let text) = token.tokenKind else { return nil }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
    }

    /// Whether `token`'s own name is `name` (an identifier or a keyword spelled as one).
    private func isName(_ token: TokenSyntax, _ name: String) -> Bool {
        identifier(token) == name || token.text == name
    }

    // MARK: Tokens: markers and assumeIsolated

    private func markers(in trivia: Trivia, from start: AbsolutePosition) {
        var position = start
        for piece in trivia {
            switch piece {
            case .lineComment(let text), .docLineComment(let text):
                if let marker = TurnRulesLint.marker(in: text) {
                    let at = converter.location(for: position).line
                    // Two markers on a line are one finding.
                    facts.markers[at] = facts.markers[at] == nil ? marker : .two
                }
            default: break
            }
            position += piece.sourceLength
        }
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        markers(in: token.leadingTrivia, from: token.position)
        markers(in: token.trailingTrivia, from: token.endPositionBeforeTrailingTrivia)
        if identifier(token) == "assumeIsolated" { facts.assumeIsolatedLines.append(line(token)) }
        return .visitChildren
    }

    // MARK: machine-file: tasks, nonisolated(unsafe), @unchecked Sendable

    private func isTask(_ expression: ExprSyntax) -> Bool {
        expression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Task"
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if isTask(node.calledExpression) { facts.taskLines.append(line(node.calledExpression)) }
        return .visitChildren
    }

    override func visit(_ node: GenericSpecializationExprSyntax) -> SyntaxVisitorContinueKind {
        if isTask(node.expression) { facts.taskLines.append(line(node.expression)) }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if let base = node.base, isTask(base), ["init", "detached"].contains(node.declName.baseName.text) {
            facts.taskLines.append(line(base))
        }
        return .visitChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "Task", node.genericArgumentClause != nil { facts.taskLines.append(line(node)) }
        return .visitChildren
    }

    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "nonisolated", node.detail?.detail.text == "unsafe" { facts.unsafeLines.append(line(node)) }
        return .visitChildren
    }

    override func visit(_ node: AttributedTypeSyntax) -> SyntaxVisitorContinueKind {
        let unchecked = node.attributes.contains { element in
            element.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "unchecked"
        }
        if unchecked, node.baseType.tokens(viewMode: .sourceAccurate).contains(where: { identifier($0) == "Sendable" }) {
            facts.unsafeLines.append(line(node))
        }
        return .visitChildren
    }

    // MARK: Types: conformances, and the actors and extensions the core and mailbox rules read

    private func names(_ clause: InheritanceClauseSyntax?, _ name: String) -> Bool {
        clause?.inheritedTypes.contains { $0.type.tokens(viewMode: .sourceAccurate).contains { identifier($0) == name } } ?? false
    }

    /// A type's name as a line reader sees it: letters, digits, `_` and `.`, up to the first
    /// other character.
    private func typeName(_ text: String) -> String {
        String(text.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
    }

    private func record(_ name: String, _ kind: TurnRulesLint.TypeKind, _ clause: InheritanceClauseSyntax?) {
        facts.types.append(.init(name: name, kind: kind, turnActor: names(clause, "TurnActor"), turnMachine: names(clause, "TurnMachine")))
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, .other, node.inheritanceClause)
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, .other, node.inheritanceClause)
        if node.name.text == "TurnCore" { checkTurnCore(node) }
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, .other, node.inheritanceClause)
        return .visitChildren
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, .protocolType, node.inheritanceClause)
        return .visitChildren
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, .actor, node.inheritanceClause)
        candidate(name: node.name.text, isExtension: false, keyword: node.actorKeyword, members: node.memberBlock)
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let name = typeName(node.extendedType.trimmedDescription)
        record(name, .extensionOf, node.inheritanceClause)
        candidate(name: name, isExtension: true, keyword: node.extensionKeyword, members: node.memberBlock)
        return .visitChildren
    }

    /// The variable declarations among `members`, `#if` clauses opened.
    private func variables(_ members: MemberBlockItemListSyntax) -> [VariableDeclSyntax] {
        var found: [VariableDeclSyntax] = []
        for member in members {
            if let variable = member.decl.as(VariableDeclSyntax.self) {
                found.append(variable)
            } else if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                for clause in conditional.clauses {
                    if case .decls(let inner)? = clause.elements { found += variables(inner) }
                }
            }
        }
        return found
    }

    private func candidate(name: String, isExtension: Bool, keyword: TokenSyntax, members: MemberBlockSyntax) {
        var hasLetCore = false
        var varCore: [Int] = []
        var mailbox: [TurnRulesLint.Located] = []
        for variable in variables(members.members) {
            let isLet = variable.bindingSpecifier.tokenKind == .keyword(.let)
            let nonisolated = variable.modifiers.contains { $0.name.text == "nonisolated" && $0.detail == nil }
            for binding in variable.bindings {
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                let at = line(pattern)
                switch pattern.identifier.text {
                case "core":
                    if isLet { hasLetCore = true } else { varCore.append(at) }
                case "mailbox":
                    if !isLet {
                        mailbox.append(.init(line: at, message: "[let-mailbox] a TurnActor's mailbox is a stored nonisolated let, not a var"))
                    } else if !nonisolated || binding.initializer != nil {
                        mailbox.append(.init(line: at, message: "[let-mailbox] a TurnActor's mailbox is a nonisolated let, with no initial value"))
                    }
                default: break
                }
            }
        }
        let assignments = MailboxAssignments(viewMode: .sourceAccurate)
        assignments.walk(members)
        for assignment in assignments.found {
            mailbox.append(.init(line: line(assignment), message: "[let-mailbox] a TurnActor's mailbox is assigned from core.mailbox only"))
        }
        facts.candidates.append(.init(
            name: name, isExtension: isExtension, line: line(keyword),
            hasLetCore: hasLetCore, varCoreLines: varCore, mailbox: mailbox
        ))
    }

    // MARK: unchecked-state

    private static let guardCondition = "!DEBUG&&!TURNS_EXCLUSIVITY_CHECKED"

    private func isUnchecked(_ attribute: AttributeSyntax) -> Bool {
        attribute.attributeName.trimmedDescription == "exclusivity"
            && attribute.arguments?.trimmedDescription == "unchecked"
    }

    /// Whether `conditional` is exactly `#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED`,
    /// `@exclusivity(unchecked)`, `#endif`, with no else.
    private func isExclusivityGuardShape(_ conditional: IfConfigDeclSyntax) -> Bool {
        guard conditional.clauses.count == 1, let clause = conditional.clauses.first,
              clause.poundKeyword.tokenKind == .poundIf,
              clause.condition?.trimmedDescription.filter({ !$0.isWhitespace }) == Self.guardCondition,
              case .attributes(let attributes)? = clause.elements, attributes.count == 1,
              let attribute = attributes.first?.as(AttributeSyntax.self), isUnchecked(attribute)
        else { return false }
        return true
    }

    /// The guard of a var: that shape, and nothing but white space after the `#endif` up to the
    /// declaration's next token (a comment between them breaks it, as a line between does).
    private func isExclusivityGuard(_ conditional: IfConfigDeclSyntax) -> Bool {
        guard isExclusivityGuardShape(conditional) else { return false }
        var trivia = Array(conditional.poundEndif.trailingTrivia)
        if let next = conditional.poundEndif.nextToken(viewMode: .sourceAccurate) { trivia += Array(next.leadingTrivia) }
        return !trivia.contains { $0.isComment }
    }

    /// Whether another token shares a line with the attribute.
    private func sharesLine(_ attribute: AttributeSyntax) -> Bool {
        let first = line(attribute)
        let last = attribute.endLocation(converter: converter, afterTrailingTrivia: false).line
        if let before = attribute.firstToken(viewMode: .sourceAccurate)?.previousToken(viewMode: .sourceAccurate),
           before.endLocation(converter: converter, afterTrailingTrivia: false).line == first { return true }
        if let after = attribute.lastToken(viewMode: .sourceAccurate)?.nextToken(viewMode: .sourceAccurate),
           after.startLocation(converter: converter).line == last { return true }
        return false
    }

    private func checkTurnCore(_ node: ClassDeclSyntax) {
        var findings: [TurnRulesLint.Located] = []
        var stored = 0

        // Every @exclusivity(unchecked) in the class: on a line of its own, under the guard.
        let attributes = UncheckedAttributes(viewMode: .sourceAccurate)
        attributes.walk(node.memberBlock)
        var misplaced: Set<Int> = []
        for attribute in attributes.found where isUnchecked(attribute) {
            if sharesLine(attribute) {
                findings.append(.init(line: line(attribute), message: TurnRulesLint.uncheckedInline))
                misplaced.insert(line(attribute))
            } else if let conditional = attribute.parent?.parent?.parent?.parent?.as(IfConfigDeclSyntax.self),
                      isExclusivityGuardShape(conditional) {
                continue
            } else {
                findings.append(.init(line: line(attribute), message: TurnRulesLint.uncheckedOutside))
            }
        }

        for variable in variables(node.memberBlock.members) where variable.bindingSpecifier.tokenKind == .keyword(.var) {
            // The guard is in the declaration's attribute list; an inline attribute is reported above.
            var guarded = false
            var inline = false
            for element in variable.attributes {
                if let conditional = element.as(IfConfigDeclSyntax.self), isExclusivityGuard(conditional) { guarded = true }
                if let attribute = element.as(AttributeSyntax.self), isUnchecked(attribute), misplaced.contains(line(attribute)) { inline = true }
            }
            for binding in variable.bindings where isStored(binding) {
                stored += 1
                if !guarded && !inline {
                    findings.append(.init(line: line(variable.bindingSpecifier), message: TurnRulesLint.uncheckedMissing))
                }
            }
        }
        facts.turnCores.append((findings, stored))
    }

    /// A binding with an initial value, with observers, or with neither a value nor a getter.
    private func isStored(_ binding: PatternBindingSyntax) -> Bool {
        if binding.initializer != nil { return true }
        guard let block = binding.accessorBlock else { return true }
        guard case .accessors(let accessors) = block.accessors else { return false }
        return accessors.contains { [.keyword(.didSet), .keyword(.willSet)].contains($0.accessorSpecifier.tokenKind) }
    }
}

/// Assignments to `mailbox` or `self.mailbox` whose value isn't `core.mailbox` or
/// `self.core.mailbox`, anywhere in a body.
private final class MailboxAssignments: SyntaxVisitor {
    var found: [SequenceExprSyntax] = []

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        guard elements.count >= 3, elements[1].is(AssignmentExprSyntax.self) else { return .visitChildren }
        let target = elements[0]
        let isMailbox = target.as(DeclReferenceExprSyntax.self)?.baseName.text == "mailbox"
            || (target.as(MemberAccessExprSyntax.self).map {
                $0.declName.baseName.text == "mailbox" && $0.base?.trimmedDescription == "self"
            } ?? false)
        guard isMailbox else { return .visitChildren }
        let value = elements.dropFirst(2).map(\.trimmedDescription).joined().filter { !$0.isWhitespace }
        if elements.count != 3 || !["core.mailbox", "self.core.mailbox"].contains(value) { found.append(node) }
        return .visitChildren
    }
}

private final class UncheckedAttributes: SyntaxVisitor {
    var found: [AttributeSyntax] = []

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        found.append(node)
        return .visitChildren
    }
}

extension TriviaPiece {
    fileprivate var isComment: Bool {
        switch self {
        case .lineComment, .blockComment, .docLineComment, .docBlockComment: return true
        default: return false
        }
    }
}

// MARK: - The repository, and the tests

/// The repository's root, from this file's path.
private let turnRulesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The facts of every file in `paths` under `root`, read and parsed in parallel.
private func factsOf(_ paths: [String], under root: URL) async throws -> [String: TurnRulesLint.Facts] {
    try await withThrowingTaskGroup(of: (String, TurnRulesLint.Facts).self) { group in
        for path in paths {
            group.addTask {
                let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
                return (path, TurnRulesLint.facts(in: text))
            }
        }
        return try await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}

/// The rows of a `NAME='…'` list in scripts/lint-turns.sh: path and count of each.
private func scriptList(_ name: String, in script: String) -> [TurnRulesLint.Listed] {
    guard let start = script.range(of: "\n\(name)='\n") else { return [] }
    let body = script[start.upperBound...].prefix { _ in true }
    guard let end = body.range(of: "\n'\n") else { return [] }
    return body[..<end.lowerBound].split(separator: "\n").compactMap { row in
        let parts = row.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let count = Int(parts[1]) else { return nil }
        return TurnRulesLint.Listed(path: parts[0], count: count, reason: parts.count > 2 ? parts[2] : "")
    }
}

@Suite("Turn rules (lint on SwiftSyntax)")
struct TurnRulesLintTests {
    @Test("The repository: no finding under Sources, Tests and Examples")
    func repository() async throws {
        let files = swiftFiles(under: turnRulesRoot, in: ["Sources", "Tests", "Examples"])
        // A path change that finds nothing would pass vacuously; these must be read.
        #expect(files.count > 300, "found \(files.count) Swift files under \(turnRulesRoot.path)")
        for needed in [TurnRulesLint.turnCorePath] + TurnRulesLint.allowMarkers.map(\.path) + TurnRulesLint.isolatedBoundaries.map(\.path) {
            try #require(files.contains(needed), "\(needed) not found under \(turnRulesRoot.path)")
        }
        let report = TurnRulesLint.report(try await factsOf(files, under: turnRulesRoot))
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("The lists here and the script's copy for its pre-filter are the same")
    func scriptListsMatch() throws {
        let script = try String(contentsOf: turnRulesRoot.appendingPathComponent("scripts/lint-turns.sh"), encoding: .utf8)
        for (name, list) in [("ALLOW_MARKERS", TurnRulesLint.allowMarkers), ("ISOLATED_BOUNDARIES", TurnRulesLint.isolatedBoundaries)] {
            let copy = scriptList(name, in: script)
            #expect(!copy.isEmpty, "\(name) not found in scripts/lint-turns.sh")
            #expect(copy.map(\.path) == list.map(\.path), "\(name): paths differ")
            #expect(copy.map(\.count) == list.map(\.count), "\(name): counts differ")
        }
    }
}
