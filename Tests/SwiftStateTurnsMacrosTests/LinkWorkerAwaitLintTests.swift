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
        // J17. The engine may hold before the ledger read. Its run remains synchronous.
        ("f.prepare(\"ledger\", beforeRun: { await holds.at(.joinStartEntry) }) { _, v in v } run: { v, w in await Task.yield(); return v }", "[ledger] Task.yield"),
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
        #expect(LinkWorkerAwaitLint.interim.count == 3)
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

// MARK: - Owed command tasks (#546 B3-1c step 0b)
//
// The adapter's `runOwed` performs each owed command synchronously (0a C5). A command whose
// outcome needs an await launches a Task, and that Task's awaits are the same kind of hidden
// wait a link worker's would be. So, for each arm of the `switch` in a `runOwed`, keyed by
// (path, command case):
// - a task is a `Task { … }` closure literal written at the arm (`Task(priority:) { … }` and a
//   generic `Task<…> { … }` too). Its awaits, nested closures included, are listed in source
//   order (Q1: a pre-order walk, branches flattened), one list per task, the tasks in source order;
//   the whole `[[callee]]` matches a SANCTIONED or an INTERIM entry with `==` (order, callee,
//   multiplicity, task boundaries). An arm without tasks has an empty list. A missing arm makes its entry stale.
// - `Task.detached`, `Task(operation: f)` with a function reference, `addTask` and `async let`
//   are rejected anywhere in an arm, and so are a Task inside a Task, and an async closure that
//   awaits outside a task (it would run later, unaccounted) (Q2, Q4).
// - an arm with several patterns, a `default:` arm or a pattern that names no case is rejected (Q3).
// - a call anywhere in an arm to a function that launches a task or calls a direct launcher is
//   a LAUNCHER (Q2, matched by name, conservatively: every declaration with that name counts).
//   It passes only when listed `==` by (path, command case, callee) with its reason. Its own
//   awaits aren't followed (a stated limit), and a listed launcher no arm calls is stale.
// Limits: follow one helper to a direct launcher. Longer chains risk unrelated matches by base name.
// Write Task literals directly, not Task<Void, Never>.init(operation:), and dispatch in one switch:
// explicit initializer calls and a second dispatch switch in runOwed are outside this syntax scan.
// Whether a sanctioned callee really is an entry that validates the command's ticket, or the one
// port the command exists for wrapped so it can't throw, is not a syntax question (Q5): each
// entry's reason says it, and review checks it.

extension LinkWorkerAwaitLint {
    /// An arm of a `runOwed` switch.
    struct CommandKey: Hashable, CustomStringConvertible {
        let path: String
        let command: String
        var description: String { "\(path) [\(command)]" }
    }

    /// A call to a task-launching function from an arm.
    struct Launcher: Hashable, CustomStringConvertible {
        let path: String
        let command: String
        let callee: String
        var description: String { "\(path) [\(command)] \(callee)" }
    }

    /// An arm's tasks, each its awaits in source order, with the reason they are allowed.
    struct CommandTasks {
        let tasks: [[String]]
        let why: String
    }

    /// What one scan of the command arms found.
    struct CommandScan {
        var tasks: [CommandKey: [[String]]] = [:]
        var lines: [CommandKey: Int] = [:]
        /// Calls from an arm, by the callee's base name, before the launcher names are known.
        var calls: [(launcher: Launcher, base: String, line: Int)] = []
        /// Names of functions that launch a task (`Task`, `Task.detached`, `addTask`, `async let`).
        var launching: Set<String> = ["makeJoin", "enqueue", "enqueueClose"]
        var problems: [String] = []
    }

    static func scanCommands(_ files: [(path: String, source: String)]) -> CommandScan {
        var scan = CommandScan()
        var callers: [String: Set<String>] = [:]
        for file in files {
            let tree = Parser.parse(source: file.source)
            let converter = SourceLocationConverter(fileName: file.path, tree: tree)
            let arms = CommandVisitor(path: file.path, converter: converter)
            arms.walk(tree)
            for (key, tasks) in arms.tasks { scan.tasks[key, default: []] += tasks }
            for (key, line) in arms.lines where scan.lines[key] == nil { scan.lines[key] = line }
            scan.calls += arms.calls
            scan.problems += arms.problems
            let spawns = SpawnVisitor(viewMode: .sourceAccurate)
            spawns.walk(tree)
            scan.launching.formUnion(spawns.launching)
            for (callee, names) in spawns.callers { callers[callee, default: []].formUnion(names) }
        }
        // Resolve across files after collecting all direct launchers. Stop at one wrapper.
        let direct = scan.launching
        for name in direct {
            if let wrappers = callers[name] { scan.launching.formUnion(wrappers) }
        }
        return scan
    }

