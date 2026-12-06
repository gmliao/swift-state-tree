// A throwaway codemod for #1097 step 2 (plan §11): rewrites each labelled call of HandleAction,
// HandleEvent, HandleServerInput, OnInitialize and OnFinalize into the chain spelling, keeping
// every closure's parameter list and body:
//
//   E(X.self, resolvers: p, validate: v, apply: a)  ->  E(X.self).prepare { p } validate: { v } apply: { a }
//   E(X.self, resolvers: p) { b }                   ->  E(X.self).prepare { p } apply: { b }
//   E(X.self, validate: v, apply: a)                ->  E(X.self).validate { v } apply: { a }
//
// `onResolverFailure:` moves to the start (OnInitialize). The shorthands are untouched, so a
// re-run is a no-op. A call whose stages aren't closure literals is listed, not edited. The
// validate bodies (`throw e` -> `return .refuse(e)`) are rewritten by hand afterwards.
//
// Run: swift run -c release --package-path Tools/Codemods/Chain ChainCodemod Sources Tests Examples

import Foundation
import SwiftParser
import SwiftSyntax

let entries: Set<String> = ["HandleAction", "HandleEvent", "HandleServerInput", "OnInitialize", "OnFinalize"]
let stageLabels: Set<String> = ["resolvers", "validate", "apply"]

final class Rewriter: SyntaxRewriter {
    let path: String
    let converter: SourceLocationConverter
    var rewritten = 0
    var listed: [String] = []

    init(path: String, tree: SourceFileSyntax) {
        self.path = path
        self.converter = SourceLocationConverter(fileName: path, tree: tree)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> ExprSyntax {
        let visited = super.visit(node)
        guard let call = visited.as(FunctionCallExprSyntax.self),
              let callee = call.calledExpression.as(DeclReferenceExprSyntax.self),
              entries.contains(callee.baseName.text) else { return visited }
        let labels = call.arguments.compactMap { $0.label?.text }
        guard labels.contains("resolvers") || labels.contains("validate") else { return visited }
        let line = node.startLocation(converter: converter).line

        // The start's arguments and the stages, in order.
        var startArgs: [String] = []
        var stages: [(label: String, expr: ExprSyntax)] = []
        for arg in call.arguments {
            let label = arg.label?.text
            if let label, stageLabels.contains(label) {
                stages.append((label, arg.expression))
            } else if label == nil, arg.expression.is(ClosureExprSyntax.self) {
                stages.append(("apply", arg.expression))
            } else {
                let text = arg.expression.trimmedDescription
                startArgs.append(label.map { "\($0): \(text)" } ?? text)
            }
        }
        if let trailing = call.trailingClosure {
            stages.append(("apply", ExprSyntax(trailing)))
        }
        for extra in call.additionalTrailingClosures {
            stages.append((extra.label.text, ExprSyntax(extra.closure)))
        }
        let order = stages.map(\.label)
        let expected: [[String]] = [["resolvers", "validate", "apply"], ["resolvers", "apply"], ["validate", "apply"]]
        guard expected.contains(order), stages.allSatisfy({ $0.expr.is(ClosureExprSyntax.self) }) else {
            listed.append("\(path):\(line): \(callee.baseName.text) with stages \(order): not rewritten")
            return visited
        }

        let base = indentation(ofLineContaining: node)
        var text = "\(callee.baseName.text)(\(startArgs.joined(separator: ", ")))"
        for (index, stage) in stages.enumerated() {
            let label = stage.label == "resolvers" ? "prepare" : stage.label
            let closure = reindent(stage.expr.trimmedDescription, closingAt: base)
            text += index == 0 ? ".\(label) \(closure)" : " \(label): \(closure)"
        }
        rewritten += 1
        guard var parsed = Parser.parse(source: text).statements.first?.item.as(ExprSyntax.self) else {
            listed.append("\(path):\(line): \(callee.baseName.text): the rewrite didn't parse")
            return visited
        }
        parsed.leadingTrivia = node.leadingTrivia
        parsed.trailingTrivia = node.trailingTrivia
        return parsed
    }

    /// The leading whitespace of the line the node starts on.
    func indentation(ofLineContaining node: some SyntaxProtocol) -> String {
        let source = node.root.description
        let offset = node.positionAfterSkippingLeadingTrivia.utf8Offset
        let utf8 = Array(source.utf8)
        var start = offset
        while start > 0, utf8[start - 1] != UInt8(ascii: "\n") { start -= 1 }
        var end = start
        while end < utf8.count, utf8[end] == UInt8(ascii: " ") || utf8[end] == UInt8(ascii: "\t") { end += 1 }
        return String(decoding: utf8[start..<end], as: UTF8.self)
    }

    /// Shifts a multi-line closure so its closing brace sits at `base`, its body lines by the same
    /// amount: the closures keep their shape when they move onto the start's line.
    func reindent(_ closure: String, closingAt base: String) -> String {
        var lines = closure.components(separatedBy: "\n")
        guard lines.count > 1, let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("}") else {
            return closure
        }
        let current = last.prefix { $0 == " " }.count
        let delta = base.count - current
        guard delta != 0 else { return closure }
        for i in 1..<lines.count where !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
            let lead = lines[i].prefix { $0 == " " }.count
            let newLead = max(0, lead + delta)
            lines[i] = String(repeating: " ", count: newLead) + lines[i].dropFirst(lead)
        }
        return lines.joined(separator: "\n")
    }
}

var total = 0
var listed: [String] = []
let roots = CommandLine.arguments.dropFirst()
for root in roots {
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { continue }
    for case let relative as String in enumerator where relative.hasSuffix(".swift") && !relative.contains(".build/") {
        let path = "\(root)/\(relative)"
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        guard entries.contains(where: { source.contains("\($0)(") }) else { continue }
        let tree = Parser.parse(source: source)
        let rewriter = Rewriter(path: path, tree: tree)
        let result = rewriter.rewrite(tree)
        listed += rewriter.listed
        if rewriter.rewritten > 0 {
            try result.description.write(toFile: path, atomically: true, encoding: .utf8)
            print("\(path): \(rewriter.rewritten) call(s) rewritten")
            total += rewriter.rewritten
        }
    }
}
for line in listed { print("listed: \(line)") }
print("ChainCodemod: \(total) call(s) rewritten, \(listed.count) listed")
