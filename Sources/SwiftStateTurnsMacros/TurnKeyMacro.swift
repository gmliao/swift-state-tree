// `@TurnKey` (#1169, D47): a turn machine's key is plain data whose `==` and `hash` are the
// compiler's, at every depth. The macro writes `@PlainData`'s checks, a second witness that
// checks every stored value is a `TurnKey`, and refuses a hand-written `==`, `hash(into:)` or
// `hashValue` among the declaration's members. One in an extension elsewhere is the lint's.
//
// Syntactic, as `@PlainData`: it reads the declaration, never a type.

import PlainDataMacroSupport
@preconcurrency import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct TurnKeyMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        PlainDataAttributes.diagnoseType(declaration.attributes, rule: PlainDataAttributes.turnKey, in: context)
        PlainDataAttributes.diagnoseMembers(declaration.memberBlock.members, rule: PlainDataAttributes.turnKey, in: context)
        if diagnoseHandWrittenEquality(declaration.memberBlock.members, in: context) { return [] }
        // Beside `@PlainData`, which writes that conformance and its witness, only the `TurnKey`
        // part is written: a generic type can be plain data for more parameters than it is a
        // key for.
        let besidePlainData = PlainDataWalk.hasAttribute(named: "PlainData", in: declaration.attributes)
        return PlainDataExtension.build(
            of: node, attachedTo: declaration, providingExtensionsOf: type, conformingTo: protocols,
            turnKey: true, writesPlainDataWitness: !besidePlainData, in: context)
    }

    /// Diagnoses each `==`, `hash(into:)` and `hashValue` among `members`, `#if` clauses
    /// included; true when it found one.
    static func diagnoseHandWrittenEquality(_ members: MemberBlockItemListSyntax, in context: some MacroExpansionContext) -> Bool {
        var found = false
        for member in members {
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                for clause in ifConfig.clauses {
                    if case .decls(let nested) = clause.elements, diagnoseHandWrittenEquality(nested, in: context) { found = true }
                }
                continue
            }
            if let name = handWrittenEquality(member.decl) {
                context.diagnose(Diagnostic(node: member.decl, message: TurnKeyDiagnostic.handWritten(name)))
                found = true
            }
        }
        return found
    }

    /// The name of a member that writes a key's equality or hashing by hand, or nil.
    public static func handWrittenEquality(_ decl: DeclSyntax) -> String? {
        if let function = decl.as(FunctionDeclSyntax.self) {
            let name = function.name.text.filter { $0 != "`" }
            if name == "==" { return "==" }
            if name == "hash", function.signature.parameterClause.parameters.first?.firstName.text == "into" { return "hash(into:)" }
            return nil
        }
        if let variable = decl.as(VariableDeclSyntax.self),
           variable.bindings.contains(where: { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text.filter({ $0 != "`" }) == "hashValue" }) {
            return "hashValue"
        }
        return nil
    }
}

public enum TurnKeyDiagnostic: DiagnosticMessage {
    case handWritten(String)

    public var message: String {
        switch self {
        case let .handWritten(name):
            return "@TurnKey: a turn key's \(name) is the compiler's (#1169): remove it and normalize the value where it is made (lower-case a name, drop a field) instead"
        }
    }

    public var diagnosticID: MessageID { MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.handWritten") }
    public var severity: DiagnosticSeverity { .error }
}