    /// Whether `call` creates a task: `Task { … }`, `Task(priority:) { … }`, `Task<…> { … }`.
    static func isTaskLiteral(_ call: FunctionCallExprSyntax) -> Bool {
        var called = ExprSyntax(call.calledExpression)
        if let generic = called.as(GenericSpecializationExprSyntax.self) { called = generic.expression }
        return called.as(DeclReferenceExprSyntax.self)?.baseName.text == "Task"
    }

    /// The task body of a task literal: its trailing closure or its `operation:` closure.
    static func taskBody(_ call: FunctionCallExprSyntax) -> ClosureExprSyntax? {
        if let trailing = call.trailingClosure { return trailing }
        return call.arguments.first { $0.label?.text == "operation" }?.expression.as(ClosureExprSyntax.self)
    }

    /// `Task.detached`, `addTask`, `addTaskUnlessCancelled`, or a task literal with no closure body.
    static func spawnKind(_ call: FunctionCallExprSyntax) -> String? {
        if isTaskLiteral(call) { return taskBody(call) == nil ? "Task(operation:) with a function reference" : nil }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
            let name = member.declName.baseName.text
            if name == "detached", member.base?.trimmedDescription.hasPrefix("Task") == true { return "Task.detached" }
            if name == "addTask" || name == "addTaskUnlessCancelled" { return name }
        }
        return nil
    }

    static func callBase(_ called: ExprSyntax) -> String? {
        called.as(DeclReferenceExprSyntax.self)?.baseName.text
            ?? called.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }

    /// The function names whose bodies launch a task.
    private final class SpawnVisitor: SyntaxVisitor {
        var launching: Set<String> = []
        var callers: [String: Set<String>] = [:]
        private var functions: [String] = []

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            functions.append(node.name.text)
            return .visitChildren
        }

        override func visitPost(_ node: FunctionDeclSyntax) { functions.removeLast() }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard let name = functions.last else { return .visitChildren }
            if LinkWorkerAwaitLint.isTaskLiteral(node) || LinkWorkerAwaitLint.spawnKind(node) != nil {
                launching.insert(name)
            } else if let callee = LinkWorkerAwaitLint.callBase(node.calledExpression) {
                callers[callee, default: []].insert(name)
            }
            return .visitChildren
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            if let name = functions.last, node.modifiers.contains(where: { $0.name.text == "async" }) { launching.insert(name) }
            return .visitChildren
        }
    }

    /// The case an arm's pattern names: `.name`, `.name(let x)`, `let .name(x)`; nil otherwise.
    static func caseName(_ pattern: PatternSyntax) -> String? {
        var current = pattern
        if let binding = current.as(ValueBindingPatternSyntax.self) { current = binding.pattern }
        guard var expr = current.as(ExpressionPatternSyntax.self)?.expression else { return nil }
        if let call = expr.as(FunctionCallExprSyntax.self) { expr = call.calledExpression }
        guard let member = expr.as(MemberAccessExprSyntax.self), member.base == nil else { return nil }
        return member.declName.baseName.text
    }

    /// The arms of every `runOwed`'s top-level switch.
    private final class CommandVisitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var tasks: [CommandKey: [[String]]] = [:]
        var lines: [CommandKey: Int] = [:]
        var calls: [(launcher: Launcher, base: String, line: Int)] = []
        var problems: [String] = []

        /// Inside a `runOwed`, and its arms' switch (the first one met).
        private var inRunOwed = 0
        private var armSwitch: SyntaxIdentifier?
        /// The arm being read: its command, or nil for one rejected as unattributed.
        private var arm: (key: CommandKey?, id: SyntaxIdentifier)?
        /// The task bodies being read, innermost last, as indices into the arm's task list.
        private var taskBodies: [SyntaxIdentifier: Int] = [:]
        private var openTasks: [Int] = []
        /// Closures in an arm that aren't task bodies, innermost last: an await in one escapes.
        private var plainClosures = 0

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        private func line(_ node: some SyntaxProtocol) -> Int { node.startLocation(converter: converter).line }

        private func where_(_ node: some SyntaxProtocol) -> String {
            "\(path):\(line(node))" + (arm?.key.map { " [\($0.command)]" } ?? "")
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            if node.name.text == "runOwed" { inRunOwed += 1 }
            return .visitChildren
        }

        override func visitPost(_ node: FunctionDeclSyntax) {
            if node.name.text == "runOwed" {
                inRunOwed -= 1
                if inRunOwed == 0 { armSwitch = nil }
            }
        }

        override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
            if inRunOwed > 0, armSwitch == nil { armSwitch = node.id }
            return .visitChildren
        }

        override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
            guard arm == nil, let armSwitch, node.parent?.parent?.id == armSwitch else { return .visitChildren }
            var key: CommandKey?
            switch node.label {
            case .default:
                problems.append("\(path):\(line(node)): a `default:` arm in `runOwed` names no command: write one arm per command case (Q3)")
            case .case(let label):
                let items = Array(label.caseItems)
                if items.count != 1 {
                    problems.append("\(path):\(line(node)): an arm with \(items.count) patterns (`\(label.caseItems.trimmedDescription)`): write one arm per command case (Q3)")
                } else if let name = LinkWorkerAwaitLint.caseName(items[0].pattern) {
                    key = CommandKey(path: path, command: name)
                } else {
                    problems.append("\(path):\(line(node)): an arm whose pattern (`\(items[0].pattern.trimmedDescription)`) names no command case (Q3)")
                }
            }
            arm = (key, node.id)
            if let key, lines[key] == nil {
                lines[key] = line(node)
                tasks[key] = []
            }
            return .visitChildren
        }

        override func visitPost(_ node: SwitchCaseSyntax) {
            if arm?.id == node.id { arm = nil }
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard arm != nil else { return .visitChildren }
            if let kind = LinkWorkerAwaitLint.spawnKind(node) {
                problems.append("\(where_(node)): `\(kind)` in a command arm: a command's task is a `Task { … }` literal at its arm, so its awaits are read (Q2)")
            } else if LinkWorkerAwaitLint.isTaskLiteral(node), let body = LinkWorkerAwaitLint.taskBody(node) {
                if !openTasks.isEmpty || plainClosures > 0 {
                    problems.append("\(where_(node)): a task launched inside \(openTasks.isEmpty ? "a closure" : "a task") in a command arm: it escapes the arm's accounting (Q4)")
                } else if let key = arm?.key {
                    tasks[key, default: []].append([])
                    taskBodies[body.id] = tasks[key]!.count - 1
                }
            }
            let called = node.calledExpression
            let base = LinkWorkerAwaitLint.callBase(called)
            if let base, base != "Task", let key = arm?.key {
                calls.append((Launcher(path: path, command: key.command, callee: LinkWorkerAwaitLint.normalized(called.trimmedDescription)), base, line(node)))
            }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            guard arm != nil else { return .visitChildren }
            if let index = taskBodies[node.id] { openTasks.append(index) } else { plainClosures += 1 }
            return .visitChildren
        }

        override func visitPost(_ node: ClosureExprSyntax) {
            guard arm != nil else { return }
            if taskBodies[node.id] != nil { openTasks.removeLast() } else { plainClosures -= 1 }
        }

        private func note(_ callee: String, at node: some SyntaxProtocol) {
            guard arm != nil else { return }
            // An await in a plain closure inside a task still belongs to that task (nested closures
            // count); one in a closure outside every task runs later, unaccounted.
            if let index = openTasks.last, let key = arm?.key {
                tasks[key]![index].append(callee)
            } else if openTasks.isEmpty {
                problems.append("\(where_(node)): `\(callee)` awaited in an async closure outside a task in a command arm: it escapes the arm's accounting (Q4)")
            }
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
            if arm != nil, node.modifiers.contains(where: { $0.name.text == "async" }) {
                problems.append("\(where_(node)): `async let` in a command arm: a command's task is a `Task { … }` literal at its arm (Q2)")
            }
            return .visitChildren
        }
    }
}

