// Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift
//
// Rule 6 of Notes/design/handler-principles.md, the phase split (#1616; the maintainer's decision
// on #546, issuecomment-7802691241): what a resolver or a request settles reaches the decision
// through its context or its input, never through an arbitrary await inside a link. A link's
// worker (the `run:` closure of `.prepare`, `.gate` and `.step`) may await only:
// - a SANCTIONED callee: a framework port or resolver whose result returns to the flow as the
//   worker's result, its input. Permanent, keyed by (path, callee), so the same spelling in
//   another flow isn't sanctioned; #1616 later describes each as a request. Or
// - an INTERIM site, frozen by (file, link label, callee) with its issue and the PR that removes
//   it (B3-1c's PRs for the adapter's flows), with `==` semantics as `ActFreezeLint`: a new await
//   and a stale entry both fail. The list ends empty.
//
// Found by syntax (SwiftParser): a call to `prepare`, `gate` or `step` (a member or a plain
// name), and its closure under the `run:` label: an argument in the parentheses, or a labeled
// additional trailing closure (`{ … } run: { … } validate: …`), on one line or several. Inside
// it, every `await` counts, `for await` and `async let` included, in nested closures too (a
// `Task { await … }` isn't a way around it). The callee is the awaited call's name as written
// (`worker.interimAct`, `holds.at`), with `try`, `?`, `!` and a following operator
// (`?? x`, `!= nil`) stripped.
//
// Limits: an await inside a helper the worker calls isn't followed; a worker passed by name
// (`run: work`) isn't read, so Sources may not pass one (the second rule below), outside the
// engine's own plumbing (`Sources/SwiftStateTurns`, which forwards `FlowRun` values it is given).

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private let linkWorkerLintRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

enum LinkWorkerAwaitLint {
    /// One await in a link worker.
    struct Site: Hashable, CustomStringConvertible {
        let path: String
        let link: String
        let callee: String
        var description: String { "\(path) [\(link)] \(callee)" }
    }

    /// An await found, with its line for the message.
    struct Found {
        let site: Site
        let line: Int
    }

    /// A worker passed by name (not a closure) under `run:`.
    struct ByName {
        let path: String
        let line: Int
        let text: String
    }

    static let linkFactories: Set<String> = ["prepare", "gate", "step"]
    /// The engine's own plumbing forwards `FlowRun` values by name.
    static let enginePrefix = "Sources/SwiftStateTurns/"

    static func scan(_ files: [(path: String, source: String)]) -> (awaits: [Found], byName: [ByName]) {
        var awaits: [Found] = []
        var byName: [ByName] = []
        for file in files {
            let tree = Parser.parse(source: file.source)
            let visitor = Visitor(path: file.path, converter: SourceLocationConverter(fileName: file.path, tree: tree))
            visitor.walk(tree)
            awaits += visitor.awaits
            byName += visitor.byName
        }
        return (awaits, byName)
    }

    /// The awaited call's name as written: `try`, `?`, `!` and a following operator stripped.
    static func callee(of expression: ExprSyntax) -> String {
        var expr = expression
        while true {
            if let t = expr.as(TryExprSyntax.self) { expr = t.expression; continue }
            if let s = expr.as(SequenceExprSyntax.self), let first = s.elements.first { expr = first; continue }
            if let f = expr.as(ForceUnwrapExprSyntax.self) { expr = f.expression; continue }
            if let o = expr.as(OptionalChainingExprSyntax.self) { expr = o.expression; continue }
            if let p = expr.as(TupleExprSyntax.self), p.elements.count == 1, let only = p.elements.first { expr = only.expression; continue }
            break
        }
        if let call = expr.as(FunctionCallExprSyntax.self) { return normalized(call.calledExpression.trimmedDescription) }
        return normalized(expr.trimmedDescription)
    }

