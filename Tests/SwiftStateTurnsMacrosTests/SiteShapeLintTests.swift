// Tests/SwiftStateTurnsMacrosTests/SiteShapeLintTests.swift
//
// #1715 M2b: one core entry per synchronous host segment. Every top-level entry takes the core's
// mailbox before it steps (`Notes/design/engine-contracts.md` T1), so when one synchronous segment
// of an adapter function makes two entries, mail can step between them against a site the first
// entry half-wrote (#1715 R2: PR 1's `detach`, `sendFinalFrameAndClose`, N10). The shape that
// avoids it is one query first, then host work. This lint counts, per adapter function, the most
// core entries one path through one synchronous segment makes, following one hop into the
// adapter's own callees (N10's second entry sat in a callee, as #1700 G3's lint follows one hop).
// Functions above one are pinned with their count, which only goes down.
//
// What it reads, lexically (no type resolution):
// - A segment ends at every `await`: an entry the await covers starts the next segment.
// - Branches (`if`, `switch`, `guard`'s else) are counted per path; the larger path counts.
// - A `Task { }` or `Task.detached { }` body is its own unit (a Task nested in one isn't read). Every other closure is read in
//   place, as if it ran where it is written (a `withLock`, a `map`); a closure stored for later
//   is over-counted, and its pin says so.
// - One hop: a call by bare name or `self.` to another adapter function adds that function's own
//   count (its own body only, not its callees').

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

enum SiteShapeLint {
    /// The adapter's core-entry calls, by the called member's name. Each begins an entry
    /// (`TurnActor.query`, `checkedQuery`, `checkedSend`, `receiveAndQuery`, `sendAndWait`) or
    /// wraps one (`coreSend`, `lagQuery`; `sessionsQuery` and `modelQuery` from B3-1c PR 1).
    static let entryNames: Set<String> = [
        "query", "checkedQuery", "checkedSend", "receiveAndQuery", "sendAndWait",
        "coreSend", "lagQuery", "sessionsQuery", "modelQuery",
    ]

    /// The type whose functions are counted, and the files it is declared in.
    static let typeName = "TransportAdapter"
    static let directory = "Sources/SwiftStateTreeTransport"

    /// The pinned functions: the most entries one path through one segment makes, above one.
    /// Lower a count, or remove a row, when a site goes to one entry; never raise one or add a
    /// row (#1715 M2b): give the site one query first instead.
    /// Taken at main `616e75fda`; the line comments are where each function was then.
    static let pinned: [String: Int] = [
        "_onMessageImpl": 2, // TransportAdapter.swift:3881
        "admitJoining": 2, // TransportAdapter.swift:2006
        "applySyncLag": 3, // TransportAdapter.swift:5206
        "applySyncLagTick": 2, // TransportAdapter.swift:5104
        "commitSyncPhase": 2, // TransportAdapter.swift:5843
        "commitSyncPhaseAfterCheck": 4, // TransportAdapter.swift:5909
        "cycleSyncLagTimerForBenchmark": 2, // TransportAdapter.swift:1046
        "disconnectDetach": 2, // TransportAdapter.swift:1659
        "endServerClosedSession": 3, // TransportAdapter.swift:2497
        "endSessionOwnState": 3, // TransportAdapter.swift:1614
        "endSessionTicketsForTeardown": 3, // TransportAdapter.swift:1954
        "endSupersededSession": 2, // TransportAdapter.swift:2391
        "joinEndUndoClosed": 2, // TransportAdapter.swift:3829
        "lagWakeAfterStopForTesting": 3, // TransportAdapter.swift:5176
        "onLandDestroyed": 4, // TransportAdapter+LandKeeperTransport.swift:131
        "queueBehindDrain": 2, // TransportAdapter.swift:3931
        "retireSessions": 2, // TransportAdapter.swift:2454
        "runSyncLagTimerPass": 2, // TransportAdapter.swift:5072
        "startSyncLagTracking": 2, // TransportAdapter.swift:4918
        "syncLagTimerPass": 2, // TransportAdapter.swift:5089
    ]