extension LinkWorkerAwaitLint {
    /// A command's tasks that are permanent: an entry into the adapter's own core whose step
    /// validates the command's ticket, or the single port the command exists for, wrapped so it
    /// can't throw.
    static let adapterPath = "Sources/SwiftStateTreeTransport/TransportAdapter.swift"
    static let attemptMailPath = "Sources/SwiftStateTree/Runtime/KeeperAttemptMail.swift"
    static let sanctionedCommands: [CommandKey: CommandTasks] = [
        CommandKey(path: adapterPath, command: "startJoin"):
            CommandTasks(tasks: [["handle.outcome", "self.joinAnswered"]],
                         why: "#1703 waits for one keeper outcome and submits the keyed answer even on a lost advance"),
        CommandKey(path: adapterPath, command: "flipTimedOut"):
            CommandTasks(tasks: [[]], why: "One actor job logs both the event loss and timeout after handoff so user handlers cannot re-enter under C5"),
        CommandKey(path: adapterPath, command: "supersedeClose"):
            CommandTasks(tasks: [[]],
                         why: "After handoff the actor logs and launches the close without waiting for the transport"),
        CommandKey(path: adapterPath, command: "finalClose"):
            CommandTasks(tasks: [[]], why: "Hand the decided element to the writer; the writer's ceiling line runs in its own job with no await (#1705, 0b G1); its refusal fallback is the adapter's detached close (a launcher below)"),
        CommandKey(path: adapterPath, command: "droppedWriterClose"):
            CommandTasks(tasks: [], why: "Only the adapter's detached close by ID (a launcher below)"),
        CommandKey(path: adapterPath, command: "disconnectsEnded"):
            CommandTasks(tasks: [], why: "#546 B3-1c PR 4 (plan D6): answers the callers' slots in the handoff; no task"),
        CommandKey(path: adapterPath, command: "attempts"):
            CommandTasks(tasks: [], why: "#546 cut 1, 1c-2: posts the attempts' ends and answers their callers in the handoff; no task of its own (its launchers below name theirs)"),
        CommandKey(path: adapterPath, command: "mailedDetach"):
            CommandTasks(tasks: [[]], why: "#546 cut 1, 1c-2 (A2): the host cleanup and the ends' posts in the handoff; its task writes the lines and resumes the failed waiter (C5), and awaits nothing"),
        CommandKey(path: adapterPath, command: "disconnectsDone"):
            CommandTasks(tasks: [[]], why: "#546 cut 1, 1c-2 (A2): each caller's line, then its answer, outside the core (C5); awaits nothing"),
        CommandKey(path: adapterPath, command: "landFailureClose"):
            CommandTasks(tasks: [["self.closeFailedSessions"]],
                         why: "#1312 M3 step 2: the one port the command exists for, the transport's 4016 closes; no adapter state after its await"),
        CommandKey(path: adapterPath, command: "endSessionKeys"):
            CommandTasks(tasks: [["self.disconnectEnds"]],
                         why: "#546 B3-1c PR 4 (plan D4): a playerless end's one ticket-checked answered entry"),
        CommandKey(path: attemptMailPath, command: "attemptReply"):
            CommandTasks(tasks: [], why: "#546 1b-3: posts one decided reply to the other machine's mailbox through its credit; no task, no wait"),
        CommandKey(path: attemptMailPath, command: "attemptRepliesEnd"):
            CommandTasks(tasks: [], why: "#546 1b-3: posts the terminal reply for each credit left, behind the step's own replies; no task, no wait"),
    ]
    /// Command tasks frozen with their issue and removing change. 0b starts with none.
    static let interimCommands: [CommandKey: CommandTasks] = [
        CommandKey(path: adapterPath, command: "keeperLeave"):
            CommandTasks(tasks: [["self.disconnectEnds", "self.leaveKeeper", "self.finishDisconnectLeave"]],
                         why: "Interim per #546 comment 7900533182 (#546 B3-1c PR 4 plan D4): a host Task awaits the keeper leave port between two ticket-checked answered entries into the adapter's own core; removed by the keeper's posted-input intake (#1741) and cut 1"),
    ]
    /// Task-launching functions a command arm may call, by (path, command, callee), each with why.
    static let commandLaunchers: [Launcher: String] = [
        Launcher(path: adapterPath, command: "startJoin", callee: "beginHostWork"):
            "#1692 registers the answer and signals settle waiters synchronously before launch",
        Launcher(path: adapterPath, command: "startJoin", callee: "end?.advance"):
            "The name scan includes other advance methods. JoinAttemptEnd.advance only changes the locked phase",
        Launcher(path: adapterPath, command: "startJoin", callee: "keeper.makeJoin"):
            "#1703 launches the keeper synchronously before returning the join start completion",
        Launcher(path: adapterPath, command: "attempts", callee: "finishUndoneAdmission"):
            "#546 1c-2: the host clean-up runs in the handoff; its one task writes the log lines and resumes the failed waiter, outside the core (C5)",
        Launcher(path: adapterPath, command: "mailedDetach", callee: "runAttemptEffect"):
            "#546 1c-2 (A2): posts the disconnect's ends in the handoff; a disconnect owes no bound join, so no task",
        Launcher(path: adapterPath, command: "disconnectsDone", callee: "beginHostWork"):
            "#546 1c-2 (A2): registers the answers' work and signals settle waiters synchronously before launch",
        Launcher(path: adapterPath, command: "attempts", callee: "failFlips"):
            "#546 1c-2: drops the waiters of joins the land's end answered; its one task resumes and logs them, outside the core (C5)",
        Launcher(path: adapterPath, command: "attempts", callee: "runAttemptEffect"):
            "#546 1c-2: posts ends and resumes callers in the handoff; its one task asks for the sync turn that flips a bound join, and nothing waits for it",
        Launcher(path: adapterPath, command: "flipTimedOut", callee: "waiter.settle"):
            "Reaches attemptEnd.endFlip → the router's own Task (LandRouter:1255). "
            + "The explicit listing covers the callback that a one-hop scan can miss.",
        Launcher(path: adapterPath, command: "supersedeClose", callee: "self.launchSupersedeClose"):
            "Close only the captured generation and update tracking through a weak adapter reference",
        Launcher(path: adapterPath, command: "supersedeClose", callee: "outboundWriter.enqueue"):
            "Send the stamped denial and close as one writer element",
        Launcher(path: adapterPath, command: "supersedeClose", callee: "outboundWriter.enqueueClose"):
            "Queue a close without a denial on the same consumer",
        Launcher(path: adapterPath, command: "finalClose", callee: "outboundWriter.enqueue"):
            "Send the stamped final frame and its close as one writer element (#546 B3-1c PR 1 commit 5)",
        Launcher(path: adapterPath, command: "finalClose", callee: "closeSessionBehindQueuedFrames"):
            "An ended session's close behind its queued frames (#911): a writer close, and on refusal the detached close",
        Launcher(path: adapterPath, command: "finalClose", callee: "closeSessionDetached"):
            "The decided fallback of a refused enqueue: the close of the captured generation, counted as detached; no adapter state after its await",
        Launcher(path: adapterPath, command: "landFailureClose", callee: "self.closeFailedSessions"):
            "The failure's closes side by side in one task group, which the command's task awaits (#1312 M3 step 2)",
        Launcher(path: adapterPath, command: "droppedWriterClose", callee: "closeSessionDetached"):
            "The writer drop's close by ID, counted as detached (#1399 M2); no adapter state after its await",
        Launcher(path: attemptMailPath, command: "attemptReply", callee: "keeperBehavior.flowReads?.attemptReplies.reply"):
            "The name scan includes other reply methods. ReplyCreditTable.reply posts synchronously through the credit",
        Launcher(path: attemptMailPath, command: "attemptRepliesEnd", callee: "keeperBehavior.flowReads?.attemptReplies.teardown"):
            "The name scan includes other teardown methods. ReplyCreditTable.teardown posts synchronously through the credits left",
    ]

