// #1688. Check the declarations before the release symbol check tests the result on real adopters.
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private enum TurnInlinableLint {
    static let owners: Set<String> = ["TurnActor", "TurnCore", "TurnDomain", "DomainDelivery", "DomainBinding"]

    // One reason per declaration. The full set of missing declarations must match exactly.
    static let exceptions = [
        "TurnActor.recordingInvalid": "Replay validity diagnostic",
        "TurnActor.reserveMail()": "Nonisolated credit reservation before entry",
        "TurnActor.reserveReply(for:)": "Nonisolated reply-credit reservation before entry (#1736)",
        "TurnActor.reserveGuaranteedReply(for:)": "Nonisolated reply-credit reservation before entry (#546)",
        "TurnActor.finishReplay()": "One final replay consistency check",
        "TurnActor.beginHostWork(category:)": "Calls internal HostWorkRegistry.begin and private hostWorkChanged",
        "TurnActor.endHostWork(_:)": "Calls internal HostWorkRegistry.end and private hostWorkChanged",
        "TurnActor.parkHostWork(_:owner:while:)": "Calls internal HostWorkRegistry.park and private hostWorkChanged",
        "TurnActor.releaseHostWorkPark(_:)": "Calls internal HostWorkRegistry.release and private hostWorkChanged",
        "TurnActor.hostWork": "Reads the settle snapshot through internal HostWorkRegistry.observe",
        "TurnActor.waitForSettle(_:)": "Harness wait registration",
        "TurnActor.parkWorker(_:owner:)": "Harness hold registration",
        "TurnActor.releaseParked(_:)": "Harness hold release",
        "TurnActor.releaseOwner(_:)": "Harness hold cleanup",
        "TurnActor.parkedWorkersForTesting": "Harness park count",
        "TurnActor.settleWaitersForTesting": "Harness waiter count",
        "TurnActor.flowRun(_:_:behavior:)": "Off-actor worker dispatch through package flow types",
        "TurnActor.flowActIsolated(_:stale:_:)": "Worker fence using package flow access",
        "TurnActor.flowActIsolated(_:stale:before:_:)": "Worker fence with a test hold",
        "TurnActor.flowActPlain(_:stale:_:)": "Worker fence using a package seam",
        "TurnActor.flowActPlain(_:stale:before:_:)": "Worker fence with a test hold",
        "TurnActor.flowAct(_:stale:_:)": "Worker return through a package flow seam",
        "TurnActor.flowAct(_:before:_:)": "Worker return with a test hold",
        "TurnCore.init(_:queueLimit:maxReleasesPerBatch:clock:mailboxCapacity:mailCreditLimit:replyCreditLimit:)": "Core construction",
        "TurnCore.init(machine:behavior:queueLimit:maxReleasesPerBatch:clock:mailboxCapacity:mailCreditLimit:replyCreditLimit:)":
            "Core construction with behavior",
        "TurnCore.bind(to:)": "One-time domain binding",
        "TurnCore.stats": "Diagnostic snapshot",
        "TurnCore.effectsByInput": "Debug effect census",
        "TurnCore.caseName(_:)": "Debug input description",
        "TurnCore.hasSampledClock": "Flow clock witness",
        "TurnCore.replayMail(_:)": "Replay setup",
        "TurnCore.checkSettleWaiters()": "Conditional harness waiter checks",
        "TurnCore.tracksCancelFlags": "Construction and cancellation use package-only FlowHost",
        "TurnCore.isFlowHost": "Runtime check against package-only FlowHost",
        "TurnCore.borrowStateForTesting": "Borrow inspection",
        "TurnCore.liveDeadlinesForTesting": "Test deadline census",
        "TurnCore.deadlineEntriesForTesting": "Test heap count",
        "TurnCore.workersForTesting": "Test worker count",
        "TurnCore.quiescenceWaitersForTesting": "Test quiescence count",
        "TurnCore.nextOrdinalForTesting": "Test ordinal probe",
        "TurnCore.hasWaiterForTesting(_:)": "Test caller probe",
        "TurnCore.staleDeadlinesForTesting": "Test deadline accounting",
        "TurnCore.barrierWaitersForTesting": "Test barrier count",
        "TurnCore.barrierKeysForTesting": "Test barrier keys",
        "TurnCore.barrierPayloadsForTesting": "Test barrier payloads",
        "TurnCore.cancelledCallersForTesting": "Test cancellation count",
        "TurnCore.sleeperTargetForTesting": "Test timer probe",
        "TurnDomain.init()": "Executor construction",
        "TurnDomain.init(batchLimit:)": "Executor construction with a batch limit",
        "TurnDomain.deferredWork": "Delivery progress observation",
        "TurnDomain.waitForDelivery()": "Async drain waiter",
        "TurnDomain.holdNextDequeueForTesting(_:)": "Debug dequeue hold",
        "TurnDomain.continueDelivery()": "Shared non-generic scheduler hop",
        "DomainDelivery.append(at:_:)": "Shared FIFO of erased batches",
        "DomainDelivery.drain(on:)": "Shared drain of erased batches",
    ]

    struct Member {
        let owner: String
        let name: String
        let key: String
        let location: String
        let root: Bool
        let needsAttribute: Bool
        let references: Set<String>
    }

    // Follow references through helpers, even internal ones, across files and conditional branches.
    // Syntax cannot resolve receivers or overloads. Visit every matching base name, including
    // references passed as values. This does not infer calls through dynamic dispatch or aliases.
    static func reachable(_ files: [(path: String, source: String)]) -> [Member] {
        let members = files.flatMap { file in
            let tree = Parser.parse(source: file.source)
            let visitor = Collector(path: file.path, tree: tree)
            visitor.walk(tree)
            return visitor.members
        }
        let byName = Dictionary(grouping: members.indices) { members[$0].name }
        var pending = members.indices.filter { members[$0].root }
        var seen = Set<Int>()
        while let index = pending.popLast() {
            guard seen.insert(index).inserted else { continue }
            for name in members[index].references {
                pending.append(contentsOf: byName[name] ?? [])
            }
        }
        return seen.sorted().map { members[$0] }
    }

    static func findings(_ members: [Member], allowing reasons: [String: String] = [:]) -> [String] {
        var remaining = reasons
        var issues: [String] = []
        for member in members where member.needsAttribute {
            if let reason = remaining.removeValue(forKey: member.key), reason.contains(where: { !$0.isWhitespace }) {
                continue
            }
            issues.append("\(member.location): #1688 \(member.key) needs @inlinable or adopters run generic code without an error")
        }
        return issues + remaining.keys.sorted().map { "#1688 stale @inlinable exception for \($0)" }
    }

    private final class References: SyntaxVisitor {
        var names = Set<String>()

        override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
            let name = node.baseName.text
            names.insert(owners.contains(name) ? "init" : name)
            return .visitChildren
        }

        override func visit(_ node: SubscriptCallExprSyntax) -> SyntaxVisitorContinueKind {
            names.insert("subscript")
            return .visitChildren
        }
    }

    private final class Collector: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var members: [Member] = []

        init(path: String, tree: SourceFileSyntax) {
            self.path = path
            converter = SourceLocationConverter(fileName: path, tree: tree)
            super.init(viewMode: .sourceAccurate)
        }

        // An extension can supply the default access. A public nominal type cannot.
        private func access(_ modifiers: DeclModifierListSyntax) -> String? {
            modifiers.first {
                $0.detail == nil && ["open", "public", "package", "internal", "fileprivate", "private"].contains($0.name.text)
            }?.name.text
        }

        private func scope(_ item: MemberBlockItemSyntax) -> (String, String?)? {
            var parent = item.parent
            while let node = parent {
                if let ext = node.as(ExtensionDeclSyntax.self) {
                    return (TurnRulesLint.lastComponent(ext.extendedType.trimmedDescription), access(ext.modifiers))
                }
                if let type = node.as(ClassDeclSyntax.self) { return (type.name.text, nil) }
                if let type = node.as(ActorDeclSyntax.self) { return (type.name.text, nil) }
                if let type = node.as(StructDeclSyntax.self) { return (type.name.text, nil) }
                if let type = node.as(ProtocolDeclSyntax.self) { return (type.name.text, nil) }
                parent = node.parent
            }
            return nil
        }

        override func visit(_ item: MemberBlockItemSyntax) -> SyntaxVisitorContinueKind {
            let decl = item.decl
            if decl.is(IfConfigDeclSyntax.self) { return .visitChildren }
            guard let (owner, inherited) = scope(item), owners.contains(owner) else { return .skipChildren }

            func record(
                _ node: some WithAttributesSyntax & WithModifiersSyntax, _ name: String,
                _ parameters: FunctionParameterClauseSyntax?, _ body: some SyntaxProtocol
            ) {
                let attributes = node.attributes.compactMap { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription }
                let visible = ["public", "open", "package"].contains(access(node.modifiers) ?? inherited ?? "")
                let generic = owner == "TurnActor" || owner == "TurnCore" || node.tokens(viewMode: .sourceAccurate)
                    .prefix { $0.position < body.position }
                    .contains { ["TurnMachine", "TurnActor", "TurnCore"].contains($0.text) }
                let labels = parameters.map { clause in
                    "(" + clause.parameters.map { $0.firstName.text + ":" }.joined() + ")"
                } ?? ""
                let references = References(viewMode: .sourceAccurate)
                references.walk(body)
                let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
                members.append(Member(
                    owner: owner, name: name, key: owner + "." + name + labels, location: "\(path):\(line)",
                    root: visible || generic,
                    needsAttribute: (visible || attributes.contains("usableFromInline")) && !attributes.contains("inlinable"),
                    references: references.names
                ))
            }

            if let function = decl.as(FunctionDeclSyntax.self), let body = function.body {
                record(function, function.name.text, function.signature.parameterClause, body)
            } else if let initializer = decl.as(InitializerDeclSyntax.self), let body = initializer.body {
                record(initializer, "init", initializer.signature.parameterClause, body)
            } else if let subscriptDecl = decl.as(SubscriptDeclSyntax.self), let body = subscriptDecl.accessorBlock {
                record(subscriptDecl, "subscript", subscriptDecl.parameterClause, body)
            } else if let variable = decl.as(VariableDeclSyntax.self) {
                for binding in variable.bindings {
                    guard let block = binding.accessorBlock, let name = binding.pattern.as(IdentifierPatternSyntax.self)
                    else { continue }
                    if case .accessors(let list) = block.accessors,
                       list.contains(where: { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }) { continue }
                    record(variable, name.identifier.text, nil, block)
                }
            }
            // A declaration nested inside a member is not another member of this type.
            return .skipChildren
        }
    }
}

