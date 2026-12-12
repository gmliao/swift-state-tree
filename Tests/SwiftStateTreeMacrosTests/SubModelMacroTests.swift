// Tests/SwiftStateTreeMacrosTests/SubModelMacroTests.swift
//
// `@SubModel` (#1382): the `KeeperSubModel` conformance when the compiler asks for it, and a
// refusal of a type without `@PlainData`, of a non-struct, and of every stored property another
// file could write.

import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
import SwiftStateTreeMacros

/// Expands `@SubModel` alone (`@PlainData` is left as written); `conforming`: the compiler asks
/// for `KeeperSubModel`, as it does for a type that doesn't conform yet.
private func expand(_ source: String, conforming: Bool = true) -> (text: String, messages: [String]) {
    let file = Parser.parse(source: source)
    let context = BasicMacroExpansionContext(
        sourceFiles: [file: .init(moduleName: "TestModule", fullFilePath: "test.swift")]
    )
    let spec = conforming
        ? MacroSpec(type: SubModelMacro.self, conformances: [TypeSyntax("KeeperSubModel")])
        : MacroSpec(type: SubModelMacro.self)
    let expanded = file.expand(
        macroSpecs: ["SubModel": spec],
        contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
        indentationWidth: .spaces(4)
    )
    let text = expanded.description.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    return (text, context.diagnostics.map(\.message))
}

@Suite("@SubModel: the conformance, and the refusals (#1382)")
struct SubModelMacroTests {
    @Test("let, private var and private(set) var pass; the extension declares the conformance")
    func conformance() {
        let (text, messages) = expand("""
            @PlainData @SubModel
            struct Membership {
                let id: Int
                private var hidden: Int = 0
                private(set) var count: Int = 0
                public private(set) var shown: Int = 0
                var computed: Int { count + 1 }
                static var shared = 0
                mutating func bump() { count += 1 }
            }
            """)
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("extension Membership: KeeperSubModel {"), "\(text)")
    }

    @Test("a type that already conforms gets no extension")
    func alreadyConforming() {
        let (text, messages) = expand("""
            @PlainData @SubModel
            struct Membership: KeeperSubModel { let id: Int }
            """, conforming: false)
        #expect(messages.isEmpty, "\(messages)")
        #expect(!text.contains("extension Membership"), "\(text)")
    }

    @Test("@SwiftStateTurns.PlainData counts as @PlainData")
    func qualifiedPlainData() {
        let (_, messages) = expand("""
            @SwiftStateTurns.PlainData @SubModel
            struct Membership { let id: Int }
            """)
        #expect(messages.isEmpty, "\(messages)")
    }

    @Test("without @PlainData: refused, no conformance")
    func missingPlainData() {
        let (text, messages) = expand("""
            @SubModel
            struct Membership { let id: Int }
            """)
        #expect(messages.count == 1)
        #expect(messages.first?.contains("@SubModel needs @PlainData") == true, "\(messages)")
        #expect(!text.contains("KeeperSubModel"), "\(text)")
    }

    @Test("a class or an enum: refused")
    func notAStruct() {
        #expect(expand("@PlainData @SubModel final class Membership { let id = 0 }").messages.first?.contains("applies to a struct") == true)
        #expect(expand("@PlainData @SubModel enum Membership { case a }").messages.first?.contains("applies to a struct") == true)
    }

    @Test("a member block under #if is refused, even with a private(set) property in it")
    func conditionalMembersRefused() {
        let (text, messages) = expand("""
            @PlainData @SubModel
            struct Membership {
                private(set) var a: Int = 0
                #if DEBUG
                var b: Int = 0
                #endif
            }
            """)
        #expect(messages.count == 1, "\(messages)")
        #expect(messages.first?.contains("no `#if`") == true, "\(messages)")
        #expect(!text.contains("KeeperSubModel"), "\(text)")
    }

    @Test("a writable stored property is refused by name: var, internal var, fileprivate(set), observers")
    func writableRefused() {
        let (text, messages) = expand("""
            @PlainData @SubModel
            struct Membership {
                var a: Int = 0
                internal var b: Int = 0
                fileprivate(set) var c: Int = 0
                fileprivate var d: Int = 0
                var e: Int = 0 { didSet { } }
                private(set) var ok: Int = 0
            }
            """)
        #expect(messages.count == 5, "\(messages)")
        for name in ["'a'", "'b'", "'c'", "'d'", "'e'"] {
            #expect(messages.contains { $0.contains(name) }, "no refusal names \(name): \(messages)")
        }
        #expect(!text.contains("KeeperSubModel"), "a refused type got its conformance: \(text)")
    }
}
