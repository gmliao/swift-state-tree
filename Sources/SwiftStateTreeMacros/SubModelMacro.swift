// `@SubModel` (#1382, Notes/design/keeper-submodels.md §5): a keeper sub-model's
// `KeeperSubModel` conformance, and a refusal of any stored property another file could write.
//
// Syntactic, as `@PlainData`: it reads the declaration as written. Stacked with `@PlainData`,
// which keeps the plain-data check; this macro refuses a type that lacks it. With every stored
// property `let`, `private var` or `private(set) var`, and the sub-model in a file of its own,
// the compiler rejects a write from anywhere but the sub-model's own methods.

import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct SubModelMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            context.diagnose(Diagnostic(node: node, message: SubModelDiagnostic.notStruct))
            return []
        }
        guard hasPlainData(structDecl.attributes) else {
            context.diagnose(Diagnostic(node: node, message: SubModelDiagnostic.missingPlainData))
            return []
        }
        var refused = false
        for member in structDecl.memberBlock.members {
            // Members inside `#if` aren't walked: refuse the block rather than let a writable
            // property in it pass (Review on #1394).
            if member.decl.is(IfConfigDeclSyntax.self) {
                context.diagnose(Diagnostic(node: member.decl, message: SubModelDiagnostic.conditionalMembers))
                refused = true
                continue
            }
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            if variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class) }) { continue }
            if variable.bindingSpecifier.tokenKind == .keyword(.let) { continue }
            if variable.bindings.allSatisfy(isComputed) { continue }
            if setterIsPrivate(variable.modifiers) { continue }
            let names = variable.bindings.compactMap { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text }
            context.diagnose(Diagnostic(node: variable, message: SubModelDiagnostic.writable(names.joined(separator: ", "))))
            refused = true
        }
        if refused { return [] }
        // Only when the compiler asks: the type doesn't conform yet.
        guard !protocols.isEmpty else { return [] }
        let ext: DeclSyntax = "extension \(type.trimmed): KeeperSubModel {}"
        return [ext.cast(ExtensionDeclSyntax.self)]
    }

    /// `@PlainData`, bare or qualified (`@SwiftStateTurns.PlainData`).
    private static func hasPlainData(_ attributes: AttributeListSyntax) -> Bool {
        attributes.contains { element in
            guard let attribute = element.as(AttributeSyntax.self) else { return false }
            let name = attribute.attributeName.trimmedDescription
            return name == "PlainData" || name.hasSuffix(".PlainData") || name.hasSuffix("::PlainData")
        }
    }

    /// A binding with an accessor block other than observers (`willSet`, `didSet`) stores nothing.
    private static func isComputed(_ binding: PatternBindingSyntax) -> Bool {
        guard let accessors = binding.accessorBlock?.accessors else { return false }
        switch accessors {
        case .getter:
            return true
        case .accessors(let list):
            return !list.allSatisfy { accessor in
                let kind = accessor.accessorSpecifier.tokenKind
                return kind == .keyword(.willSet) || kind == .keyword(.didSet)
            }
        }
    }

    /// `private var` or `private(set) var` (any getter access). `fileprivate` would let the
    /// rest of the file write it, so it doesn't count.
    private static func setterIsPrivate(_ modifiers: DeclModifierListSyntax) -> Bool {
        modifiers.contains { modifier in
            guard modifier.name.tokenKind == .keyword(.private) else { return false }
            guard let detail = modifier.detail else { return true }
            return detail.detail.text == "set"
        }
    }
}

enum SubModelDiagnostic: DiagnosticMessage {
    case notStruct
    case missingPlainData
    case writable(String)
    case conditionalMembers

    var message: String {
        switch self {
        case .notStruct:
            return "@SubModel applies to a struct: a keeper sub-model is a value the model stores"
        case .missingPlainData:
            return "@SubModel needs @PlainData beside it (`@PlainData @SubModel struct …`): a sub-model is plain data, and @PlainData keeps that check"
        case .conditionalMembers:
            return "@SubModel: no `#if` among a sub-model's members; @SubModel can't check what it holds, so move the condition into a method's body"
        case .writable(let names):
            return "@SubModel: stored property '\(names)' can be written from outside the sub-model; make it `let`, `private var` or `private(set) var`, and change it through the sub-model's methods"
        }
    }

    var diagnosticID: MessageID {
        switch self {
        case .notStruct: return MessageID(domain: "SubModel", id: "notStruct")
        case .missingPlainData: return MessageID(domain: "SubModel", id: "missingPlainData")
        case .writable: return MessageID(domain: "SubModel", id: "writable")
        case .conditionalMembers: return MessageID(domain: "SubModel", id: "conditionalMembers")
        }
    }

    var severity: DiagnosticSeverity { .error }
}
