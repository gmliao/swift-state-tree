// #1625 P9. Machine code includes helpers reached through extensions and stored
// function references. The adapter's flush is outside the machine.
// Limits of syntax-based resolution
// - Protocol witnesses and generic receivers are not resolved.
// - Key paths are not followed.
// - A port reached through a closure stored in another type can escape detection.
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Checks resolved adapter helpers and synchronous flow links. The limits
/// above apply to both roots and the references followed from them.
private enum MachinePortLint {
    // Explicit read contracts. Unknown members of a port are rejected even when
    // the method is only extracted here and called elsewhere.
    static let reads: [String: Set<String>] = [
        "Transport": [],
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
        var captures: [String: String] = [:]
    }

    /// Collect synchronous selectors, link bodies and flow exits. In particular
    /// a worker's run closure and everything nested in it execute outside the step.
    private final class Links: SyntaxVisitor {
        private static let stepMethods: Set<String> = [
            "validate", "apply", "gate", "prepare",
            "onDrain", "onSuperseded", "onCancelled", "onFailure",
        ]
        var roots: [(String, ClosureExprSyntax)] = []

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard let member = node.calledExpression.as(MemberAccessExprSyntax.self) else { return .visitChildren }
            let method = member.declName.baseName.text
            guard Self.stepMethods.contains(method) else { return .visitChildren }
            if let first = node.trailingClosure { roots.append((method, first)) }
            for argument in node.arguments {
                guard let closure = argument.expression.as(ClosureExprSyntax.self) else { continue }
                let label = argument.label?.text ?? method
                if label != "run" { roots.append((label, closure)) }
            }
            for argument in node.additionalTrailingClosures where argument.label.text != "run" {
                roots.append((argument.label.text, argument.closure))
            }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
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
            if type == "AdapterFlowBehavior", node.modifiers.contains(where: { $0.name.text == "static" }),
               let block = node.body {
                let links = Links(viewMode: .sourceAccurate)
                links.walk(block)
                var captures: [String: String] = [:]
                for parameter in node.signature.parameterClause.parameters {
                    captures[(parameter.secondName ?? parameter.firstName).text] = typeName(parameter.type)
                }
                for (label, closure) in links.roots {
                    bodies.append(Body(owner: type, name: node.name.text + "." + label, path: path,
                                       syntax: Syntax(closure), captures: captures))
                }
            }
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
        if let array = type.as(ArrayTypeSyntax.self) { return "[" + typeName(array.element) + "]" }
        if let identifier = type.as(IdentifierTypeSyntax.self), identifier.name.text == "Array",
           let element = identifier.genericArgumentClause?.arguments.first {
            return "[" + element.argument.trimmedDescription + "]"
        }
        return type.tokens(viewMode: .sourceAccurate).compactMap { token -> String? in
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
            self.types = body.captures
            super.init(viewMode: .sourceAccurate)
        }

        func receiver(_ expression: ExprSyntax) -> String? {
            if let array = expression.as(ArrayExprSyntax.self), let first = array.elements.first {
                return receiver(first.expression).map { "[" + $0 + "]" }
            }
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

        // A guard's bindings survive on the success path. Its else block and
        // an if's alternative see the names from before the condition.
        override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
            let outer = types
            walk(node.conditions)
            let success = types
            types = outer
            walk(node.body)
            types = success
            return .skipChildren
        }

        override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
            let outer = types
            walk(node.conditions)
            walk(node.body)
            types = outer
            if let alternative = node.elseBody { walk(alternative) }
            return .skipChildren
        }

