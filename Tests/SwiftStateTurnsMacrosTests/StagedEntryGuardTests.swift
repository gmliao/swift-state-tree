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

@Suite("StagedEntryGuard: TypedEntry's stored stages stay private (#1097 §4.2)")
struct StagedEntryGuardTests {
    static let stages = ["prepareStage", "outputs", "validate", "apply", "respond"]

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