    static func checkCommands(_ files: [(path: String, source: String)],
                              sanctioned: [CommandKey: CommandTasks] = sanctionedCommands,
                              interim: [CommandKey: CommandTasks] = interimCommands,
                              launchers: [Launcher: String] = commandLaunchers) -> [String] {
        let scan = scanCommands(files)
        var findings = scan.problems
        for key in Set(sanctioned.keys).intersection(interim.keys).sorted(by: { $0.description < $1.description }) {
            findings.append("\(key) is listed both sanctioned and interim: keep one")
        }
        for (key, found) in scan.tasks.sorted(by: { $0.key.description < $1.key.description }) {
            let at = "\(key.path):\(scan.lines[key] ?? 0) [\(key.command)]"
            guard let expected = sanctioned[key] ?? interim[key] else {
                findings.append("\(at): the command launches \(found.count) task(s) awaiting \(found) with no entry: \(reason). A ticket-checked entry into the adapter's own core or the command's one port goes in `sanctionedCommands` with its reason; anything else is redesigned")
                continue
            }
            if expected.why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                findings.append("\(at): missing command reason")
            }
            if expected.tasks != found {
                findings.append("\(at): the command's tasks await \(found), but its entry lists \(expected.tasks) (== on tasks, order, callees and multiplicity)")
            }
        }
        for key in Set(sanctioned.keys).union(interim.keys).sorted(by: { $0.description < $1.description }) where scan.tasks[key] == nil {
            findings.append("stale command entry: \(key) has no matching arm: remove it")
        }
        var calledLaunchers: Set<Launcher> = []
        for call in scan.calls where scan.launching.contains(call.base) || call.launcher.callee == "waiter.settle" {
            calledLaunchers.insert(call.launcher)
            if let why = launchers[call.launcher] {
                if why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    findings.append("\(call.launcher): missing launcher reason")
                }
            } else {
                findings.append("\(call.launcher.path):\(call.line) [\(call.launcher.command)]: `\(call.launcher.callee)` launches a task or submits work (a function named `\(call.base)` creates one or calls a launcher), unlisted: list it in `commandLaunchers` with its reason, or launch the task as a literal at the arm (Q2)")
            }
        }
        for launcher in launchers.keys.sorted(by: { $0.description < $1.description }) where !calledLaunchers.contains(launcher) {
            findings.append("stale launcher entry: \(launcher) is not called as a task launcher: remove it")
        }
        return findings
    }
}

