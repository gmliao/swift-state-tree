// Tests/SwiftStateTurnsMacrosTests/FlowRouteLintTests.swift
//
// #1238 (Notes/plans/2026-12-12-core-delivers-flow-events.md §4, PR 2): a flow host routes the
// engine's events with one call. This lint finds three mistakes by syntax:
// - a direct `flowResume(`, `flowTimer(` or `flowResult(` call outside the body of `flowRoute`:
//   a host that forwards one case by hand skips the shared routing, and the frame it lends;
// - a `flowLateResult(` call outside the body of `flowRouteLate`: the late result counts an
//   unmatched seam, so a second caller would count it twice;
// - a `default:` in the switch over the input in a `FlowHost`'s `handle`: the switch's
//   exhaustiveness is what makes a forgotten engine case a compile error, and a `default:`
//   would hide it.
//
// A host is a type whose declaration or extension lists `FlowHost` in its inheritance clause, in
// any file read. Its `handle` is a `func handle` in that type's declaration or extensions; the
// switch is one whose subject is the function's first parameter. A line that must call an entry
// directly (an engine test that drives the engine with no host) carries
// `// flow-route: allow <reason>`. Limits: a call through a stored closure or a key path isn't
// seen, and a host that conforms through a protocol that refines `FlowHost` isn't recognized.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private let flowRouteLintRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

enum FlowRouteLint {
    /// Each refused call, by the only function whose body may make it.
    static let entries: [String: String] = [
        "flowResume": "flowRoute", "flowTimer": "flowRoute", "flowResult": "flowRoute",
        "flowLateResult": "flowRouteLate",
    ]
    static let allowMarker = "// flow-route: allow "

    static func check(_ files: [(path: String, source: String)]) -> [String] {
        let parsed = files.map { ($0.path, $0.source, Parser.parse(source: $0.source)) }
        var hosts: Set<String> = []
        for (_, _, tree) in parsed {
            let collector = HostCollector(viewMode: .sourceAccurate)
            collector.walk(tree)
            hosts.formUnion(collector.hosts)
        }
        return parsed.flatMap { path, source, tree -> [String] in
            let lines = source.components(separatedBy: "\n")
            let visitor = Visitor(path: path, converter: SourceLocationConverter(fileName: path, tree: tree), hosts: hosts)
            visitor.walk(tree)
            return visitor.findings.filter { finding in
                // An allowed line names its reason after the marker.
                guard finding.line > 0, finding.line <= lines.count,
                      let range = lines[finding.line - 1].range(of: allowMarker) else { return true }
                return lines[finding.line - 1][range.upperBound...].trimmingCharacters(in: .whitespaces).isEmpty
            }.map(\.message)
        }
    }

    private static func inherits(_ clause: InheritanceClauseSyntax?) -> Bool {
        clause?.inheritedTypes.contains { $0.type.trimmedDescription == "FlowHost" } ?? false
    }

