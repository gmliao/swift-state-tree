// #1677: the Windows Swift 6.4.3+Asserts compiler can crash before the tests run.
// This is a lexical rule, including nonisolated members and all conditional branches.
// Extensions match actors across files by final type name. Without type resolution,
// same-named types in different modules can collide and type aliases aren't followed.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private final class UnownedSelfLint: SyntaxVisitor {
    static let message = "Avoid unowned self in actor closures (#1677). Swift 6.4.3+Asserts can crash "
        + "in SILGen (Only any actor types can be isolated). Use [weak self] with a nil check "
        + "or move the work out of the closure."

    private var actors: Set<String> = []
    private var captures: [(owner: String, location: String)] = []
    private var currentPath = ""

    func scan(_ source: String, path: String) {
        guard source.contains("actor") || source.contains("unowned") else { return }
        currentPath = path
        walk(Parser.parse(source: source))
    }

    // Resolve only after reading every file. An extension can precede its actor.
    var findings: [String] {
        captures.filter { actors.contains($0.owner) }.map { "\($0.location): \(Self.message)" }
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        actors.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: ClosureCaptureSyntax) -> SyntaxVisitorContinueKind {
        guard node.specifier?.specifier.text == "unowned", node.name.tokenKind == .keyword(.self),
              let owner = enclosingType(of: node) else { return .visitChildren }
        let location = node.startLocation(converter: SourceLocationConverter(fileName: currentPath, tree: node.root))
        captures.append((owner, "\(location.file):\(location.line)"))
        return .visitChildren
    }

    private func enclosingType(of capture: ClosureCaptureSyntax) -> String? {
        var parent = capture.parent
        while let node = parent {
            if let actor = node.as(ActorDeclSyntax.self) { return actor.name.text }
            if let type = node.as(ExtensionDeclSyntax.self)?.extendedType {
                return type.as(IdentifierTypeSyntax.self)?.name.text ?? type.as(MemberTypeSyntax.self)?.name.text
            }
            // A nested class has its own self, even when declared inside an actor.
            if node.is(ClassDeclSyntax.self) || node.is(StructDeclSyntax.self) || node.is(EnumDeclSyntax.self) {
                return nil
            }
            parent = node.parent
        }
        return nil
    }
}

@Suite("Unowned self in actor closures (#1677)")
struct UnownedSelfLintTests {
    @Test("An actor closure cannot capture unowned self")
    func actorCapture() {
        let lint = UnownedSelfLint(viewMode: .sourceAccurate)
        lint.scan("actor A { func f() { run { [unowned self] in use(self) } } }", path: "A.swift")
        #expect(lint.findings == ["A.swift:1: \(UnownedSelfLint.message)"])
    }

    @Test("A conditional extension in another file cannot capture unowned(unsafe) self")
    func extensionCapture() {
        let lint = UnownedSelfLint(viewMode: .sourceAccurate)
        lint.scan("""
        #if DEBUG
        extension Mod.A {
            func f() { run { [other, unowned(unsafe) self] in use(self) } }
        }
        #endif
        """, path: "Extension.swift")
        lint.scan("actor A {}", path: "A.swift")
        #expect(lint.findings == ["Extension.swift:3: \(UnownedSelfLint.message)"])
    }

    @Test("An actor closure may capture weak self")
    func weakCapture() {
        let lint = UnownedSelfLint(viewMode: .sourceAccurate)
        lint.scan("actor A { func f() { run { [weak self] in use(self) } } }", path: "A.swift")
        #expect(lint.findings.isEmpty)
    }

    @Test("A class closure may capture unowned self")
    func classCapture() {
        let lint = UnownedSelfLint(viewMode: .sourceAccurate)
        lint.scan("class C { func f() { run { [unowned self] in use(self) } } }", path: "C.swift")
        #expect(lint.findings.isEmpty)
    }

    @Test("Sources and Tests have no unowned self captures in actor closures")
    func repository() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lint = UnownedSelfLint(viewMode: .sourceAccurate)
        for path in try swiftFiles(under: root, in: ["Sources", "Tests"]) {
            lint.scan(try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), path: path)
        }
        for finding in lint.findings { Issue.record("\(finding)") }
    }
}