@Suite("Owed command arms launch only listed tasks with exact awaits (#546 B3-1c 0b)")
struct CommandTaskAwaitLintTests {
    typealias Lint = LinkWorkerAwaitLint
    static let path = "Sources/SwiftStateTreeTransport/TransportAdapter.swift"
    static let keeperPath = "Sources/SwiftStateTree/Runtime/LandKeeper.swift"

    /// The writer arms and future join and leave commands from the plan.
    static let arms = """
    extension TransportAdapter {
        func runOwed(_ commands: [AdapterMachine.Owed]) {
            for command in commands {
                switch command {
                case .finalClose(let session, let player, let generation):
                    outboundWriter.enqueueClose(session, for: player, generation: generation)
                case .supersedeClose(let session, let generation, let refused):
                    if hasDenial { outboundWriter.enqueue(frames) } else { outboundWriter.enqueueClose(closing) }
                    if refused {
                        Task { await transport.closeWithoutThrowing(session, generation) }
                    }
                case .startJoin(let key):
                    guard advance(key) else {
                        Task { await adapter.joinAnswered(key, .stale) }
                        continue
                    }
                    let handle = keeper.makeJoin(key)
                    outboundWriter.enqueueClose(key.session, for: player, generation: generation)
                    Task {
                        let outcome = await joinOutcomeWithoutThrowing(handle)
                        await adapter.joinAnswered(key, outcome)
                    }
                case .keeperLeave(let plan, let ticket):
                    Task {
                        await core.disconnectEnds(ticket)
                        let outcome = await leaveWithoutThrowing(plan)
                        await core.leaveCompleted(ticket, outcome)
                    }
                }
            }
        }
    }
"""