    private final class HostCollector: SyntaxVisitor {
        var hosts: Set<String> = []
        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            if FlowRouteLint.inherits(node.inheritanceClause) { hosts.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            if FlowRouteLint.inherits(node.inheritanceClause) { hosts.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            if FlowRouteLint.inherits(node.inheritanceClause) { hosts.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            if FlowRouteLint.inherits(node.inheritanceClause) { hosts.insert(node.extendedType.trimmedDescription) }
            return .visitChildren
        }
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        let hosts: Set<String>
        var findings: [(line: Int, message: String)] = []
        /// The functions enclosing the current node, innermost last.
        private var functions: [String] = []
        /// The types and extensions enclosing the current node, innermost last.
        private var types: [String] = []
        /// The first parameter of each enclosing `handle` of a host, innermost last.
        private var handleInputs: [String] = []

        init(path: String, converter: SourceLocationConverter, hosts: Set<String>) {
            self.path = path
            self.converter = converter
            self.hosts = hosts
            super.init(viewMode: .sourceAccurate)
        }

        private func line(_ node: some SyntaxProtocol) -> Int { node.startLocation(converter: converter).line }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { types.append(node.name.text); return .visitChildren }
        override func visitPost(_ node: StructDeclSyntax) { types.removeLast() }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { types.append(node.name.text); return .visitChildren }
        override func visitPost(_ node: ClassDeclSyntax) { types.removeLast() }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { types.append(node.name.text); return .visitChildren }
        override func visitPost(_ node: EnumDeclSyntax) { types.removeLast() }
        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { types.append(node.name.text); return .visitChildren }
        override func visitPost(_ node: ActorDeclSyntax) { types.removeLast() }
        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            types.append(node.extendedType.trimmedDescription)
            return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { types.removeLast() }

        private func isHostHandle(_ node: FunctionDeclSyntax) -> Bool {
            node.name.text == "handle" && types.last.map(hosts.contains) == true
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            functions.append(node.name.text)
            if isHostHandle(node) {
                let first = node.signature.parameterClause.parameters.first
                handleInputs.append((first?.secondName ?? first?.firstName)?.text ?? "")
            }
            return .visitChildren
        }

        override func visitPost(_ node: FunctionDeclSyntax) {
            functions.removeLast()
            if isHostHandle(node) { handleInputs.removeLast() }
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let called = node.calledExpression
            let name = called.as(DeclReferenceExprSyntax.self)?.baseName.text
                ?? called.as(MemberAccessExprSyntax.self)?.declName.baseName.text
            if let name, let owner = FlowRouteLint.entries[name], !functions.contains(owner) {
                findings.append((line(node), "\(path):\(line(node)): `\(name)(` outside `\(owner)`: #1238, a host routes the engine's events through `\(owner)` (or mark the line `\(FlowRouteLint.allowMarker)<reason>`)"))
            }
            return .visitChildren
        }

        override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
            guard let input = handleInputs.last, !input.isEmpty,
                  node.subject.as(DeclReferenceExprSyntax.self)?.baseName.text == input else { return .visitChildren }
            for case let .switchCase(switchCase) in node.cases where switchCase.label.is(SwitchDefaultLabelSyntax.self) {
                findings.append((line(switchCase), "\(path):\(line(switchCase)): `default:` in a FlowHost's `handle` switch over `\(input)`: #1238, the switch must name every input so a forgotten engine case doesn't compile"))
            }
            return .visitChildren
        }
    }
}

@Suite("Flow route lint (#1238)")
struct FlowRouteLintTests {
    @Test("A direct engine entry, a late result outside flowRouteLate, and a default in a host's handle are findings", arguments: [
        "struct H: FlowHost { mutating func handle(_ input: Input, _ turn: inout Turn<H>) { switch input { case .resume(let id): flowResume(id, &turn) } } }",
        "struct H: FlowHost { mutating func handle(_ input: Input, _ turn: inout Turn<H>) { switch input { case .timer(let id, let at): m.flowTimer(id, at: at, &frame, &turn) } } }",
        "struct H: FlowHost { mutating func handle(_ input: Input, _ turn: inout Turn<H>) { switch input { case let .result(seam, r): flowResult(seam, r, &turn) } } }",
        "struct H: FlowHost { mutating func handleLateResult(_ input: Input) { if case let .result(seam, _) = input { flowLateResult(seam) } } }",
        "struct H: FlowHost { mutating func handle(_ input: Input, _ turn: inout Turn<H>) { switch input { case .a: break\n default: break } } }",
        // The conformance in an extension, in another place than the handle.
        "struct H {}\nextension H: FlowHost {}\nextension H { mutating func handle(_ step: Input, _ turn: inout Turn<H>) { switch step { case .a: break\n default: break } } }",
        // An allow marker with no reason doesn't allow.
        "func drive() { m.flowResume(id, &turn) // flow-route: allow \n}",
    ])
    func findsEachMistake(_ source: String) {
        let findings = FlowRouteLint.check([("Sources/X.swift", source)])
        #expect(findings.count == 1, "\(findings)")
        #expect(findings.first?.contains("#1238") == true)
    }

    @Test("The routing calls themselves, an allowed line, and a default elsewhere are not findings", arguments: [
        "extension FlowHost { mutating func flowRoute(_ input: Input, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult? { switch Self.flowEvent(of: input) { case let .resume(id)?: flowResume(id, &frame, &turn)\n default: nil } } }",
        "extension FlowHost { mutating func flowRouteLate(_ input: Input) -> Bool { flowLateResult(seam); return true } }",
        "func drive() { m.flowResume(id, &frame, &turn) // flow-route: allow an engine test with no host\n}",
        // A default in a host's other switches, and in a non-host's handle.
        "struct H: FlowHost { mutating func handle(_ input: Input, _ turn: inout Turn<H>) { switch phase { case .a: break\n default: break } } }",
        "struct H: FlowHost { static func flowEvent(of input: Input) -> FlowEvent? { switch input { case let .resume(id): .resume(id)\n default: nil } } }",
        "struct N { mutating func handle(_ input: Input, _ turn: inout Turn<N>) { switch input { case .a: break\n default: break } } }",
    ])
    func ignoresTheRoutingCalls(_ source: String) {
        #expect(FlowRouteLint.check([("Sources/X.swift", source)]).isEmpty)
    }

    @Test("The repository: every host routes through flowRoute and flowRouteLate, with no default in its handle")
    func repository() throws {
        let files = try swiftFiles(under: flowRouteLintRepositoryRoot, in: ["Sources", "Tests", "Examples"]).map { path in
            (path, try String(contentsOf: flowRouteLintRepositoryRoot.appendingPathComponent(path), encoding: .utf8))
        }
        // A path change that finds nothing would pass vacuously.
        try #require(files.contains { $0.0 == "Sources/SwiftStateTree/Runtime/KeeperMachine.swift" })
        try #require(files.contains { $0.0 == "Sources/SwiftStateTurns/Flow.swift" })
        // This file's own rows spell the refused calls in string literals, which aren't calls.
        let findings = FlowRouteLint.check(files)
        #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
    }
}