    /// Whitespace removed: a call split over lines (`svc\n  .load`) is the same callee.
    static func normalized(_ text: String) -> String {
        String(text.filter { !$0.isWhitespace })
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var awaits: [Found] = []
        var byName: [ByName] = []
        /// The worker closures found, by their link's label.
        private var workers: [SyntaxIdentifier: String] = [:]
        /// The labels of the workers that enclose the current node, innermost last.
        private var stack: [String] = []

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        private static func calleeName(_ call: FunctionCallExprSyntax) -> String? {
            if let name = call.calledExpression.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
            if let member = call.calledExpression.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
            return nil
        }

        /// The link's label: its first argument when it is a string literal, else "?".
        private static func label(_ call: FunctionCallExprSyntax) -> String {
            guard let first = call.arguments.first?.expression.as(StringLiteralExprSyntax.self) else { return "?" }
            return first.segments.trimmedDescription
        }

        private func line(_ node: some SyntaxProtocol) -> Int { node.startLocation(converter: converter).line }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            if let name = Self.calleeName(node), LinkWorkerAwaitLint.linkFactories.contains(name) {
                let label = Self.label(node)
                for argument in node.arguments where argument.label?.text == "run" {
                    if let closure = argument.expression.as(ClosureExprSyntax.self) {
                        workers[closure.id] = label
                    } else {
                        byName.append(ByName(path: path, line: line(argument), text: argument.expression.trimmedDescription))
                    }
                }
                for extra in node.additionalTrailingClosures where extra.label.text == "run" {
                    workers[extra.closure.id] = label
                }
            }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            if let label = workers[node.id] { stack.append(label) }
            return .visitChildren
        }

        override func visitPost(_ node: ClosureExprSyntax) {
            if workers[node.id] != nil { stack.removeLast() }
        }

        private func note(_ callee: String, at node: some SyntaxProtocol) {
            guard let link = stack.last else { return }
            awaits.append(Found(site: Site(path: path, link: link, callee: callee), line: line(node)))
        }

        override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind {
            note(LinkWorkerAwaitLint.callee(of: node.expression), at: node)
            return .visitChildren
        }

        override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
            if node.awaitKeyword != nil { note("for await " + LinkWorkerAwaitLint.callee(of: node.sequence), at: node) }
            return .visitChildren
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            let isAsyncLet = node.modifiers.contains { $0.name.text == "async" }
            if isAsyncLet {
                for binding in node.bindings {
                    if let value = binding.initializer?.value { note("async let " + LinkWorkerAwaitLint.callee(of: value), at: node) }
                }
            }
            return .visitChildren
        }
    }
}

extension LinkWorkerAwaitLint {
    /// A callee a worker is supposed to await, where it awaits it: a framework port or resolver
    /// whose result returns to the flow as the worker's result (its input). Keyed by (path, callee),
    /// so a local spelling (`port?.landDidFail`) in another flow isn't sanctioned. Permanent;
    /// #1616 later describes each as a request. `why` says which.
    struct Sanctioned: Hashable {
        let path: String
        let callee: String
    }

    static let keeperRuntime = "Sources/SwiftStateTree/Runtime/"

    static let sanctioned: [Sanctioned: String] = [
        Sanctioned(path: keeperRuntime + "KeeperJoinFlow.swift", callee: "KeeperModel.joinRunResolvers"):
            "the keeper join's resolvers: their results are the worker's result, the commit's input",
        Sanctioned(path: keeperRuntime + "KeeperLeaveFlow.swift", callee: "KeeperModel.leaveFlowRunResolvers"):
            "the keeper leave's resolvers: their results are the worker's result, the append's input",
        Sanctioned(path: keeperRuntime + "KeeperDrainFlow.swift", callee: "KeeperModel.drainFlowRunHandlerResolvers"):
            "the drain's OnDestroyWhenEmpty and OnFinalize resolvers: their results are the worker's result, the handler's input",
        Sanctioned(path: keeperRuntime + "KeeperDrainFlow.swift", callee: "port?.landDidFail"):
            "the teardown port's failure notice (the drain flow carries the land's end; its requests are its effects)",
        Sanctioned(path: keeperRuntime + "KeeperDrainFlow.swift", callee: "payload.step.handler"):
            "the drain's AfterFinalize handler, a framework port the teardown runs",
        Sanctioned(path: keeperRuntime + "KeeperDrainFlow.swift", callee: "ports.captured?.onLandDestroyed"):
            "the teardown's destroyed notice, a framework port the teardown runs",
    ]