    /// Reads every function of `typeName` in `files`, then counts each with one hop.
    static func counts(_ files: [(path: String, source: String)]) -> [String: (count: Int, location: String)] {
        let collector = Collector()
        for file in files { collector.scan(file.source, path: file.path) }
        // A function name may be overloaded: a hop takes the largest own count of that name.
        var own: [String: Int] = [:]
        for body in collector.bodies {
            own[body.name] = max(own[body.name] ?? 0, Counter.count(body.body, hops: [:], selfName: body.name))
        }
        var result: [String: (count: Int, location: String)] = [:]
        for body in collector.bodies where !entryNames.contains(body.name) {
            let count = Counter.count(body.body, hops: own, selfName: body.name)
            let key = body.unit
            if count > (result[key]?.count ?? 0) { result[key] = (count, body.location) }
        }
        return result
    }

    /// Collects the bodies of `typeName`'s functions (in the type or its extensions) and their
    /// `Task` bodies, each as a unit.
    final class Collector: SyntaxVisitor {
        struct Body {
            let name: String
            let unit: String
            let location: String
            let body: Syntax
        }
        var bodies: [Body] = []
        private var path = ""
        private var converter: SourceLocationConverter?

        init() { super.init(viewMode: .sourceAccurate) }

        func scan(_ source: String, path: String) {
            self.path = path
            let tree = Parser.parse(source: source)
            converter = SourceLocationConverter(fileName: path, tree: tree)
            walk(tree)
        }

        private func line(_ node: some SyntaxProtocol) -> Int { node.startLocation(converter: converter!).line }

        private func inType(_ node: some SyntaxProtocol) -> Bool {
            var parent = node.parent
            while let next = parent {
                if let type = next.as(ExtensionDeclSyntax.self)?.extendedType {
                    return type.trimmedDescription == SiteShapeLint.typeName
                }
                if let actor = next.as(ActorDeclSyntax.self) { return actor.name.text == SiteShapeLint.typeName }
                if next.is(ClassDeclSyntax.self) || next.is(StructDeclSyntax.self) || next.is(EnumDeclSyntax.self) {
                    return false
                }
                parent = next.parent
            }
            return false
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            guard let body = node.body, inType(node) else { return .skipChildren }
            let name = node.name.text
            bodies.append(Body(name: name, unit: name, location: "\(path):\(line(node))", body: Syntax(body)))
            for task in TaskBodies.of(Syntax(body)) {
                bodies.append(Body(name: "\(name)/Task", unit: "\(name)/Task@\(line(task) - line(node))",
                                   location: "\(path):\(line(task))", body: Syntax(task)))
            }
            return .skipChildren
        }
    }

