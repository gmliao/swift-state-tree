// Tests/SwiftStateTurnsMacrosTests/ResolverBlockingLintTests.swift
//
// #364: a resolver must be cancellation-aware. Swift cancellation is cooperative, so a resolver
// that blocks a thread (or waits where a cancel can't reach it) keeps running after its deadline,
// with its external effects, and the abandoned gauges count it until it ends. This lint refuses
// the known blocking calls in a resolver's `resolve` body:
// - `sleep(`, `usleep(`, `Thread.sleep(`, `Thread.sleep(forTimeInterval:)`;
// - `.wait()` and `.wait(timeout:)` (a `DispatchSemaphore`, a `DispatchGroup`, a condition);
// - `Data(contentsOf:)` and `String(contentsOf:)` (synchronous I/O).
//
// A resolver is a type whose declaration or extension lists `Resolver` or `ContextResolver` in its
// inheritance clause, in any file read; its `resolve` is a function of that name in the type's
// declaration or extensions. A line that must block (a test resolver that holds a thread on
// purpose) carries `// lint-allow: resolver-blocking: <reason>`, a reason of ten characters or
// more. Limits: a blocking call in a helper the resolver calls isn't seen, nor a continuation
// with no timeout; a resolver whose conformance comes through a protocol that refines `Resolver`
// isn't recognized. Scanned: Sources/ and Examples/ (Tests/ hold resolvers on purpose).

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private let resolverBlockingRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

enum ResolverBlockingLint {
    static let marker = "// lint-" + "allow: resolver-blocking:"
    static let protocols: Set<String> = ["Resolver", "ContextResolver"]
    static let bareCalls: Set<String> = ["sleep", "usleep"]
    static let waitCalls: Set<String> = ["wait"]
    /// `Type(contentsOf:)` initializers that read synchronously.
    static let contentsOfTypes: Set<String> = ["Data", "String"]

    static func check(_ files: [(path: String, source: String)]) -> [String] {
        let parsed = files.map { ($0.path, $0.source, Parser.parse(source: $0.source)) }
        var resolvers: Set<String> = []
        for (_, _, tree) in parsed {
            let collector = Collector(viewMode: .sourceAccurate)
            collector.walk(tree)
            resolvers.formUnion(collector.names)
        }
        return parsed.flatMap { path, source, tree -> [String] in
            let lines = source.components(separatedBy: "\n")
            let visitor = Visitor(path: path, converter: SourceLocationConverter(fileName: path, tree: tree), resolvers: resolvers)
            visitor.walk(tree)
            return visitor.findings.filter { finding in
                guard finding.line > 0, finding.line <= lines.count,
                      let range = lines[finding.line - 1].range(of: marker) else { return true }
                return lines[finding.line - 1][range.upperBound...].trimmingCharacters(in: .whitespaces).count < 10
            }.map(\.message)
        }
    }

    private static func inherits(_ clause: InheritanceClauseSyntax?) -> Bool {
        clause?.inheritedTypes.contains { protocols.contains($0.type.trimmedDescription) } ?? false
    }

    private final class Collector: SyntaxVisitor {
        var names: Set<String> = []
        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            if ResolverBlockingLint.inherits(node.inheritanceClause) { names.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            if ResolverBlockingLint.inherits(node.inheritanceClause) { names.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            if ResolverBlockingLint.inherits(node.inheritanceClause) { names.insert(node.name.text) }
            return .visitChildren
        }
        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            if ResolverBlockingLint.inherits(node.inheritanceClause) { names.insert(node.extendedType.trimmedDescription) }
            return .visitChildren
        }
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        let resolvers: Set<String>
        var findings: [(line: Int, message: String)] = []
        private var types: [String] = []
        /// Depth of the enclosing `resolve` bodies of a resolver type.
        private var inResolve = 0

        init(path: String, converter: SourceLocationConverter, resolvers: Set<String>) {
            self.path = path
            self.converter = converter
            self.resolvers = resolvers
            super.init(viewMode: .sourceAccurate)
        }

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