    /// An interim site, frozen with `==` semantics: its issue and the change that removes it.
    struct Interim {
        let site: Site
        let issue: String
        let removedBy: String
    }

    static let adapterFlows = "Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift"

    /// One entry per call site (a site awaited twice in one worker is listed twice). Lower the
    /// list when a site goes; never add one without its issue and its removing change.
    static let interim: [Interim] = [
        Interim(site: Site(path: adapterFlows, link: "sync", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 5 (lagSync)"),
        Interim(site: Site(path: adapterFlows, link: "sync", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 5 (lagSync)"),
        Interim(site: Site(path: adapterFlows, link: "sync", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 5 (lagSync)"),
        Interim(site: Site(path: adapterFlows, link: "timeout", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 2 (flipTimeout)"),
        Interim(site: Site(path: adapterFlows, link: "detach", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 4 (disconnect)"),
        Interim(site: Site(path: adapterFlows, link: "detach", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 4 (disconnect)"),
        Interim(site: Site(path: adapterFlows, link: "keeperLeave", callee: "TransportAdapter.keeperLeave"), issue: "#546", removedBy: "B3-1c PR 4 (disconnect)"),
        Interim(site: Site(path: adapterFlows, link: "keeperLeave", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 4 (disconnect)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "webSocketTransport.mapSession"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "worker.interimAct"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "start", callee: "webSocketTransport.unregisterSession"), issue: "#546", removedBy: "B3-1c PR 3 (joinStart)"),
        Interim(site: Site(path: adapterFlows, link: "queued", callee: "holds.at"), issue: "#546", removedBy: "B3-1c PR 2 and PR 4 (the lane links flipTimeout and disconnect share; the later one removes it)"),
    ]

    static let reason = "rule 6, the phase split (handler-principles.md; #1616; #546 issuecomment-7802691241): what a resolver or a request settles reaches the decision through its context or its input, never through an arbitrary await inside a link"

    /// The findings: an await outside both lists, an interim count that doesn't match (`==`), a
    /// sanctioned callee no worker awaits, and a worker passed by name outside the engine.
    static func check(_ files: [(path: String, source: String)],
                      sanctioned: [Sanctioned: String] = sanctioned, interim: [Interim] = interim) -> [String] {
        let (awaits, byName) = scan(files)
        var findings: [String] = []
        var expected: [Site: Int] = [:]
        for entry in interim { expected[entry.site, default: 0] += 1 }
        var seen: [Site: [Int]] = [:]
        var sanctionedSeen: Set<Sanctioned> = []
        for found in awaits {
            let key = Sanctioned(path: found.site.path, callee: found.site.callee)
            if sanctioned[key] != nil {
                sanctionedSeen.insert(key)
                continue
            }
            seen[found.site, default: []].append(found.line)
        }
        for (site, lines) in seen.sorted(by: { $0.key.description < $1.key.description }) {
            let allowed = expected[site] ?? 0
            if lines.count > allowed {
                let at = lines.map { "\(site.path):\($0)" }.joined(separator: ", ")
                findings.append("\(at): `\(site.callee)` awaited in link `\(site.link)`'s worker (\(lines.count) site(s), \(allowed) frozen): \(reason). A framework port or resolver whose result returns as the worker's result belongs in `sanctioned` (by path and callee); anything else is an `interim` site with its issue and removing change, or is redesigned")
            }
        }
        for (site, count) in expected.sorted(by: { $0.key.description < $1.key.description }) {
            let found = seen[site]?.count ?? 0
            if found < count {
                findings.append("stale interim entry: \(site) is listed \(count) time(s) but awaited \(found) time(s): lower the list (== semantics)")
            }
        }
        for key in sanctioned.keys.sorted(by: { ($0.path, $0.callee) < ($1.path, $1.callee) }) where !sanctionedSeen.contains(key) {
            findings.append("stale sanctioned entry: no link worker in \(key.path) awaits `\(key.callee)`: remove it")
        }
        for name in byName where !name.path.hasPrefix(enginePrefix) {
            findings.append("\(name.path):\(name.line): a link worker passed by name (`run: \(name.text)`): write it as a closure, so this lint reads its awaits (\(reason))")
        }
        return findings
    }
}

@Suite("Link workers await only sanctioned callees and frozen interim sites (rule 6, #1616)")
struct LinkWorkerAwaitLintTests {
    private static func callees(_ source: String) -> [String] {
        LinkWorkerAwaitLint.scan([("Sources/X.swift", source)]).awaits.map { "[\($0.site.link)] \($0.site.callee)" }
    }

    @Test("Every spelling of a worker and of an await is found", arguments: [
        // `run:` in the parentheses.
        ("f.step(\"s\", yields: Int.self, run: { a, w in try await svc.load(a) }) { _, _, _, _, _ in .keep() }", "[s] svc.load"),
        // A labeled additional trailing closure, one line and several.
        ("f.prepare(\"p\", resolving: Int.self, yields: Int.self) { _, v in v } run: { v, w in await svc.load(v) } validate: { _, _ in .accept(()) } apply: { _, v, _ in v }", "[p] svc.load"),
        ("f.prepare(\"p\", resolving: Int.self, yields: Int.self) { _, v in v }\n  run: { v, w in\n    let x = await svc\n      .load(v)\n    return x\n  } validate: { _, _ in .accept(()) } apply: { _, v, _ in v }", "[p] svc.load"),
        // A gate's worker, a plain-name factory.
        (".gate(\"g\", maxRuns: 1, resolves: nil, run: { v, w in await svc.load(v) }) { _, _, v, _ in .open(v) }", "[g] svc.load"),
        ("prepare(\"p\", run: { v, w in await svc.load(v) })", "[p] svc.load"),
        // Nested closures, for await, async let.
        ("f.step(\"s\", run: { a, w in Task { await svc.load(a) }; return 1 })", "[s] svc.load"),
        ("f.step(\"s\", run: { a, w in for await x in svc.stream { _ = x }; return 1 })", "[s] for await svc.stream"),
        ("f.step(\"s\", run: { a, w in async let x = svc.load(a); return 1 })", "[s] async let svc.load"),
        // try, an operator after the call, optional chaining, a guard.
        ("f.step(\"s\", run: { a, w in await w.interimAct { $0.x() } != nil })", "[s] w.interimAct"),
        ("f.step(\"s\", run: { a, w in let t = await w.interimAct { $0.t() } ?? nil; return t })", "[s] w.interimAct"),
        ("f.step(\"s\", run: { a, w in await port?.notify(a); return a })", "[s] port?.notify"),
        ("f.step(\"s\", run: { a, w in guard let r = try await svc.load(a) else { return 0 }; return r })", "[s] svc.load"),
    ] as [(String, String)])
    func findsEverySpelling(_ source: String, _ expected: String) {
        #expect(Self.callees(source) == [expected], "\(Self.callees(source))")
    }

    @Test("An await outside a worker, or in a link's other closures, or in a comment, isn't counted", arguments: [
        "func f() async { await svc.load(1) }",
        "f.prepare(\"p\", resolving: Int.self, yields: Int.self) { _, v in v } run: { v, w in v } validate: { _, _ in .accept(()) } apply: { _, v, _ in v }",
        "f.step(\"s\", run: { a, w in\n  // await svc.load(a)\n  return a\n})",
        "other(\"x\", run: { a in await svc.load(a) })",
        "f.prepare(\"p\", other: { a in await svc.load(a) })",
    ])
    func ignoresOtherAwaits(_ source: String) {
        #expect(Self.callees(source).isEmpty, "\(Self.callees(source))")
    }

    private static let site = LinkWorkerAwaitLint.Site(path: "Sources/X.swift", link: "p", callee: "svc.load")
    private static let worker = "f.prepare(\"p\", run: { v, w in await svc.load(v) })"

    @Test("A new await fails, naming rule 6 and #1616 and where it would belong")
    func newAwaitFails() {
        let findings = LinkWorkerAwaitLint.check([("Sources/X.swift", Self.worker)], sanctioned: [:], interim: [])
        #expect(findings.count == 1, "\(findings)")
        #expect(findings.first?.hasPrefix("Sources/X.swift:1: `svc.load` awaited in link `p`'s worker") == true, "\(findings)")
        #expect(findings.first?.contains("rule 6, the phase split") == true)
        #expect(findings.first?.contains("#1616") == true)
        #expect(findings.first?.contains("`sanctioned`") == true && findings.first?.contains("`interim`") == true)
    }

    @Test("An interim entry matches its site exactly (==): one more site fails, and a stale entry fails")
    func interimIsExact() {
        let entry = LinkWorkerAwaitLint.Interim(site: Self.site, issue: "#1", removedBy: "x")
        #expect(LinkWorkerAwaitLint.check([("Sources/X.swift", Self.worker)], sanctioned: [:], interim: [entry]).isEmpty)
        let twice = "f.prepare(\"p\", run: { v, w in await svc.load(v); await svc.load(v) })"
        #expect(LinkWorkerAwaitLint.check([("Sources/X.swift", twice)], sanctioned: [:], interim: [entry]).count == 1)
        // The call removed, the entry left.
        let stale = LinkWorkerAwaitLint.check([("Sources/X.swift", "f.prepare(\"p\", run: { v, w in v })")], sanctioned: [:], interim: [entry])
        #expect(stale.count == 1 && stale.first?.hasPrefix("stale interim entry") == true, "\(stale)")
        // Another link or file is another site.
        let elsewhere = LinkWorkerAwaitLint.check([("Sources/X.swift", "f.prepare(\"q\", run: { v, w in await svc.load(v) })")],
                                                  sanctioned: [:], interim: [entry])
        #expect(elsewhere.count == 2, "\(elsewhere)")
    }

    @Test("A sanctioned callee passes in its file's workers; the same spelling in another file fails; an entry no worker awaits is stale")
    func sanctionedByPathAndCallee() {
        let sanctioned = [LinkWorkerAwaitLint.Sanctioned(path: "Sources/X.swift", callee: "svc.load"): "a framework port"]
        let twoLinks = "f.prepare(\"p\", run: { v, w in await svc.load(v) }).prepare(\"q\", run: { v, w in await svc.load(v) })"
        #expect(LinkWorkerAwaitLint.check([("Sources/X.swift", twoLinks)], sanctioned: sanctioned, interim: []).isEmpty)
        // The same spelling in another file (another flow's own `svc`) isn't sanctioned.
        let elsewhere = LinkWorkerAwaitLint.check([("Sources/X.swift", Self.worker), ("Sources/Y.swift", Self.worker)],
                                                  sanctioned: sanctioned, interim: [])
        #expect(elsewhere.count == 1 && elsewhere.first?.hasPrefix("Sources/Y.swift:1: `svc.load`") == true, "\(elsewhere)")
        let stale = LinkWorkerAwaitLint.check([("Sources/X.swift", "f.prepare(\"p\", run: { v, w in v })")], sanctioned: sanctioned, interim: [])
        #expect(stale == ["stale sanctioned entry: no link worker in Sources/X.swift awaits `svc.load`: remove it"])
    }

    @Test("A worker passed by name fails outside the engine's own plumbing")
    func workerByName() {
        let source = "f.prepare(\"p\", run: work)"
        let findings = LinkWorkerAwaitLint.check([("Sources/X.swift", source)], sanctioned: [:], interim: [])
        #expect(findings.count == 1 && findings.first?.contains("passed by name (`run: work`)") == true, "\(findings)")
        #expect(LinkWorkerAwaitLint.check([("Sources/SwiftStateTurns/FlowBuilder.swift", source)], sanctioned: [:], interim: []).isEmpty)
    }

    @Test("The repository: every link worker's await is sanctioned or a frozen interim site")
    func repository() throws {
        let files = try swiftFiles(under: linkWorkerLintRepositoryRoot, in: ["Sources"]).map { path in
            (path, try String(contentsOf: linkWorkerLintRepositoryRoot.appendingPathComponent(path), encoding: .utf8))
        }
        // A path change that finds nothing would pass vacuously.
        try #require(files.contains { $0.0 == LinkWorkerAwaitLint.adapterFlows })
        try #require(files.contains { $0.0 == "Sources/SwiftStateTree/Runtime/KeeperJoinFlow.swift" })
        let findings = LinkWorkerAwaitLint.check(files)
        #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
    }
}