    /// The `Task { }` and `Task.detached { }` closures inside a body, outermost only.
    final class TaskBodies: SyntaxVisitor {
        var found: [ClosureExprSyntax] = []
        static func of(_ node: Syntax) -> [ClosureExprSyntax] {
            let visitor = TaskBodies(viewMode: .sourceAccurate)
            visitor.walk(node)
            return visitor.found
        }
        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard let closure = SiteShapeLint.taskClosure(node) else { return .visitChildren }
            found.append(closure)
            return .skipChildren
        }
    }

    /// The closure of a `Task { }`, `Task(...) { }` or `Task.detached { }` call, or nil.
    static func taskClosure(_ call: FunctionCallExprSyntax) -> ClosureExprSyntax? {
        let called = call.calledExpression.trimmedDescription
        guard called == "Task" || called == "Task.detached" || called.hasPrefix("Task<") else { return nil }
        if let trailing = call.trailingClosure { return trailing }
        return call.arguments.last?.expression.as(ClosureExprSyntax.self)
    }

    /// The member or function name a call names: `a.b.c(` → `c`, `f(` → `f`.
    static func calledName(_ call: FunctionCallExprSyntax) -> String? {
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
        if let reference = call.calledExpression.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
        return nil
    }

    /// A call to a function of the same type: by bare name, or through `self.`.
    static func hopName(_ call: FunctionCallExprSyntax) -> String? {
        if let reference = call.calledExpression.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self),
           member.base?.trimmedDescription == "self" {
            return member.declName.baseName.text
        }
        return nil
    }

    /// Counts the most entries one path through one synchronous segment makes.
    struct Counter {
        let hops: [String: Int]
        let selfName: String
        /// The entries in the current segment on the current path.
        var current = 0
        /// The most `current` reached.
        var peak = 0

        static func count(_ node: Syntax, hops: [String: Int], selfName: String) -> Int {
            var counter = Counter(hops: hops, selfName: selfName)
            counter.walk(node)
            return counter.peak
        }

        private mutating func add(_ entries: Int) {
            current += entries
            peak = max(peak, current)
        }

        /// Runs each branch from the same start; afterwards the path with the most entries
        /// continues.
        private mutating func branches(_ nodes: [Syntax]) {
            let start = current
            var after = start
            for node in nodes {
                current = start
                walk(node)
                after = max(after, current)
            }
            current = after
        }

        mutating func walk(_ node: Syntax) {
            if let call = node.as(FunctionCallExprSyntax.self) {
                // A Task body is its own unit.
                if SiteShapeLint.taskClosure(call) != nil { return }
                // Arguments are evaluated before the call.
                walk(Syntax(call.calledExpression))
                for argument in call.arguments { walk(Syntax(argument)) }
                if let trailing = call.trailingClosure { walk(Syntax(trailing)) }
                for extra in call.additionalTrailingClosures { walk(Syntax(extra)) }
                if let name = SiteShapeLint.calledName(call), SiteShapeLint.entryNames.contains(name) {
                    add(1)
                } else if let name = SiteShapeLint.hopName(call), name != selfName, let own = hops[name], own > 0 {
                    add(own)
                }
                return
            }
            if let awaited = node.as(AwaitExprSyntax.self) {
                // The awaited expression's operands run before the suspension; what it calls
                // runs after it, in a new segment. Read lexically: the segment ends here.
                current = 0
                walk(Syntax(awaited.expression))
                return
            }
            if let forIn = node.as(ForStmtSyntax.self), forIn.awaitKeyword != nil {
                current = 0
            }
            if let ifExpr = node.as(IfExprSyntax.self) {
                for condition in ifExpr.conditions { walk(Syntax(condition)) }
                // With no else, the path that skips the body is `branches`' start.
                var paths = [Syntax(ifExpr.body)]
                if let elseBody = ifExpr.elseBody { paths.append(Syntax(elseBody)) }
                branches(paths)
                return
            }
            if let switchExpr = node.as(SwitchExprSyntax.self) {
                walk(Syntax(switchExpr.subject))
                branches(switchExpr.cases.map { Syntax($0) })
                return
            }
            if let guardStmt = node.as(GuardStmtSyntax.self) {
                for condition in guardStmt.conditions { walk(Syntax(condition)) }
                // The else body leaves the scope: count it as its own path, then go on from the
                // conditions.
                let start = current
                walk(Syntax(guardStmt.body))
                current = start
                return
            }
            // A nested function or type declares, it doesn't run here.
            if node.is(FunctionDeclSyntax.self) || node.is(StructDeclSyntax.self) || node.is(ClassDeclSyntax.self)
                || node.is(EnumDeclSyntax.self) || node.is(ActorDeclSyntax.self) {
                return
            }
            for child in node.children(viewMode: .sourceAccurate) { walk(child) }
        }
    }

    static func repositoryCounts(root: URL) throws -> [String: (count: Int, location: String)] {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(directory).path)
        let files = try names.filter { $0.hasPrefix(typeName) && $0.hasSuffix(".swift") }.sorted().map { name in
            let path = directory + "/" + name
            return (path: path, source: try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8))
        }
        return counts(files)
    }
}

@Suite("One core entry per synchronous host segment (#1715 M2b)")
struct SiteShapeLintTests {
    private func count(_ source: String) -> [String: Int] {
        SiteShapeLint.counts([(path: "TransportAdapter.swift", source: source)]).mapValues(\.count)
    }