        override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
            let outer = types
            walk(node.conditions)
            walk(node.body)
            types = outer
            return .skipChildren
        }

        override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
            let outer = types
            walk(node.statements)
            types = outer
            return .skipChildren
        }

        override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
            let name = node.pattern.trimmedDescription
            let value = node.initializer?.value
            if let value { walk(value) }
            types[name] = node.typeAnnotation.map { typeName($0.type) }
                ?? value.flatMap(receiver) ?? (value == nil ? types[name] : nil) ?? ""
            return .skipChildren
        }

        // Infer the element from the sequence being traversed. A reduction
        // passes the accumulator first, whereas a comparator takes two elements.
        func arguments(of closure: ClosureExprSyntax) -> [String] {
            let parent = closure.parent
            let call = parent?.as(FunctionCallExprSyntax.self)
                ?? parent?.as(LabeledExprSyntax.self)?.parent?.parent?.as(FunctionCallExprSyntax.self)
            guard let call, let member = call.calledExpression.as(MemberAccessExprSyntax.self),
                  let base = member.base else { return [] }
            let sequence = receiver(base) ?? ""
            let element = sequence.hasPrefix("[") && sequence.hasSuffix("]")
                ? String(sequence.dropFirst().dropLast()) : sequence
            switch member.declName.baseName.text {
            case "reduce":
                return [call.arguments.first.flatMap { receiver($0.expression) } ?? "", element]
            case "sorted", "sort", "min", "max":
                return [element, element]
            case "forEach", "map", "compactMap", "flatMap", "filter", "first", "last", "contains", "allSatisfy":
                return [element]
            default: return []
            }
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            let outer = types
            let inferred = arguments(of: node)
            func argument(_ i: Int) -> String { i < inferred.count ? inferred[i] : "" }
            if let captures = node.signature?.capture { walk(captures) }
            switch node.signature?.parameterClause {
            case .simpleInput(let parameters):
                for (i, parameter) in parameters.enumerated() {
                    types[parameter.name.text] = argument(i)
                }
            case .parameterClause(let clause):
                for (i, parameter) in clause.parameters.enumerated() {
                    let name = (parameter.secondName ?? parameter.firstName).text
                    types[name] = parameter.type.map(typeName) ?? argument(i)
                }
            case nil:
                types["$0"] = argument(0)
                types["$1"] = argument(1)
            }
            walk(node.statements)
            types = outer
            return .skipChildren
        }

        private func permitsProbe(_ node: MemberAccessExprSyntax) -> Bool {
            guard index.resolve(body.owner) == "AdapterMachine", body.name == "handle",
                  node.trimmedDescription == debugProbe,
                  let call = node.parent?.as(FunctionCallExprSyntax.self),
                  call.calledExpression.id == node.id, call.arguments.isEmpty else { return false }
            var scope = node.parent
            var debug = false
            var probeCase = false
            while let current = scope, current.id != body.syntax.id {
                if let clause = current.as(IfConfigClauseSyntax.self),
                   clause.poundKeyword.text == "#if", clause.condition?.trimmedDescription == "DEBUG" {
                    debug = true
                }
                if let arm = current.as(SwitchCaseSyntax.self) {
                    guard let label = arm.label.as(SwitchCaseLabelSyntax.self), label.caseItems.count == 1,
                          let pattern = label.caseItems.first?.pattern else { return false }
                    let tokens = pattern.tokens(viewMode: .sourceAccurate).map(\.text)
                    guard tokens.starts(with: [".", "nestedEntryProbe"]) else { return false }
                    probeCase = true
                }
                scope = current.parent
            }
            return debug && probeCase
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
                if !permitsProbe(node) { effects.insert(name) }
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
        pending += index.bodies.indices.filter { index.bodies[$0].syntax.is(ClosureExprSyntax.self) }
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

    @Test("Compiled port bindings each expose one effect", arguments: [
        "typed", "inferred", "anonymous", "second", "ifLet", "guardLet", "whileLet", "shorthand",
        "namedArray", "localArray"
    ])
    func compiledBindings(_ name: String) throws {
        let findings = try bindingFindings()
        #expect(findings.filter { $0.hasPrefix("fixture " + name + ":") } == [
            "fixture " + name + ": KeeperEntryNoticeSink.recoverAfterMailboxTake"
        ])
    }

    private func bindingFindings() throws -> [String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("MachinePortFixtures.swift")
        return try MachinePortLint.check([("fixture", String(contentsOf: url, encoding: .utf8))])
    }

    @Test("Allowed reads and names outside their binding scope stay clean")
    func bindingControls() throws {
        let issues = try bindingFindings()
        #expect(!issues.contains { $0.hasPrefix("fixture reads:") || $0.hasPrefix("fixture scopes:") })
    }

    @Test("The probe requires both DEBUG and the nested-entry switch case")
    func probeScope() {
        func check(_ body: String) -> Int {
            MachinePortLint.check([("probe", "struct AdapterMachine { func handle() { " + body + " } }")]).count
        }
        let call = "turn.behavior.runNestedEntryProbe()"
        #expect(check(call) == 1)
        #expect(check("switch input { case .nestedEntryProbe: " + call + " }") == 1)
        #expect(check("switch input {\n#if DEBUG\ncase .other: " + call + "\n#endif\n}") == 1)
        #expect(check("switch input {\n#if DEBUG\ncase .nestedEntryProbe: " + call + "\n#endif\n}") == 0)
    }

    @Test("Synchronous flow links capture keeper ports and workers stay outside the step")
    func flowRoots() {
        func check(_ chain: String) -> Int {
            MachinePortLint.check([("flows", """
            struct AdapterMachine { func handle() {} }
            extension AdapterFlowBehavior {
                static func disconnect(keeper: any AdapterKeeperPort, holds: AdapterHoldBox) {
                    flow.\(chain)
                }
            }
            """)]).count
        }
        let call = "keeper.wakeVoidedJoins()"
        let prepare = "prepare(1) { _, plan in plan } run: { _, _ in " + call + " }"
        #expect(check(prepare + " apply: { _, plan, _ in " + call + "; return plan }") == 1)
        #expect(check(prepare + " apply: { _, plan, _ in _ = keeper.isLive; return plan }") == 0)
        #expect(check(prepare) == 0)
        #expect(check(prepare + " validate: { _, _ in " + call + " }") == 1)
        #expect(check("validate(1) { _, _ in " + call + " }") == 1)
        #expect(check("gate(1) { _, _, _ in " + call + " }") == 1)
        #expect(check("prepare(1) { _, _ in " + call + " } run: { _, _ in }") == 1)
    }

    @Test("Transport sends are effects in apply but allowed in the worker")
    func transportCapture() {
        func check(worker: String, apply: String) -> [String] {
            MachinePortLint.check([("flows", """
            struct AdapterMachine { func handle() {} }
            extension AdapterFlowBehavior {
                static func joinStart(transport: any Transport, holds: AdapterHoldBox) {
                    flow.prepare("start") { _, item in item } run: { _, _ in
                        \(worker)
                        return true
                    } apply: { _, started, _ in
                        \(apply)
                        return started
                    }
                }
            }
            """)])
        }
        let send = "transport.send(Data(), to: .broadcast)"
        #expect(check(worker: "", apply: send) == ["flows joinStart.apply: Transport.send"])
        #expect(check(worker: send, apply: "").isEmpty)
    }

    @Test("Flow exits reject keeper effects and allow pure reads", arguments: [
        "onDrain", "onSuperseded", "onCancelled", "onFailure"
    ])
    func flowExits(_ exit: String) {
        let parameters = exit == "onFailure" ? "_, _, _" : "_, _"
        func check(_ statement: String) -> [String] {
            MachinePortLint.check([("flows", """
            struct AdapterMachine { func handle() {} }
            extension AdapterFlowBehavior {
                static func disconnect(keeper: any AdapterKeeperPort, holds: AdapterHoldBox) {
                    flow.\(exit) { \(parameters) in
                        \(statement)
                        return .refused(MembershipItemRefused.ended)
                    }
                }
            }
            """)])
        }
        #expect(check("keeper.wakeVoidedJoins()") == ["flows disconnect.\(exit): AdapterKeeperPort.wakeVoidedJoins"])
        #expect(check("_ = keeper.isLive").isEmpty)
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