    /// The keeper's `makeJoin` launches the join's work by design; the writer's `enqueue` doesn't
    /// (its consumer task is the writer's own, started once).
    static let keeper = """
    final class LandKeeper {
        nonisolated func makeJoin(_ key: StartKey) -> KeeperJoinHandle {
            let handle = KeeperJoinHandle(key)
            Task { await self.runJoin(handle) }
            return handle
        }
    }
    final class OutboundWriter {
        func enqueue(_ element: OutboundElement) { continuation.yield(element) }
    }
    """

    static let sanctioned: [Lint.CommandKey: Lint.CommandTasks] = [
        Lint.CommandKey(path: path, command: "finalClose"):
            Lint.CommandTasks(tasks: [], why: "Final close uses the writer"),
        Lint.CommandKey(path: path, command: "supersedeClose"):
            Lint.CommandTasks(tasks: [["transport.closeWithoutThrowing"]], why: "the one port the close exists for, wrapped so it can't throw"),
        Lint.CommandKey(path: path, command: "startJoin"):
            Lint.CommandTasks(tasks: [["adapter.joinAnswered"], ["joinOutcomeWithoutThrowing", "adapter.joinAnswered"]],
                              why: "Both branches revalidate the ticket at the answered entry"),
        Lint.CommandKey(path: path, command: "keeperLeave"):
            Lint.CommandTasks(tasks: [["core.disconnectEnds", "leaveWithoutThrowing", "core.leaveCompleted"]],
                              why: "two ticket-checked entries into the adapter's own core around the leave port"),
    ]

    // The fixture uses an inline close task so it can exercise exact await matching, and copies
    // only two of the repository's commands (its other arms are its own), so a launcher listed for
    // a repository-only command isn't stale here.
    static let launchers: [Lint.Launcher: String] = Lint.commandLaunchers.filter {
        ["supersedeClose"].contains($0.key.command) && $0.key.callee != "self.launchSupersedeClose"
    }.merging([
        Lint.Launcher(path: path, command: "finalClose", callee: "outboundWriter.enqueueClose"): "Queue the final close",
        Lint.Launcher(path: path, command: "startJoin", callee: "outboundWriter.enqueueClose"):
            "Publish close only after a successful advance",
        Lint.Launcher(path: path, command: "startJoin", callee: "keeper.makeJoin"):
            "the keeper join's own work, launched by the keeper; its outcome is awaited through the handle",
    ]) { _, value in value }

    static func check(_ arms: String = arms, at path: String = path,
                      sanctioned: [Lint.CommandKey: Lint.CommandTasks] = sanctioned,
                      interim: [Lint.CommandKey: Lint.CommandTasks] = [:],
                      launchers: [Lint.Launcher: String] = launchers) -> [String] {
        Lint.checkCommands([(path, arms), (keeperPath, keeper)], sanctioned: sanctioned, interim: interim, launchers: launchers)
    }

    /// `arms` with `old` replaced by `new`, once; a fixture that doesn't change is a broken row.
    static func edited(_ old: String, _ new: String) -> String {
        if arms.components(separatedBy: old).count != 2 { Issue.record("fixture edit not found once: \(old)") }
        return arms.replacingOccurrences(of: old, with: new)
    }

    @Test("The four commands pass as listed; an arm with no task has an empty list")
    func fixturePasses() {
        #expect(Self.check() == [])
        let scan = Lint.scanCommands([(Self.path, Self.arms), (Self.keeperPath, Self.keeper)])
        #expect(scan.tasks[Lint.CommandKey(path: Self.path, command: "finalClose")] == [])
        #expect(scan.tasks[Lint.CommandKey(path: Self.path, command: "keeperLeave")] == [["core.disconnectEnds", "leaveWithoutThrowing", "core.leaveCompleted"]])
        #expect(scan.launching.contains("makeJoin") && scan.launching.contains("enqueue"))
    }

    @Test("Every spelling of a task literal is read", arguments: [
        "Task(priority: .high) {",
        "Task<Void, Never> {",
        "Task(operation: {",
    ])
    func taskSpellings(_ spelling: String) {
        let old = "                    Task {\n                        await core.disconnectEnds(ticket)"
        var source = Self.edited(old, "                    \(spelling)\n                        await core.disconnectEnds(ticket)")
        if spelling.hasSuffix("({") {
            source = source.replacingOccurrences(of: "await core.leaveCompleted(ticket, outcome)\n                    }",
                                                 with: "await core.leaveCompleted(ticket, outcome)\n                    })")
        }
        #expect(Self.check(source) == [], "\(Self.check(source))")
    }

