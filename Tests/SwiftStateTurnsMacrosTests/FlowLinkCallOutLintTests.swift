// Tests/SwiftStateTurnsMacrosTests/FlowLinkCallOutLintTests.swift
//
// Rule 6 of Notes/design/handler-principles.md (#954 plan §7.5, the maintainer's #161): from the
// decision to its effects is one turn, and no flow link body makes an effectful port call. A call
// the commit needs is made by the host after the engine's entry returns, in the same step. The
// keeper's `callOut` traps at run time while the engine has the frame lent (`flowFrameLent`); this
// rule finds the same mistake on every path, by syntax: a `callOut` named inside a closure that is
// a flow link's body.
//
// A link body is a closure passed to `FlowDecision(validate:apply:)` (also spelled
// `FlowDecision<M>(…)`, or `.init(validate:apply:)` with both labels and no type name), or to a link factory (`.apply`, `.validate`, `.prepare`, `.gate`): an
// unlabeled closure argument, one under a body label (`validate`, `apply`, `prepare`, `body`),
// the trailing closure, or a further labeled trailing closure (`{ … } apply: { … }`). The refused
// calls are `callOut` and `flush`: flushing a copy of the frame's outputs inside a body runs its
// effects before the commit, the same window (Review r1 on #1260). Limits: a call made through a
// helper the body calls isn't followed (the run-time trap covers `callOut`), and a closure
// stored in a local first and passed by name isn't recognized as a body.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private let flowLinkLintRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

enum FlowLinkCallOutLint {
    /// The calls a link body must not make (rule 6).
    // A timeout link may owe its host work, never perform it in the decision or a later link.
    static let refused: Set<String> = [
        "callOut", "callOutReporting", "flush", "runOwed", "endFlip", "logFailedJoin",
        "discardHeldEvents", "discardDeferredInbound", "coreSend", "closeWithoutThrowing", "settle", "logAfterCommit",
    ]
    static let linkFactories: Set<String> = ["FlowDecision", "apply", "validate", "prepare", "gate"]
    static let bodyLabels: Set<String> = ["validate", "apply", "prepare", "body"]

    static func message(_ path: String, _ line: Int, _ name: String) -> String {
        "\(path):\(line): `\(name)` in a flow link body: rule 6 (handler-principles.md), no link body makes an effectful port call; the host makes the call after the entry, in the same step"
    }

    static func check(_ files: [(path: String, source: String)]) -> [String] {
        files.flatMap { file -> [String] in
            let tree = Parser.parse(source: file.source)
            let visitor = Visitor(path: file.path, converter: SourceLocationConverter(fileName: file.path, tree: tree))
            visitor.walk(tree)
            return visitor.findings
        }
    }

    private final class Visitor: SyntaxVisitor {
        let path: String
        let converter: SourceLocationConverter
        var findings: [String] = []
        /// How many link bodies enclose the current node.
        private var depth = 0
        private var bodies: Set<SyntaxIdentifier> = []

