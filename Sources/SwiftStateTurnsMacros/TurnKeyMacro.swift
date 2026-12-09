// `@TurnKey` (#1169, D47): a turn machine's key is plain data whose `==` and `hash` are
// structural, at every depth. The macro generates them (`static func ==` and
// `func hash(into:)`, field by field as the compiler's synthesis does, `#if` mirrored), writes
// `@PlainData`'s checks and a second witness that checks every stored value is a `TurnKey`.
// Because the macro declares the two members, a second `==` or `hash(into:)` for the type, in an
// extension (through a typealias too), is a redeclaration the compiler refuses, and a file-scope
// or protocol-default `==` never becomes the witness (#1180's probe). One written in the body is
// refused here, with a clearer message than the redeclaration's, and then no member is written.
//
// Syntactic, as `@PlainData`: it reads the declaration, never a type.

import PlainDataMacroSupport
@preconcurrency import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct TurnKeyMacro: ExtensionMacro, MemberMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        // The extension role diagnoses; this one writes nothing where that one refuses.
        guard declaration.is(StructDeclSyntax.self) || declaration.is(EnumDeclSyntax.self),
              !hasHandWrittenEquality(declaration.memberBlock.members) else { return [] }
        return TurnKeyMembers.generate(for: declaration)
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard declaration.is(StructDeclSyntax.self) || declaration.is(EnumDeclSyntax.self) else {
            context.diagnose(Diagnostic(node: node, message: TurnKeyDiagnostic.notValue))
            return []
        }
        // Beside `@PlainData`, which writes that conformance and its witness, only the `TurnKey`
        // part is written: a generic type can be plain data for more parameters than it is a
        // key for. `@PlainData` then reports the attributes, once.
        let besidePlainData = PlainDataWalk.hasAttribute(named: "PlainData", in: declaration.attributes)
        if !besidePlainData {
            PlainDataAttributes.diagnoseType(declaration.attributes, rule: PlainDataAttributes.turnKey, in: context)
            PlainDataAttributes.diagnoseMembers(declaration.memberBlock.members, rule: PlainDataAttributes.turnKey, in: context)
        }
        if diagnoseHandWrittenEquality(declaration.memberBlock.members, in: context) { return [] }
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

    /// Whether `members` (`#if` clauses included) write `==`, `hash(into:)` or `hashValue`.
    static func hasHandWrittenEquality(_ members: MemberBlockItemListSyntax) -> Bool {
        members.contains { member in
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                return ifConfig.clauses.contains {
                    if case .decls(let nested) = $0.elements { return hasHandWrittenEquality(nested) }
                    return false
                }
            }
            return handWrittenEquality(member.decl) != nil
        }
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
    case notValue

    public var message: String {
        switch self {
        case let .handWritten(name):
            return "@TurnKey: a turn key's \(name) is generated by @TurnKey (#1169): remove it and normalize the value where it is made (lower-case a name, drop a field) instead; a key declares no member of that name, static or of another signature"
        case .notValue:
            return "@TurnKey applies to a struct or an enum; a class, an actor or a protocol isn't a key"
        }
    }

    public var diagnosticID: MessageID {
        switch self {
        case .handWritten: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.handWritten")
        case .notValue: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.notValue")
        }
    }
    public var severity: DiagnosticSeverity { .error }
}

/// The generated `==` and `hash(into:)`: what the compiler's synthesis writes, field by field
/// for a struct and by case for an enum (the case's index hashed as a `UInt` first), each `#if`
/// mirrored. A generic key's fields are compared under the declaration's own constraints, as a
/// synthesized conformance's are.
enum TurnKeyMembers {
    static func generate(for declaration: some DeclGroupSyntax) -> [DeclSyntax] {
        let access = accessLevel(declaration.modifiers)
        let (equal, hash): (String, String)
        if let enumDecl = declaration.as(EnumDeclSyntax.self) {
            var index = 0
            let cases = enumCases(enumDecl.memberBlock.members, index: &index)
            if index == 0 {
                equal = "switch lhs {\n}"
                hash = "switch self {\n}"
            } else {
                equal = "switch (lhs, rhs) {\n\(cases.equal)\n\(index > 1 ? "default:\nreturn false\n" : "")}"
                hash = "switch self {\n\(cases.hash)\n}"
            }
        } else {
            let fields = structFields(declaration.memberBlock.members)
            equal = fields.equal.isEmpty ? "true" : "\(fields.equal)\nreturn true"
            hash = fields.hash
        }
        return [
            "\(raw: access)static func == (lhs: Self, rhs: Self) -> Bool {\n\(raw: equal)\n}",
            "\(raw: access)func hash(into hasher: inout Hasher) {\n\(raw: hash)\n}",
        ]
    }

