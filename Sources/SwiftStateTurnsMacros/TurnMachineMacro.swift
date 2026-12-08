// `@TurnMachine` (#954 step 2, plan §5.2): a machine's `TurnMachine` conformance and its
// `_turnMachineCheck` witness, written by the macro so a machine is checked where it is declared.
// A machine is non-generic: a generic machine compiled in one module and instantiated from
// another runs the core's unspecialized step path (`TurnDiagnostics`, #1097). The macro refuses
// one at compile time, unless it opts out as instantiated only in its own module.
//
// Syntactic, as `@PlainData`: it reads the declaration and its lexical context, never a type.

import PlainDataMacroSupport
@preconcurrency import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct TurnMachineMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // A value type only: the core holds the machine by value, and `handle` is `mutating`.
        let ownGenerics: GenericParameterClauseSyntax?
        if let structDecl = declaration.as(StructDeclSyntax.self) {
            ownGenerics = structDecl.genericParameterClause
        } else if let enumDecl = declaration.as(EnumDeclSyntax.self) {
            ownGenerics = enumDecl.genericParameterClause
        } else {
            context.diagnose(Diagnostic(node: node, message: TurnMachineDiagnostic.notValue))
            return []
        }
        guard let optOut = instantiatedInModule(node, context) else { return [] }
        if !optOut {
            if ownGenerics != nil {
                context.diagnose(Diagnostic(node: node, message: TurnMachineDiagnostic.generic))
                return []
            }
            if let enclosing = genericContext(context) {
                context.diagnose(Diagnostic(node: node, message: enclosing))
                return []
            }
        }
        // The module selector (`SwiftStateTurns::`) keeps a namesake in the user's module from
        // standing in for the protocol, as in `@PlainData`'s expansion.
        let conformance = protocols.isEmpty ? "" : ": SwiftStateTurns::TurnMachine"
        let access = PlainDataExtension.witnessAccess(of: declaration, in: context)
        let decl: DeclSyntax = """
            extension \(type.trimmed)\(raw: conformance) {
                /// Written by `@TurnMachine`: the machine was checked where it is declared.
                \(raw: access)static func _turnMachineCheck() {}
            }
            """
        guard let ext = decl.as(ExtensionDeclSyntax.self) else { return [] }
        return [ext]
    }

    /// The `instantiatedInModule:` argument: false when absent, nil (diagnosed) when it isn't a
    /// Boolean literal, since a syntactic macro can't evaluate anything else.
    private static func instantiatedInModule(_ node: AttributeSyntax, _ context: some MacroExpansionContext) -> Bool? {
        guard let arguments = node.arguments?.as(LabeledExprListSyntax.self),
              let argument = arguments.first(where: { $0.label?.text == "instantiatedInModule" }) else {
            return false
        }
        guard let literal = argument.expression.as(BooleanLiteralExprSyntax.self) else {
            context.diagnose(Diagnostic(node: argument.expression, message: TurnMachineDiagnostic.argument))
            return nil
        }
        return literal.literal.tokenKind == .keyword(.true)
    }

    /// Why the declaration's context makes it generic, if it does: an enclosing generic type or
    /// function, or an enclosing extension, whose type's generic clause a syntactic macro can't
    /// see (refused unless it opts out, so a generic one never passes unseen).
    private static func genericContext(_ context: some MacroExpansionContext) -> TurnMachineDiagnostic? {
        for enclosing in context.lexicalContext {
            if enclosing.is(ExtensionDeclSyntax.self) { return .inExtension }
            if hasGenericParameters(enclosing) { return .genericContext }
        }
        return nil
    }

    private static func hasGenericParameters(_ syntax: Syntax) -> Bool {
        if let d = syntax.as(StructDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(EnumDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(ClassDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(ActorDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(FunctionDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(InitializerDeclSyntax.self) { return d.genericParameterClause != nil }
        if let d = syntax.as(SubscriptDeclSyntax.self) { return d.genericParameterClause != nil }
        return false
    }
}

public enum TurnMachineDiagnostic: DiagnosticMessage {
    case notValue
    case generic
    case genericContext
    case inExtension
    case argument

    public var message: String {
        let optOut = "or mark it @TurnMachine(instantiatedInModule: true) if it is instantiated only in the module that declares it"
        switch self {
        case .notValue:
            return "@TurnMachine: a TurnMachine is a value type (a struct or an enum): the core holds it by value and its handle is mutating"
        case .generic:
            return "@TurnMachine: a machine is non-generic: erase the app's types at its edge (#1097), \(optOut)"
        case .genericContext:
            return "@TurnMachine: a machine is non-generic, and one declared inside a generic type or function is generic through it: erase the app's types at its edge (#1097), \(optOut)"
        case .inExtension:
            return "@TurnMachine: a machine declared in an extension may be generic through the extended type, which a macro can't see: declare it in the type's body or at file scope, \(optOut)"
        case .argument:
            return "@TurnMachine: instantiatedInModule takes a Boolean literal"
        }
    }

    public var diagnosticID: MessageID { MessageID(domain: "SwiftStateTurnsMacros", id: "TurnMachine.\(self)") }
    public var severity: DiagnosticSeverity { .error }
}