@Suite("Turn entry and step specialization (#1688)")
struct TurnInlinableLintTests {
    private typealias Lint = TurnInlinableLint

    @Test("Every declaration kind requires @inlinable", arguments: [
        "public func send(_ input: M.Input) {}",
        "package init(_ value: Int) {}",
        "@usableFromInline subscript(_ key: Int) -> Int { key }",
        "package var current: Int { get { 1 } }",
        "public var ready: Bool { true }",
    ])
    func declarationKinds(_ declaration: String) {
        func check(_ prefix: String) -> [String] {
            Lint.findings(Lint.reachable([("X.swift", "extension TurnCore where M: P {\n\(prefix)\(declaration)\n}")]))
        }
        let issues = check("")
        #expect(issues.count == 1)
        #expect(issues.first?.contains("X.swift:2: #1688 TurnCore.") == true)
        #expect(issues.first?.contains("adopters run generic code without an error") == true)
        #expect(check("@inlinable ").isEmpty)
    }

    @Test("All branches, extension access and explicit overrides count, excluding stored and nested declarations")
    func scopeAndAccess() {
        let source = """
        public extension SwiftStateTurns.TurnActor {
            #if DEBUG
            @inline(__always) func debugEntry() {}
            #else
            func newEntry() {}
            #endif
            internal func hidden() {}
            @inlinable func outer() { func local() {} }
            struct Nested { public func other() {} }
        }
        public final class TurnCore<M: TurnMachine> {
            public var stored = 0
            public var observed: Int { didSet {} }
            func hidden() {}
        }
        extension Unrelated { public func newEntry() {} }
        """
        let issues = Lint.findings(Lint.reachable([("X.swift", source)]))
        #expect(issues.count == 2)
        #expect(issues.contains { $0.contains("TurnActor.debugEntry()") })
        #expect(issues.contains { $0.contains("TurnActor.newEntry()") })
    }