        private func isResolve(_ node: FunctionDeclSyntax) -> Bool {
            node.name.text == "resolve" && types.last.map(resolvers.contains) == true
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            if isResolve(node) { inResolve += 1 }
            return .visitChildren
        }
        override func visitPost(_ node: FunctionDeclSyntax) {
            if isResolve(node) { inResolve -= 1 }
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard inResolve > 0 else { return .visitChildren }
            let called = node.calledExpression
            let line = node.startLocation(converter: converter).line
            var what: String?
            if let ref = called.as(DeclReferenceExprSyntax.self) {
                let name = ref.baseName.text
                if ResolverBlockingLint.bareCalls.contains(name) { what = "\(name)(" }
                if ResolverBlockingLint.contentsOfTypes.contains(name), node.arguments.first?.label?.text == "contentsOf" {
                    what = "\(name)(contentsOf:)"
                }
            } else if let member = called.as(MemberAccessExprSyntax.self) {
                let name = member.declName.baseName.text
                let base = member.base?.trimmedDescription ?? ""
                if name == "sleep", base == "Thread" || base == "Foundation.Thread" { what = "Thread.sleep(" }
                if ResolverBlockingLint.waitCalls.contains(name),
                   node.arguments.isEmpty || node.arguments.first?.label?.text == "timeout" {
                    what = "\(base).wait("
                }
                if ResolverBlockingLint.bareCalls.contains(name), base == "Darwin" || base == "Glibc" { what = "\(base).\(name)(" }
            }
            if let what {
                findings.append((line, "\(path):\(line): `\(what)` in a resolver's `resolve`: #364, a resolver must be cancellation-aware (await cancellation-aware APIs such as `Task.sleep`, check `Task.isCancelled`; no synchronous blocking I/O), or mark the line `\(ResolverBlockingLint.marker) <reason>`"))
            }
            return .visitChildren
        }
    }
}

@Suite("Resolver blocking lint (#364)")
struct ResolverBlockingLintTests {
    @Test("A blocking call in a resolver's resolve is a finding", arguments: [
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { sleep(5); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { usleep(500); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { Thread.sleep(forTimeInterval: 1); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { semaphore.wait(); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { _ = semaphore.wait(timeout: .now() + 1); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { let d = try Data(contentsOf: url); return O(d) } }",
        "enum R: ContextResolver { static func resolve(ctx: C) async throws -> O { let s = try String(contentsOf: url); return O(s) } }",
        // The conformance in an extension.
        "struct R {}\nextension R: Resolver { func resolve(_ deps: D) async throws -> O { sleep(1); return O() } }",
        // A marker with a short reason doesn't allow.
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { sleep(1) // lint-allow: resolver-blocking: short\n return O() } }",
    ])
    func findsEachCall(_ source: String) {
        let findings = ResolverBlockingLint.check([("Sources/X.swift", source)])
        #expect(findings.count == 1, "\(findings)")
        #expect(findings.first?.contains("#364") == true)
    }

    @Test("Cancellation-aware code, other types, other functions and an allowed line are not findings", arguments: [
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { try await Task.sleep(for: .seconds(1)); return O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { try Task.checkCancellation(); return O() } }",
        "struct N { func resolve(_ deps: D) { sleep(1) } }",
        "struct R: Resolver { func helper() { sleep(1) }\n func resolve(_ deps: D) async throws -> O { O() } }",
        "struct R: Resolver { func resolve(_ deps: D) async throws -> O { sleep(1) // lint-allow: resolver-blocking: a test holds a thread on purpose\n return O() } }",
        "// struct R: Resolver { func resolve() { sleep(1) } }",
    ])
    func ignoresOtherCode(_ source: String) {
        #expect(ResolverBlockingLint.check([("Sources/X.swift", source)]).isEmpty)
    }

    /// The fixture a resolver with a blocking call trips: the rows above spell the calls inline;
    /// this one is a whole file, as a user's would be.
    @Test("A fixture file with a blocking resolver trips the lint")
    func fixtureTrips() throws {
        let fixture = """
        import Dispatch
        import Foundation

        @PlainData
        struct SlowProfile: Resolver {
            var playerID: String
            func resolve(_ deps: Services) async throws -> ProfileOutput {
                let gate = DispatchSemaphore(value: 0)
                gate.wait()
                Thread.sleep(forTimeInterval: 2)
                return ProfileOutput(name: playerID)
            }
        }
        """
        let findings = ResolverBlockingLint.check([("Sources/Fixture.swift", fixture)])
        #expect(findings.count == 2, "\(findings)")
    }

    @Test("The repository: no resolver under Sources or Examples makes a blocking call")
    func repository() throws {
        let files = try swiftFiles(under: resolverBlockingRoot, in: ["Sources", "Examples"]).map { path in
            (path, try String(contentsOf: resolverBlockingRoot.appendingPathComponent(path), encoding: .utf8))
        }
        // A path change that finds nothing would pass vacuously.
        try #require(files.contains { $0.0 == "Sources/SwiftStateTree/Resolver/Resolver.swift" })
        let findings = ResolverBlockingLint.check(files)
        #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
    }
}
