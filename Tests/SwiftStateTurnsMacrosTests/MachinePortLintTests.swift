// #1625 P9. Machine code includes helpers reached through extensions and stored
// function references. The adapter's flush is outside the machine.
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private enum MachinePortLint {
    // Explicit read contracts. Unknown members of a port are rejected even when
    // the method is only extracted here and called elsewhere.
    static let reads: [String: Set<String>] = [
        "KeeperEntryNoticeSink": ["phase", "refusedDeliveries"],
        "AdapterKeeperPort": ["isLive", "isDraining", "failure", "hasPeriodicSync", "recordsSyncStream"],
    ]
    // The test seam deliberately asks the adapter to exercise its reentry refusal.
    static let debugProbe = "turn.behavior.runNestedEntryProbe"

    private struct Body {
        let owner: String
        let name: String
        let path: String
        let syntax: Syntax
    }

    private final class Index: SyntaxVisitor {
        var path = ""
        var bodies: [Body] = []
        var aliases: [String: String] = [:]
        var properties: [String: [String: String]] = [:]

        func owner(_ node: Syntax) -> String {
            var parent = node.parent
            while let scope = parent {
                if let ext = scope.as(ExtensionDeclSyntax.self) {
                    return ext.extendedType.trimmedDescription.split(separator: ".").last.map(String.init) ?? ""
                }
                if let type = scope.as(StructDeclSyntax.self) { return type.name.text }
                if let type = scope.as(ClassDeclSyntax.self) { return type.name.text }
                if let type = scope.as(ActorDeclSyntax.self) { return type.name.text }
                if let type = scope.as(EnumDeclSyntax.self) { return type.name.text }
                parent = scope.parent
            }
            return ""
        }

        override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
            aliases[node.name.text] = typeName(node.initializer.value)
            return .skipChildren
        }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            let type = owner(Syntax(node))
            bodies.append(Body(owner: type, name: type, path: path, syntax: Syntax(node)))
            return .skipChildren
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            let type = owner(Syntax(node))
            if let result = node.signature.returnClause?.type {
                properties[type, default: [:]][node.name.text] = typeName(result)
            }
            bodies.append(Body(owner: type, name: node.name.text, path: path, syntax: Syntax(node)))
            return .skipChildren
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings {
                let name = binding.pattern.trimmedDescription
                if let type = binding.typeAnnotation?.type {
                    properties[owner(Syntax(node)), default: [:]][name] = typeName(type)
                } else if let call = binding.initializer?.value.as(FunctionCallExprSyntax.self) {
                    properties[owner(Syntax(node)), default: [:]][name] = call.calledExpression.trimmedDescription
                }
                if binding.accessorBlock != nil || binding.initializer != nil {
                    bodies.append(Body(owner: owner(Syntax(node)), name: name, path: path, syntax: Syntax(binding)))
                }
            }
            return .skipChildren
        }

        func resolve(_ name: String) -> String {
            var current = name
            var seen = Set<String>()
            while let alias = aliases[current], seen.insert(current).inserted { current = alias }
            return current
        }
    }

    private static func typeName(_ type: TypeSyntax) -> String {
        type.tokens(viewMode: .sourceAccurate).compactMap { token -> String? in
            if case .identifier(let name) = token.tokenKind { return name }
            return nil
        }.last ?? ""
    }

    private final class Uses: SyntaxVisitor {
        var types: [String: String] = [:]
        var references = Set<Int>()
        let byName: [String: [Int]]
        var effects = Set<String>()
        let index: Index
        let body: Body

        init(_ index: Index, _ body: Body, _ byName: [String: [Int]]) {
            self.byName = byName
            self.index = index
            self.body = body
            super.init(viewMode: .sourceAccurate)
        }

        func receiver(_ expression: ExprSyntax) -> String? {
            if let optional = expression.as(OptionalChainingExprSyntax.self) { return receiver(optional.expression) }
            if let force = expression.as(ForceUnwrapExprSyntax.self) { return receiver(force.expression) }
            if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1,
               let item = tuple.elements.first { return receiver(item.expression) }
            if let call = expression.as(FunctionCallExprSyntax.self) {
                return receiver(call.calledExpression)
            }
            if let member = expression.as(MemberAccessExprSyntax.self) {
                let name = member.declName.baseName.text
                if name == "behavior" { return "AdapterFlowBehavior" }
                guard let base = member.base, let owner = receiver(base) else { return nil }
                return index.properties[owner]?[name].map(index.resolve)
            }
            guard let name = expression.as(DeclReferenceExprSyntax.self)?.baseName.text else { return nil }
            if name == "self" || name == "Self" { return index.resolve(body.owner) }
            if let type = types[name] ?? index.properties[body.owner]?[name] ?? index.properties[""]?[name] {
                return index.resolve(type)
            }
            if name.first?.isUppercase == true { return index.resolve(name) }
            return nil
        }

        override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
            types[(node.secondName ?? node.firstName).text] = typeName(node.type)
            return .visitChildren
        }

        override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
            let name = node.pattern.trimmedDescription
            if let type = node.typeAnnotation?.type {
                types[name] = typeName(type)
            } else if let value = node.initializer?.value {
                types[name] = receiver(value)
            }
            return .visitChildren
        }

        override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
            if node.parent?.as(MemberAccessExprSyntax.self)?.declName.id == node.id { return .visitChildren }
            for i in byName[node.baseName.text] ?? [] {
                let owner = index.resolve(index.bodies[i].owner)
                let constructor = owner == node.baseName.text && node.parent?.is(FunctionCallExprSyntax.self) == true
                if owner.isEmpty || owner == index.resolve(body.owner) || constructor {
                    references.insert(i)
                }
            }
            return .visitChildren
        }

        override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
            guard let base = node.base else { return .visitChildren }
            let name = node.declName.baseName.text
            let type = receiver(base)
            if name == "runNestedEntryProbe" {
                if index.resolve(body.owner) != "AdapterMachine" || body.name != "handle"
                    || node.trimmedDescription != debugProbe {
                    effects.insert(name)
                }
                return .skipChildren
            }
            if let type, let allowed = reads[type], !allowed.contains(name) {
                effects.insert(type + "." + name)
            }
            for i in byName[name] ?? [] {
                let owner = index.resolve(index.bodies[i].owner)
                if type == owner { references.insert(i) }
            }
            return .visitChildren
        }
    }

    /// Resolve helpers by their declaring type. Follow
    /// references, not just calls, so passing a helper as a value counts too.
    static func check(_ sources: [(String, String)]) -> [String] {
        let index = Index(viewMode: .sourceAccurate)
        for (path, text) in sources {
            index.path = path
            index.walk(Parser.parse(source: text))
        }
        let byName = Dictionary(grouping: index.bodies.indices, by: { index.bodies[$0].name })
        var pending = index.bodies.indices.filter { index.resolve(index.bodies[$0].owner) == "AdapterMachine" }
        if pending.isEmpty { return ["missing AdapterMachine roots"] }
        var parents = [Int: Int]()
        var visited = Set<Int>()
        var findings: [String] = []
        while let i = pending.popLast() {
            guard visited.insert(i).inserted else { continue }
            let body = index.bodies[i]
            let uses = Uses(index, body, byName)
            uses.walk(body.syntax)
            for target in uses.references where !visited.contains(target) {
                parents[target] = i
                pending.append(target)
            }
            for effect in uses.effects {
                var chain = [body.name]
                var caller = parents[i]
                while let next = caller {
                    chain.append(index.bodies[next].name)
                    caller = parents[next]
                }
                let route = chain.reversed().joined(separator: " → ")
                findings.append("\(body.path) \(route): \(effect)")
            }
        }
        return findings.sorted()
    }
}