        init(path: String, converter: SourceLocationConverter) {
            self.path = path
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        private static func calleeName(_ call: FunctionCallExprSyntax) -> String? {
            var called = call.calledExpression
            // `FlowDecision<M>(…)`: the name under the generic arguments.
            if let specialized = called.as(GenericSpecializationExprSyntax.self) { called = specialized.expression }
            if let name = called.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
            if let member = called.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
            return nil
        }

        /// `.init(validate: …, apply: …)`: a link built with no type name before `.init`. Both labels are
        /// required (`apply` may be the trailing closure, or a labeled additional one), so an unrelated
        /// `.init(apply: …)` isn't taken for a link.
        private static func isContextualLinkInit(_ call: FunctionCallExprSyntax) -> Bool {
            guard let member = call.calledExpression.as(MemberAccessExprSyntax.self),
                  member.base == nil, member.declName.baseName.text == "init" else { return false }
            var labels = Set(call.arguments.compactMap { $0.label?.text })
            for extra in call.additionalTrailingClosures { labels.insert(extra.label.text) }
            // `.init(validate: { … }) { … }`: the trailing closure is `apply` when `validate` is stated.
            if call.trailingClosure != nil, labels.contains("validate") { labels.insert("apply") }
            // `.init { … } apply: { … }`: the first, unlabeled trailing closure is `validate` when `apply:` follows.
            if call.trailingClosure != nil, labels.contains("apply"), !labels.contains("validate") { labels.insert("validate") }
            return labels.contains("validate") && labels.contains("apply")
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            if let name = Self.calleeName(node) {
                if depth > 0, FlowLinkCallOutLint.refused.contains(name) {
                    findings.append(FlowLinkCallOutLint.message(path, node.startLocation(converter: converter).line, name))
                }
                if FlowLinkCallOutLint.linkFactories.contains(name) || Self.isContextualLinkInit(node) {
                    for argument in node.arguments {
                        guard let closure = argument.expression.as(ClosureExprSyntax.self) else { continue }
                        if let label = argument.label?.text, !FlowLinkCallOutLint.bodyLabels.contains(label) { continue }
                        bodies.insert(closure.id)
                    }
                    if let trailing = node.trailingClosure { bodies.insert(trailing.id) }
                    for extra in node.additionalTrailingClosures where FlowLinkCallOutLint.bodyLabels.contains(extra.label.text) {
                        bodies.insert(extra.closure.id)
                    }
                }
            }
            return .visitChildren
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            if bodies.contains(node.id) { depth += 1 }
            return .visitChildren
        }

        override func visitPost(_ node: ClosureExprSyntax) {
            if bodies.contains(node.id) { depth -= 1 }
        }
    }
}

@Suite("Flow link call-out lint (rule 6)")
struct FlowLinkCallOutLintTests {
    @Test("A callOut in a link body is a finding that names rule 6", arguments: [
        "let d = FlowDecision(validate: { m, frame, value in .accept(value) }, apply: { m, frame, value, plan in _ = m.callOut(b, &frame.side, &frame.outputs) { _, _ in 1 }; return value })",
        "let l: FlowLink<M> = .validate(\"x\", supersedes: nil, acquires: nil, decision: FlowDecision(validate: { m, _, v in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return .accept(v) }, apply: { _, _, v, _ in v }))",
        "let l: FlowLink<M> = .gate(\"g\", maxRuns: 1, resolves: nil, timeout: nil) { m, value, wake in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return .open(value) }",
        // Review r1 on #1260: the spellings the first version missed.
        "let f = flow.validate(\"intake\") { m, call in .accept(call) } apply: { m, call, plan in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return call }",
        "let d = FlowDecision<M>(validate: { m, _, v in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return .accept(v) }, apply: { _, _, v, _ in v })",
        "let l: FlowLink<M> = .gate(\"g\", 1, { m, frame, value, wake in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return .open(value) })",
        "let l: FlowLink<M> = .apply(\"a\") { _, frame, v in var copy = frame.outputs; side.flush(&copy); return v }",
        // A link built with a contextual `.init` (no type name before it) and both labels (#1260 nit).
        "let d: FlowDecision<M> = .init(validate: { m, _, v in .accept(v) }, apply: { _, frame, v, _ in var copy = frame.outputs; side.flush(&copy); return v })",
        "let d: FlowDecision<M> = .init(validate: { m, _, v in .accept(v) }, apply: { m, _, v, _ in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v })",
        // The apply closure as the trailing closure, or as a labeled additional one (#1264 nit).
        "let d: FlowDecision<M> = .init(validate: { m, _, v in .accept(v) }) { _, frame, v, _ in var copy = frame.outputs; side.flush(&copy); return v }",
        "let d: FlowDecision<M> = .init(validate: { m, _, v in .accept(v) }) { _, frame, v, _ in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v }",
        // `validate` as the first, unlabeled trailing closure and `apply:` a labeled additional one (#1264 r2).
        "let d: FlowDecision<M> = .init { m, _, v in .accept(v) } apply: { m, _, v, _ in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v }",
        "let d: FlowDecision<M> = .init { m, _, v in .accept(v) } apply: { _, frame, v, _ in var copy = frame.outputs; side.flush(&copy); return v }",
    ])
    func findsCallOutInALinkBody(_ source: String) {
        let findings = FlowLinkCallOutLint.check([("Sources/X.swift", source)])
        #expect(findings.count == 1, "\(findings)")
        #expect(findings.first?.contains("rule 6") == true)
    }

    @Test("A post-commit link cannot call the timeout ports", arguments: [
        "endFlip", "runOwed", "logFailedJoin", "discardHeldEvents", "discardDeferredInbound",
        "coreSend", "closeWithoutThrowing", "settle", "logAfterCommit",
    ])
    func timeoutPort(_ name: String) {
        let source = #"""
        flow.validate("run", yields: Item.self, commits: .cancelContract) { _, _ in .accept(()) }
            apply: { _, item, _ in FlowOwing(item, owes: []) }
            .apply("later") { host, item in host.\#(name)(item) }
        """#
        #expect(FlowLinkCallOutLint.check([("Sources/X.swift", source)]).count == 1)
    }

    @Test("A callOut outside a link body, and a link body without one, are not findings", arguments: [
        "func drain(_ m: inout M) { _ = m.callOut(b, &s, &o) { _, _ in 1 } }",
        "let d = FlowDecision(validate: { _, _, v in .accept(v) }, apply: { _, frame, v, _ in frame.outputs.stage {}; return v })",
        "withFlowFrame(b, store) { m, frame in m.flowResume(id, &frame, &turn) }; _ = m.callOut(b, &s, &o) { _, _ in 1 }",
        // A contextual `.init` without both labels is not a link.
        "let x: Thing = .init(apply: { _, frame, v in var copy = frame.outputs; side.flush(&copy); return v })",
        "let x: Thing = .init(validate: { m, _, v in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v }, other: 1)",
        "let x: Thing = .init(validate: { m, _, v in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v })",
        "let x: Thing = .init(other: 1) { _, frame, v in var copy = frame.outputs; side.flush(&copy); return v }",
        "let x: Thing = .init { m, _, v in _ = m.callOut(b, &s, &o) { _, _ in 1 }; return v } other: { _, frame, v in var copy = frame.outputs; side.flush(&copy); return v }",
    ])
    func ignoresOtherCalls(_ source: String) {
        #expect(FlowLinkCallOutLint.check([("Sources/X.swift", source)]).isEmpty)
    }

    @Test("The repository: no flow link body calls callOut")
    func repository() throws {
        let files = try swiftFiles(under: flowLinkLintRepositoryRoot, in: ["Sources"]).map { path in
            (path, try String(contentsOf: flowLinkLintRepositoryRoot.appendingPathComponent(path), encoding: .utf8))
        }
        // A path change that finds nothing would pass vacuously.
        try #require(files.contains { $0.0 == "Sources/SwiftStateTree/Runtime/KeeperFlows.swift" })
        let findings = FlowLinkCallOutLint.check(files)
        #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
    }
}