    @Test("Follow cross-file helpers, initializers, properties, subscripts and cycles in the delivery path")
    func delivery() {
        let files = [
            ("A.swift", "extension TurnActor { @inlinable package func query() { binding.forward() } }"),
            ("B.swift", """
            final class DomainBinding {
                func forward() { _ = DomainDelivery().value[0] }
                @usableFromInline func unused() {}
                @usableFromInline func generic<T>(_ t: T) where T: TurnMachine {}
            }
            final class DomainDelivery {
                @usableFromInline init() {}
                @usableFromInline var value: Self { self }
                @usableFromInline subscript(_ i: Int) -> Int { domain.run(); return i }
            }
            actor TurnDomain {
                @usableFromInline func run() { binding.forward() }
                package func futureEntry() {}
            }
            """),
        ]
        let missing = Lint.reachable(files).filter(\.needsAttribute).map(\.key)
        #expect(missing == [
            "DomainBinding.generic(_:)", "DomainDelivery.init()", "DomainDelivery.value",
            "DomainDelivery.subscript(_:)", "TurnDomain.run()", "TurnDomain.futureEntry()",
        ])
    }

    @Test("One reason excuses exactly one missing declaration and expires when fixed")
    func exactExceptions() {
        let reasons = ["TurnActor.cold(_:)": "Debug hook"]
        func check(_ body: String, _ allowed: [String: String]) -> [String] {
            Lint.findings(Lint.reachable([("X.swift", "extension TurnActor { \(body) }")]), allowing: allowed)
        }
        let cold = "package func cold(_ a: Int) {}"
        #expect(check(cold, reasons).isEmpty)
        #expect(check(cold, ["TurnActor.cold(_:)": " "]).count == 1)
        #expect(check(cold + "; package func cold(_ a: Bool) {}", reasons).count == 1)
        #expect(check("@inlinable " + cold, reasons) == ["#1688 stale @inlinable exception for TurnActor.cold(_:)"])
        #expect(check("", reasons).count == 1)
    }

    @Test("Repository entry and step paths expose their bodies to adopters")
    func repository() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = try swiftFiles(under: root, in: ["Sources/SwiftStateTurns"]).map { path in
            (path, try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8))
        }
        let members = Lint.reachable(files)
        #expect(Set(members.map(\.owner)) == Lint.owners)
        let keys = Set(members.map(\.key))
        for entry in ["receiveAndQuery(_:in:)", "acceptsEntry(in:diagnoseOnly:)", "checkedQuery(_:in:)", "afterDelivery(_:)"] {
            #expect(keys.contains("TurnActor." + entry), "Missing query-path declaration \(entry)")
        }
        let issues = Lint.findings(members, allowing: Lint.exceptions)
        #expect(issues.isEmpty, "\(issues.joined(separator: "\n"))")
    }
}
