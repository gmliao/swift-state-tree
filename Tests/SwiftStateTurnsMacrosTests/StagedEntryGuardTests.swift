// Tests/SwiftStateTurnsMacrosTests/StagedEntryGuardTests.swift
//
// The compiler guard of #1097 plan §4.2: `TypedEntry`'s stored stages are `private`, so only
// StagedEntry.swift can call a stored validate, and it does so only inside `validateApply`,
// right before apply. Validate and apply then run back to back in one segment: the framework
// never awaits between them. This test fails if a stage is widened (to internal or package),
// which would let any file in the module call `validate` and await before `apply`.

import Foundation
import SwiftParser
import SwiftSyntax
import Testing

private let stagedEntryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The stored stages of `TypedEntry`, by name, with whether each is declared `private`.
func typedEntryStageAccess(in source: String) -> [String: Bool] {
    let file = Parser.parse(source: source)
    var result: [String: Bool] = [:]
    for statement in file.statements {
        guard let decl = statement.item.as(StructDeclSyntax.self), decl.name.text == "TypedEntry" else { continue }
        for member in decl.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            let isPrivate = variable.modifiers.contains { $0.name.tokenKind == .keyword(.private) }
            for binding in variable.bindings {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                result[name] = isPrivate
            }
        }
    }
    return result
}

/// Count direct calls by spelling, including calls nested in closures. SwiftSyntax cannot
/// resolve aliases or distinguish a shadowing local from the stored stage.
private final class StageCalls: SyntaxVisitor {
    var calls: [String] = []

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let callee = node.calledExpression
        let name = callee.as(DeclReferenceExprSyntax.self)?.baseName.text
            ?? callee.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        guard let name, name == "validate" || name == "apply" else { return .visitChildren }

        var parent = node.parent
        while let current = parent {
            if let function = current.as(FunctionDeclSyntax.self) {
                calls.append("\(function.name.text).\(name)")
                return .visitChildren
            }
            parent = current.parent
        }
        calls.append("<outside function>.\(name)")
        return .visitChildren
    }
}

/// Walk the whole file so every conditional compilation clause contributes its declarations.
private final class TypedEntryDeclarations: SyntaxVisitor {
    let stages = StageCalls(viewMode: .sourceAccurate)

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        guard node.name.text == "TypedEntry" else { return .visitChildren }
        stages.walk(node.memberBlock)
        return .skipChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let type = node.extendedType
        let name = type.as(IdentifierTypeSyntax.self)?.name.text ?? type.as(MemberTypeSyntax.self)?.name.text
        guard name == "TypedEntry" else { return .visitChildren }
        stages.walk(node.memberBlock)
        return .skipChildren
    }
}

private func typedEntryStageCalls(in source: String) -> [String] {
    let reader = TypedEntryDeclarations(viewMode: .sourceAccurate)
    reader.walk(Parser.parse(source: source))
    return reader.stages.calls
}

@Suite("StagedEntryGuard: TypedEntry's private stages and their callers (#1097 §4.2)")
struct StagedEntryGuardTests {
    static let stages = ["prepareStage", "outputs", "validate", "apply", "respond"]

    @Test("Only validateApply calls the stored validate and apply stages, once each")
    func onlyValidateApplyCallsStages() throws {
        let path = stagedEntryRoot.appendingPathComponent("Sources/SwiftStateTree/Land/StagedEntry.swift")
        let calls = typedEntryStageCalls(in: try String(contentsOf: path, encoding: .utf8))
        #expect(calls == ["validateApply.validate", "validateApply.apply"])
    }

    @Test("The census finds bare and qualified calls in TypedEntry and its extensions")
    func stageCallFixture() {
        let calls = typedEntryStageCalls(in: """
        struct TypedEntry<S> {
            func validateApply() { run { validate(); respond(self.apply()) } }
            func extra() { self.validate() }
        }
        extension TypedEntry where S == Int {
            func bypass() { apply() }
        }
        #if DEBUG
        extension TypedEntry { func debugOnly() { validate() } }
        #endif
        extension SwiftStateTree.TypedEntry { func qualified() { apply() } }
        struct Other { func check() { validate() } }
        """)
        #expect(calls == [
            "validateApply.validate", "validateApply.apply", "extra.validate", "bypass.apply",
            "debugOnly.validate", "qualified.apply",
        ])
    }

    @Test("Every stored stage of TypedEntry is private")
    func stagesArePrivate() throws {
        let path = stagedEntryRoot.appendingPathComponent("Sources/SwiftStateTree/Land/StagedEntry.swift")
        let access = typedEntryStageAccess(in: try String(contentsOf: path, encoding: .utf8))
        for stage in Self.stages {
            #expect(access[stage] == true, "TypedEntry.\(stage) must be a private stored property (found: \(String(describing: access[stage])))")
        }
    }

    @Test("The reader flags a widened stage")
    func readerFlagsAWidenedStage() {
        let access = typedEntryStageAccess(in: """
        struct TypedEntry<S, I> {
            private let validate: Int
            let apply: Int
            package let respond: Int
        }
        """)
        #expect(access["validate"] == true)
        #expect(access["apply"] == false)
        #expect(access["respond"] == false)
        #expect(access["outputs"] == nil)
    }
}