@Suite("Adapter machine port calls (#1625 P9)")
struct MachinePortLintTests {
    @Test("Production machine helpers leave effects to the flush")
    func productionMachinePorts() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = try swiftFiles(under: root, in: ["Sources/SwiftStateTreeTransport"])
        let issues = try MachinePortLint.check(paths.map {
            ($0, try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8))
        })
        for issue in issues { Issue.record(Comment(rawValue: issue)) }
    }

    @Test("Compiled helper has one effect and one allowed read")
    func compiledPortFixture() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        #expect(MachinePortLint.check([("fixture", source)]) == [
            "fixture exercise → indirectRecovery: KeeperEntryNoticeSink.recoverAfterMailboxTake"
        ])
    }

    @Test("Aliases, helper references and extensions preserve the port boundary")
    func indirectPortFixtures() {
        let types = """
        typealias Model = AdapterMachine
        typealias Sink = KeeperEntryNoticeSink
        struct Behavior { let notices = Sink() }
        """
        func check(_ body: String) -> [String] {
            MachinePortLint.check([("types", types), ("helper", """
            func recover(_ sink: Sink) { sink.recoverAfterMailboxTake() }
            extension Model {
                func step(_ b: Behavior, _ keeper: any AdapterKeeperPort) {
                    \(body)
                }
            }
            """)])
        }
        #expect(check("b.notices.recoverAfterMailboxTake()").count == 1)
        #expect(check("let s = b.notices; let f = s.post; f(value)").count == 1)
        #expect(check("let f = recover; f(b.notices)").count == 1)
        #expect(check("let s = b; s.notices.recoverAfterMailboxTake()").count == 1)
        #expect(check("let p = keeper; p.wakeVoidedJoins()").count == 1)
        #expect(check("#if DEBUG\nkeeper.wakeVoidedJoins()\n#endif").count == 1)
        #expect(check("b.runNestedEntryProbe()").count == 1)
        #expect(check("_ = b.notices.phase; _ = keeper.isLive; b.freezeSlots.clearSettled()").isEmpty)
    }
}

// Compiled alongside the lint. Scan these same declarations to exercise a real
// extracted method and distinguish its effect from the allowed property read.
private struct KeeperEntryNoticeSink {
    var phase: Bool { true }
    func recoverAfterMailboxTake() {}
}

private struct AdapterMachine {}
private typealias FixtureMachine = AdapterMachine

private func indirectRecovery(_ sink: KeeperEntryNoticeSink) {
    let recover = sink.recoverAfterMailboxTake
    recover()
}

extension FixtureMachine {
    fileprivate func exercise(_ sink: KeeperEntryNoticeSink) {
        if sink.phase { indirectRecovery(sink) }
    }
}