    @Test("Two entries in one segment count two; an await between them starts a new segment")
    func segments() {
        let counts = count("""
        actor TransportAdapter {
            func two() { _ = lagQuery("a", .x); _ = coreSend("b", .y) }
            func split() async { _ = lagQuery("a", .x); await other(); _ = coreSend("b", .y) }
            func awaitedEntry() async { _ = lagQuery("a", .x); _ = await turnActor.sendAndWait(.y) }
            // _ = lagQuery("comment", .x); _ = lagQuery("comment", .x)
            func one() { _ = lagQuery("a", .x) }
        }
        """)
        #expect(counts["two"] == 2)
        #expect(counts["split"] == 1)
        #expect(counts["awaitedEntry"] == 1, "the awaited entry runs after the suspension")
        #expect(counts["one"] == 1)
    }

    @Test("Branches count per path; a guard's else is its own path")
    func branches() {
        let counts = count("""
        actor TransportAdapter {
            func either(_ b: Bool) { if b { _ = coreSend("a", .x) } else { _ = coreSend("b", .y) } }
            func sw(_ v: Int) { switch v { case 0: _ = coreSend("a", .x) default: _ = lagQuery("b", .y) } }
            func guarded(_ b: Bool) { guard b else { _ = coreSend("a", .x); return }; _ = lagQuery("b", .y) }
            func after(_ b: Bool) { if b { _ = coreSend("a", .x) }; _ = lagQuery("b", .y) }
        }
        """)
        #expect(counts["either"] == 1)
        #expect(counts["sw"] == 1)
        #expect(counts["guarded"] == 1)
        #expect(counts["after"] == 2)
    }

    @Test("A Task body is its own unit; another closure is read in place")
    func closures() {
        let counts = count("""
        actor TransportAdapter {
            func spawns() { _ = lagQuery("a", .x); Task { _ = coreSend("b", .y); _ = coreSend("c", .z) } }
            func locked() { _ = lagQuery("a", .x); state.withLock { _ in _ = coreSend("b", .y) } }
        }
        """)
        #expect(counts["spawns"] == 1)
        #expect(counts["spawns/Task@0"] == 2, "keyed by its line offset in the function")
        #expect(counts["locked"] == 2)
    }

    @Test("One hop into the same type's callee; not two, and not another type's")
    func oneHop() {
        let counts = count("""
        actor TransportAdapter {
            func outer() { _ = lagQuery("a", .x); inner() }
            func inner() { _ = coreSend("b", .y) }
            func twoHops() { _ = lagQuery("a", .x); middle() }
            func middle() { inner() }
            func viaSelf() { _ = lagQuery("a", .x); self.inner() }
            func viaOther() { _ = lagQuery("a", .x); router.inner() }
        }
        struct Other { func inner() { _ = coreSend("b", .y); _ = coreSend("c", .z) } }
        """)
        #expect(counts["outer"] == 2)
        #expect(counts["twoHops"] == 1, "middle's own body makes no entry")
        #expect(counts["viaSelf"] == 2)
        #expect(counts["viaOther"] == 1)
        #expect(counts["Other.inner"] == nil)
    }

    @Test("The repository: no adapter function adds a second entry to a segment (#1715 M2b)")
    func repository() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let counts = try SiteShapeLint.repositoryCounts(root: root)
        // A path change that finds nothing would pass vacuously.
        try #require(counts.values.contains { $0.count == 1 }, "no adapter core entry found: the scan's root moved")
        let found = counts.filter { $0.value.count > 1 }
        let pinned = SiteShapeLint.pinned
        #expect(found.mapValues(\.count) == pinned, """
            adapter functions with more than one core entry in one synchronous segment changed: \
            \(found.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value.count) (\($0.value.location))" }) \
            vs pinned \(pinned.sorted { $0.key < $1.key }). \
            Mail can step between two entries of one segment (#1715 R2): take one query first, then do host work. \
            A site that went down: lower or remove its pin.
            """)
    }
}