    /// Each edit must fail with a finding that contains every listed fragment.
    @Test("A change to a listed task fails, naming path and command", arguments: [
        ("a join win with an extra await",
         "await adapter.joinAnswered(key, outcome)", "await extra(); await adapter.joinAnswered(key, outcome)",
         ["TransportAdapter.swift", "[startJoin]", "extra"]),
        ("an extra await",
         "let outcome = await leaveWithoutThrowing(plan)\n", "let outcome = await leaveWithoutThrowing(plan)\n                    await extra()\n",
         ["TransportAdapter.swift", "[keeperLeave]", "extra"]),
        ("a duplicated call",
         "await core.disconnectEnds(ticket)\n", "await core.disconnectEnds(ticket)\n                    await core.disconnectEnds(ticket)\n",
         ["[keeperLeave]", "core.disconnectEnds\", \"core.disconnectEnds"]),
        ("the leave before the first entry",
         "await core.disconnectEnds(ticket)\n                        let outcome = await leaveWithoutThrowing(plan)\n",
         "let outcome = await leaveWithoutThrowing(plan)\n                        await core.disconnectEnds(ticket)\n",
         ["[keeperLeave]", "\"leaveWithoutThrowing\", \"core.disconnectEnds\""]),
        ("a listed call deleted",
         "                    await core.leaveCompleted(ticket, outcome)\n", "",
         ["[keeperLeave]", "its entry lists"]),
        ("a second task",
         "                        Task { await transport.closeWithoutThrowing(session, generation) }\n",
         "                        Task { await transport.closeWithoutThrowing(session, generation) }\n                        Task { await transport.closeWithoutThrowing(session, generation) }\n",
         ["[supersedeClose]", "[[\"transport.closeWithoutThrowing\"], [\"transport.closeWithoutThrowing\"]]"]),
    ] as [(String, String, String, [String])])
    func listedTaskChanged(_ name: String, _ old: String, _ new: String, _ fragments: [String]) {
        let findings = Self.check(Self.edited(old, new))
        #expect(findings.count == 1, "\(name): \(findings)")
        for fragment in fragments {
            #expect(findings.first?.contains(fragment) == true, "\(name): missing \(fragment) in \(findings)")
        }
    }

    @Test("A task moved to another arm fails at both arms")
    func movedToAnotherArm() {
        let task = "                    if refused {\n                        Task { await transport.closeWithoutThrowing(session, generation) }\n                    }\n"
        var source = Self.edited(task, "")
        let mapping = "outboundWriter.enqueueClose(session, for: player, generation: generation)\n"
        source = source.replacingOccurrences(of: mapping, with: mapping + task)
        let findings = Self.check(source)
        #expect(findings.count == 2, "\(findings)")
        #expect(findings.contains { $0.contains("[finalClose]") && $0.contains("its entry lists") }, "\(findings)")
        #expect(findings.contains { $0.contains("its entry lists") && $0.contains("[supersedeClose]") }, "\(findings)")
    }

    @Test("The same arms in another file fail: the entries are keyed by path")
    func movedToAnotherFile() {
        let findings = Self.check(at: "Sources/SwiftStateTreeTransport/Other.swift")
        // Each of four arms and five launchers is both unlisted and stale.
        #expect(findings.count == 18, "\(findings.joined(separator: "\n"))")
        #expect(findings.filter { $0.hasPrefix("stale command entry") }.count == 4)
        #expect(findings.contains { $0.contains("Other.swift") && $0.contains("[keeperLeave]") && $0.contains("with no entry") })
    }

    @Test("The timeout waiter callback requires a launcher listing even without a visible task")
    func timeoutLauncher() {
        let arms = Self.edited("let handle = keeper.makeJoin(key)", "waiter.settle(outcome)\n                    let handle = keeper.makeJoin(key)")
        let findings = Self.check(arms)
        #expect(findings.count == 1 && findings.first?.contains("[startJoin]: `waiter.settle`") == true)
    }

    @Test("An unlisted helper calling a task launcher from an arm fails")
    func twoHopLauncher() {
        let arms = Self.edited("let handle = keeper.makeJoin(key)", "relay(key)\n                    let handle = keeper.makeJoin(key)")
        let findings = Self.check(arms + "\nfunc relay(_ key: StartKey) { keeper.makeJoin(key) }")
        #expect(findings.count == 1 && findings.first?.contains("[startJoin]: `relay` launches a task") == true, "\(findings)")
    }

    @Test("A launcher passes only when listed (==); an unlisted one and a stale listing fail")
    func launchers() {
        // Unlisted: the same launcher called from another arm.
        let unlisted = Self.check(Self.edited("                    Task {\n                        await core.disconnectEnds(ticket)",
                                              "                    _ = keeper.makeJoin(plan.key)\n                    Task {\n                        await core.disconnectEnds(ticket)"))
        #expect(unlisted.count == 1 && unlisted.first?.contains("[keeperLeave]: `keeper.makeJoin` launches a task") == true, "\(unlisted)")
        // Stale: the listed call removed.
        let stale = Self.check(Self.edited("let handle = keeper.makeJoin(key)", "let handle = KeeperJoinHandle(key)"))
        #expect(stale == ["stale launcher entry: \(Self.path) [startJoin] keeper.makeJoin is not called as a task launcher: remove it"], "\(stale)")
        // Unlisted, from the list's side.
        let none = Self.check(launchers: [:])
        #expect(none.count == 5 && none.contains { $0.contains("[startJoin]: `keeper.makeJoin` launches a task") }, "\(none)")
    }

