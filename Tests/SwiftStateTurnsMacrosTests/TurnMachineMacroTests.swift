// Tests/SwiftStateTurnsMacrosTests/TurnMachineMacroTests.swift
//
// `@TurnMachine` (#954 step 2, plan §5.2) writes a machine's conformance and its witness, and
// refuses a generic machine, a machine in a generic context and a reference type. These read the
// expanded source and each diagnostic.

import Foundation
import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
import SwiftStateTurnsMacros
import PlainDataMacroSupport

private func squashed(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// The expansion squashed to single spaces, and the diagnostics' messages. `missing`: the
/// conformances the compiler would report as not yet declared (none when the type declares
/// `TurnMachine` itself).
private func expand(_ source: String, missing: [String] = ["TurnMachine"]) -> (text: String, messages: [String]) {
    let sourceFile = Parser.parse(source: source)
    let context = BasicMacroExpansionContext(
        sourceFiles: [sourceFile: .init(moduleName: "TestModule", fullFilePath: "test.swift")]
    )
    let spec = MacroSpec(type: TurnMachineMacro.self, conformances: missing.map { TypeSyntax(stringLiteral: $0) })
    let expanded = sourceFile.expand(
        macroSpecs: ["TurnMachine": spec],
        contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
        indentationWidth: .spaces(4)
    )
    return (squashed(expanded.description), context.diagnostics.map(\.message))
}

private let witness = "static func _turnMachineCheck() { }"

/// `source` expanded with both `@PlainData` and `@TurnMachine`, as a real compile does: each
/// macro sees the other's attribute on the type.
private func expandWithPlainData(_ source: String) -> (text: String, messages: [String]) {
    let sourceFile = Parser.parse(source: source)
    let context = BasicMacroExpansionContext(
        sourceFiles: [sourceFile: .init(moduleName: "TestModule", fullFilePath: "test.swift")]
    )
    let specs = [
        "PlainData": MacroSpec(type: PlainDataMacro.self, conformances: [TypeSyntax(stringLiteral: "PlainData")]),
        "TurnMachine": MacroSpec(type: TurnMachineMacro.self, conformances: [TypeSyntax(stringLiteral: "TurnMachine")]),
    ]
    let expanded = sourceFile.expand(
        macroSpecs: specs,
        contextGenerator: { BasicMacroExpansionContext(sharingWith: context, lexicalContext: $0.allMacroLexicalContexts()) },
        indentationWidth: .spaces(4)
    )
    return (squashed(expanded.description), context.diagnostics.map(\.message))
}

@Suite("@TurnMachine expansion")
struct TurnMachineMacroTests {
    @Test("A struct gets the conformance and the witness", arguments: ["struct", "enum"])
    func valueTypeConforms(kind: String) {
        let (text, messages) = expand("""
            @TurnMachine
            \(kind) Room {}
            """)
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("extension Room: SwiftStateTurns::TurnMachine {"), "\(text)")
        #expect(text.contains(witness), "\(text)")
    }

    @Test("The witness is as visible as the type")
    func witnessAccess() {
        let (text, messages) = expand("""
            @TurnMachine
            public struct Room {}
            """)
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("public \(witness)"), "\(text)")
    }

    @Test("A type that declares the conformance itself gets the witness and no extension conformance")
    func declaredConformanceIsNotRepeated() {
        let (text, messages) = expand("""
            @TurnMachine
            struct Room: TurnMachine {}
            """, missing: [])
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("extension Room { "), "\(text)")
        #expect(!text.contains("extension Room: SwiftStateTurns::TurnMachine"), "\(text)")
        #expect(text.contains(witness), "\(text)")
    }

    @Test("A generic machine is refused; the opt-out accepts it", arguments: [false, true])
    func genericMachine(optOut: Bool) {
        let attribute = optOut ? "@TurnMachine(instantiatedInModule: true)" : "@TurnMachine"
        let (text, messages) = expand("""
            \(attribute)
            struct OrderModel<Key: Hashable & Sendable> {}
            """)
        if optOut {
            #expect(messages.isEmpty, "\(messages)")
            #expect(text.contains("extension OrderModel: SwiftStateTurns::TurnMachine {"), "\(text)")
        } else {
            #expect(messages == [TurnMachineDiagnostic.generic.message])
            #expect(!text.contains("extension"), "\(text)")
        }
    }

    @Test("instantiatedInModule: false refuses as the plain attribute does")
    func explicitFalse() {
        let (_, messages) = expand("""
            @TurnMachine(instantiatedInModule: false)
            struct OrderModel<Key> {}
            """)
        #expect(messages == [TurnMachineDiagnostic.generic.message])
    }

    @Test("A machine nested in a generic type or function is refused; the opt-out accepts it", arguments: [false, true])
    func genericContext(optOut: Bool) {
        let attribute = optOut ? "@TurnMachine(instantiatedInModule: true)" : "@TurnMachine"
        let (inType, inTypeMessages) = expand("""
            struct Outer<T> {
                \(attribute)
                struct Room {}
            }
            """)
        let (_, inFunctionMessages) = expand("""
            func make<T>(_ value: T) {
                \(attribute)
                struct Room {}
            }
            """)
        if optOut {
            #expect(inTypeMessages.isEmpty && inFunctionMessages.isEmpty, "\(inTypeMessages) \(inFunctionMessages)")
            #expect(inType.contains("extension Outer.Room: SwiftStateTurns::TurnMachine {"), "\(inType)")
        } else {
            #expect(inTypeMessages == [TurnMachineDiagnostic.genericContext.message])
            #expect(inFunctionMessages == [TurnMachineDiagnostic.genericContext.message])
        }
    }

    @Test("A machine nested in a non-generic type is accepted")
    func nonGenericContext() {
        let (text, messages) = expand("""
            struct Outer {
                @TurnMachine
                struct Room {}
            }
            """)
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("extension Outer.Room: SwiftStateTurns::TurnMachine {"), "\(text)")
    }

    @Test("A machine declared in an extension is refused, since the extended type's generics are unseen; the opt-out accepts it", arguments: [false, true])
    func inExtension(optOut: Bool) {
        let attribute = optOut ? "@TurnMachine(instantiatedInModule: true)" : "@TurnMachine"
        let (_, messages) = expand("""
            extension Outer {
                \(attribute)
                struct Room {}
            }
            """)
        #expect(messages == (optOut ? [] : [TurnMachineDiagnostic.inExtension.message]))
    }

    @Test("A class or an actor is refused, with or without the opt-out", arguments: ["class", "actor"], [false, true])
    func referenceType(kind: String, optOut: Bool) {
        let attribute = optOut ? "@TurnMachine(instantiatedInModule: true)" : "@TurnMachine"
        let (text, messages) = expand("""
            \(attribute)
            \(kind) Room {}
            """)
        #expect(messages == [TurnMachineDiagnostic.notValue.message])
        #expect(!text.contains("_turnMachineCheck"), "\(text)")
    }

    /// The pair every machine carries: `@PlainData` allows `@TurnMachine` beside it (an extension
    /// macro that adds no stored value), in either order and in a qualified spelling.
    @Test("@PlainData and @TurnMachine on one type: both expand, in either order", arguments: [
        "@PlainData\n@TurnMachine",
        "@TurnMachine\n@PlainData",
        "@PlainData\n@SwiftStateTurns::TurnMachine",
        "@PlainData\n@TurnMachine(instantiatedInModule: true)",
    ])
    func besidePlainData(attributes: String) {
        let (text, messages) = expandWithPlainData("""
            \(attributes)
            struct Room {
                var total: Int
            }
            """)
        #expect(messages.isEmpty, "\(messages)")
        #expect(text.contains("extension Room: SwiftStateTurns::PlainData"), "\(text)")
        #expect(text.contains("extension Room: SwiftStateTurns::TurnMachine {"), "\(text)")
        #expect(text.contains(witness), "\(text)")
    }

    @Test("@TurnMachine qualified by another module is still refused beside @PlainData")
    func foreignTurnMachineBesidePlainData() {
        let (_, messages) = expandWithPlainData("""
            @PlainData
            @Other::TurnMachine
            struct Room {
                var total: Int
            }
            """)
        #expect(messages.contains { $0.hasPrefix("@Other::TurnMachine can't be on a PlainData type") }, "\(messages)")
    }

    @Test("The opt-out takes a Boolean literal only")
    func argumentIsALiteral() {
        let (text, messages) = expand("""
            @TurnMachine(instantiatedInModule: flag)
            struct Room {}
            """)
        #expect(messages == [TurnMachineDiagnostic.argument.message])
        #expect(!text.contains("_turnMachineCheck"), "\(text)")
    }
}