    private static func accessLevel(_ modifiers: DeclModifierListSyntax) -> String {
        for modifier in modifiers {
            switch modifier.name.tokenKind {
            case .keyword(.public), .keyword(.open): return "public "
            case .keyword(.package): return "package "
            default: continue
            }
        }
        return ""
    }

    private static func structFields(_ members: MemberBlockItemListSyntax) -> (equal: String, hash: String) {
        var equal: [String] = []
        var hash: [String] = []
        for member in members {
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                let mirrored = mirror(ifConfig) { structFields($0) }
                if !mirrored.equal.isEmpty { equal.append(mirrored.equal); hash.append(mirrored.hash) }
                continue
            }
            guard let variable = member.decl.as(VariableDeclSyntax.self), PlainDataWalk.isStoredInstance(variable) else { continue }
            for binding in variable.bindings where !PlainDataWalk.isComputed(binding) {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                equal.append("guard lhs.\(name) == rhs.\(name) else {\nreturn false\n}")
                hash.append("hasher.combine(self.\(name))")
            }
        }
        return (equal.joined(separator: "\n"), hash.joined(separator: "\n"))
    }

    private static func enumCases(_ members: MemberBlockItemListSyntax, index: inout Int) -> (equal: String, hash: String) {
        var equal: [String] = []
        var hash: [String] = []
        for member in members {
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                var clauses: [String] = []
                var hashes: [String] = []
                var any = false
                for clause in ifConfig.clauses {
                    var nested = (equal: "", hash: "")
                    if case .decls(let decls) = clause.elements { nested = enumCases(decls, index: &index) }
                    any = any || !nested.equal.isEmpty
                    clauses.append(directive(clause) + (nested.equal.isEmpty ? "" : "\n" + nested.equal))
                    hashes.append(directive(clause) + (nested.hash.isEmpty ? "" : "\n" + nested.hash))
                }
                if any {
                    equal.append(clauses.joined(separator: "\n") + "\n#endif")
                    hash.append(hashes.joined(separator: "\n") + "\n#endif")
                }
                continue
            }
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                let name = element.name.text
                let count = element.parameterClause?.parameters.count ?? 0
                let mine = index
                index += 1
                if count == 0 {
                    equal.append("case (.\(name), .\(name)):\nreturn true")
                    hash.append("case .\(name):\nhasher.combine(\(mine) as UInt)")
                    continue
                }
                let l = (0..<count).map { "l\($0)" }
                let r = (0..<count).map { "r\($0)" }
                let compare = zip(l, r).map { "\($0) == \($1)" }.joined(separator: " && ")
                equal.append("case let (.\(name)(\(l.joined(separator: ", "))), .\(name)(\(r.joined(separator: ", ")))):\nreturn \(compare)")
                hash.append("case let .\(name)(\(l.joined(separator: ", "))):\nhasher.combine(\(mine) as UInt)\n" + l.map { "hasher.combine(\($0))" }.joined(separator: "\n"))
            }
        }
        return (equal.joined(separator: "\n"), hash.joined(separator: "\n"))
    }

    private static func mirror(_ ifConfig: IfConfigDeclSyntax, _ body: (MemberBlockItemListSyntax) -> (equal: String, hash: String)) -> (equal: String, hash: String) {
        var equal: [String] = []
        var hash: [String] = []
        var any = false
        for clause in ifConfig.clauses {
            var nested = (equal: "", hash: "")
            if case .decls(let decls) = clause.elements { nested = body(decls) }
            any = any || !nested.equal.isEmpty
            equal.append(directive(clause) + (nested.equal.isEmpty ? "" : "\n" + nested.equal))
            hash.append(directive(clause) + (nested.hash.isEmpty ? "" : "\n" + nested.hash))
        }
        guard any else { return ("", "") }
        return (equal.joined(separator: "\n") + "\n#endif", hash.joined(separator: "\n") + "\n#endif")
    }

    private static func directive(_ clause: IfConfigClauseSyntax) -> String {
        let keyword = clause.poundKeyword.text
        guard let condition = clause.condition else { return keyword }
        return "\(keyword) \(condition.trimmedDescription)"
    }
}