    @Test("Spawns that escape the arm's accounting fail", arguments: [
        ("Task.detached",
         "                    Task {\n                        await core.disconnectEnds(ticket)", "                    Task.detached {\n                        await core.disconnectEnds(ticket)",
         "`Task.detached`"),
        ("a task by function reference",
         "                        Task { await transport.closeWithoutThrowing(session, generation) }\n",
         "                        Task(operation: closeIt)\n", "`Task(operation:) with a function reference`"),
        ("addTask",
         "await core.leaveCompleted(ticket, outcome)\n",
         "await core.leaveCompleted(ticket, outcome)\n                    await withTaskGroup(of: Void.self) { group in group.addTask { await extra() } }\n",
         "`addTask`"),
        ("async let",
         "let handle = keeper.makeJoin(key)\n", "let handle = keeper.makeJoin(key)\n                    async let early = joinOutcomeWithoutThrowing(handle)\n",
         "`async let`"),
        ("a task inside a task",
         "await core.leaveCompleted(ticket, outcome)\n", "await core.leaveCompleted(ticket, outcome)\n                    Task { await extra() }\n",
         "inside a task"),
        ("an async closure outside a task",
         "outboundWriter.enqueueClose(session, for: player, generation: generation)\n",
         "outboundWriter.enqueueClose(session, for: player, generation: generation)\n                    writer.onDrained { await extra() }\n",
         "outside a task"),
    ] as [(String, String, String, String)])
    func escapingSpawns(_ name: String, _ old: String, _ new: String, _ fragment: String) {
        let findings = Self.check(Self.edited(old, new))
        #expect(findings.contains { $0.contains(fragment) }, "\(name): \(findings)")
    }

    @Test("Arms that name no single case fail", arguments: [
        ("a default arm", "                case .keeperLeave(let plan, let ticket):", "                default:\n                    break\n                case .keeperLeave(let plan, let ticket):", "`default:`"),
        ("two patterns", "                case .finalClose(let session, let player, let generation):",
         "                case .finalClose(let session, let player, let generation), .other(let session, let player, let generation):", "2 patterns"),
        ("no case name", "                case .finalClose(let session, let player, let generation):",
         "                case let value where value.isMapping:", "names no command case"),
    ] as [(String, String, String, String)])
    func unattributedArms(_ name: String, _ old: String, _ new: String, _ fragment: String) {
        let findings = Self.check(Self.edited(old, new))
        #expect(findings.contains { $0.contains(fragment) }, "\(name): \(findings)")
    }

    @Test("`let .case(x)` names its case, and an arm listed both sanctioned and interim fails")
    func bindingPatternAndDoubleListing() {
        let binding = Self.edited("                case .keeperLeave(let plan, let ticket):", "                case let .keeperLeave(plan, ticket):")
        #expect(Self.check(binding) == [], "\(Self.check(binding))")
        let key = Lint.CommandKey(path: Self.path, command: "keeperLeave")
        let both = Self.check(interim: [key: Self.sanctioned[key]!])
        #expect(both == ["\(key) is listed both sanctioned and interim: keep one"], "\(both)")
    }

    @Test("Hidden launches and missing reasons identify the arm")
    func reviewRequired() {
        let helper = "func hidden() { Task { await work() } }"
        let source = Self.edited("let handle = keeper.makeJoin(key)", "hidden(); let handle = keeper.makeJoin(key)")
        let hidden = Self.check(source + "\n" + helper)
        #expect(hidden.contains { $0.contains(Self.path) && $0.contains("[startJoin]") && $0.contains("hidden") })
        var entries = Self.sanctioned
        let key = Lint.CommandKey(path: Self.path, command: "finalClose")
        entries[key] = Lint.CommandTasks(tasks: [], why: " ")
        #expect(Self.check(sanctioned: entries).contains { $0.contains(Self.path) && $0.contains("[finalClose]: missing command reason") })
        var launchers = Self.launchers
        let launcher = Lint.Launcher(path: Self.path, command: "startJoin", callee: "keeper.makeJoin")
        launchers[launcher] = ""
        #expect(Self.check(launchers: launchers) == ["\(launcher): missing launcher reason"])
    }

    @Test("The repository: every owed command's tasks and launchers are listed")
    func repository() throws {
        let files = try swiftFiles(under: linkWorkerLintRepositoryRoot, in: ["Sources"]).map { path in
            (path, try String(contentsOf: linkWorkerLintRepositoryRoot.appendingPathComponent(path), encoding: .utf8))
        }
        try #require(files.contains { $0.0 == LinkWorkerAwaitLint.adapterFlows })
        let findings = Lint.checkCommands(files)
        #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
    }
}
