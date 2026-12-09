// `@TurnKey` (#1169, D47): a turn machine's key is plain data whose `==` and `hash` are
// structural, at every depth. The macro generates them (`static func ==` and
// `func hash(into:)`, field by field as the compiler's synthesis does, `#if` mirrored, each
// field through `TurnKeyCheck.equal` and `.hash`), writes `@PlainData`'s checks and a second
// witness that checks every stored value is a `TurnKey`. Because the macro declares the two
// members, a second `==` or `hash(into:)` for the type in an unconstrained extension (through a
// typealias too) is a redeclaration the compiler refuses; one in a constrained extension
// compiles but is never the witness (a generic key states `Hashable` on its declaration), and
// is never called by a key that holds this one (the helpers). A file-scope or protocol-default
// `==` never becomes the witness (#1180's probes). One written in the body is refused here,
// with a clearer message than the redeclaration's, and then no member is written. Beside
// `@PlainData`, the attribute rules are `@PlainData`'s, which allow `@TurnMachine` (it adds no
// stored member).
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
              !hasHandWrittenEquality(declaration.memberBlock.members),
              !needsHashableOnDeclaration(declaration),
              lazyProperties(declaration.memberBlock.members).isEmpty else { return [] }
        return TurnKeyMembers.generate(for: declaration, in: context)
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
        // A generic key states `Hashable` on its declaration, so its witnesses are the generated
        // members: with the conformance in a constrained extension, that extension's `==` and
        // `hash(into:)` would be the witnesses instead (Review r1 on #1180).
        if needsHashableOnDeclaration(declaration) {
            context.diagnose(Diagnostic(node: node, message: TurnKeyDiagnostic.genericNeedsHashable))
            return []
        }
        let lazy = lazyProperties(declaration.memberBlock.members)
        for variable in lazy { context.diagnose(Diagnostic(node: variable, message: TurnKeyDiagnostic.lazy)) }
        if !lazy.isEmpty { return [] }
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

    /// A generic type whose own inheritance clause doesn't name `Hashable`.
    static func needsHashableOnDeclaration(_ declaration: some DeclGroupSyntax) -> Bool {
        let generic = declaration.as(StructDeclSyntax.self)?.genericParameterClause != nil
            || declaration.as(EnumDeclSyntax.self)?.genericParameterClause != nil
        guard generic else { return false }
        let names = declaration.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        return !names.contains { $0 == "Hashable" || $0.hasSuffix(".Hashable") || $0.hasSuffix("::Hashable") }
    }

    /// The `lazy` stored properties among `members`, `#if` clauses included: reading one
    /// mutates, which an `==` over two `let` values can't do.
    static func lazyProperties(_ members: MemberBlockItemListSyntax) -> [VariableDeclSyntax] {
        members.flatMap { member -> [VariableDeclSyntax] in
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                return ifConfig.clauses.flatMap { clause -> [VariableDeclSyntax] in
                    if case .decls(let nested) = clause.elements { return lazyProperties(nested) }
                    return []
                }
            }
            guard let variable = member.decl.as(VariableDeclSyntax.self),
                  variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.lazy) }) else { return [] }
            return [variable]
        }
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
            if name == "hash", function.signature.parameterClause.parameters.first?.firstName.text.filter({ $0 != "`" }) == "into" { return "hash(into:)" }
            if name == "_rawHashValue" { return "_rawHashValue(seed:)" }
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
    case genericNeedsHashable
    case lazy

    public var message: String {
        switch self {
        case let .handWritten(name):
            return "@TurnKey: a turn key's \(name) is generated by @TurnKey (#1169): remove it and normalize the value where it is made (lower-case a name, drop a field) instead; a key declares no member of that name, static or of another signature"
        case .notValue:
            return "@TurnKey applies to a struct or an enum; a class, an actor or a protocol isn't a key"
        case .genericNeedsHashable:
            return "@TurnKey: a generic turn key states Hashable on its declaration, so its == and hash are the generated ones; a conformance in a constrained extension would take that extension's instead"
        case .lazy:
            return "@TurnKey: a turn key has no lazy property: reading one mutates the value, and a key's == reads two values it can't change"
        }
    }

    public var diagnosticID: MessageID {
        switch self {
        case .handWritten: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.handWritten")
        case .notValue: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.notValue")
        case .genericNeedsHashable: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.genericNeedsHashable")
        case .lazy: MessageID(domain: "SwiftStateTurnsMacros", id: "TurnKey.lazy")
        }
    }
    public var severity: DiagnosticSeverity { .error }
}

/// The generated `==` and `hash(into:)`: what the compiler's synthesis writes, field by field
/// for a struct and by case for an enum (the case's index hashed as a `UInt` first), each `#if`
/// mirrored. Every field goes through `TurnKeyCheck.equal` and `.hash`, generic functions that
/// reach only the field type's witnesses: a plain `lhs.x == rhs.x` would pick a more specific
/// hand-written overload in scope (a constrained extension's `==`, a file-scope `==` on `Key?`,
/// a `Hasher.combine` overload), as Rust's derive calls `PartialEq::eq` by its full path (#1180).
/// The standard types are written `Swift::`, so a nested namesake can't change the signature.
enum TurnKeyMembers {
    static let equal = "SwiftStateTurns::TurnKeyCheck.equal"
    static let hash = "SwiftStateTurns::TurnKeyCheck.hash"

    static func generate(for declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) -> [DeclSyntax] {
        let access = PlainDataExtension.witnessAccess(of: declaration, in: context)
        let (equalBody, hashBody): (String, String)
        if let enumDecl = declaration.as(EnumDeclSyntax.self) {
            var index = 0
            let cases = enumCases(enumDecl.memberBlock.members, index: &index)
            if index == 0 {
                // A caseless enum has no value: empty bodies compile, with no warning.
                (equalBody, hashBody) = ("", "")
            } else {
                // One `switch lhs` whose arms test `rhs`, with no `default:`: exhaustive in every
                // `#if` configuration, so no unreachable arm warns.
                equalBody = "switch lhs {\n\(cases.equal)\n}"
                hashBody = "switch self {\n\(cases.hash)\n}"
            }
        } else {
            let fields = structFields(declaration.memberBlock.members)
            equalBody = fields.equal.isEmpty ? "true" : "\(fields.equal)\nreturn true"
            hashBody = fields.hash
        }
        return [
            "\(raw: access)static func == (lhs: Self, rhs: Self) -> Swift::Bool {\n\(raw: equalBody)\n}",
            "\(raw: access)func hash(into hasher: inout Swift::Hasher) {\n\(raw: hashBody)\n}",
        ]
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
                equal.append("guard \(Self.equal)(lhs.\(name), rhs.\(name)) else {\nreturn false\n}")
                hash.append("\(Self.hash)(self.\(name), into: &hasher)")
            }
        }
        return (equal.joined(separator: "\n"), hash.joined(separator: "\n"))
    }

    private static func enumCases(_ members: MemberBlockItemListSyntax, index: inout Int) -> (equal: String, hash: String) {
        var equal: [String] = []
        var hash: [String] = []
        for member in members {
            if let ifConfig = member.decl.as(IfConfigDeclSyntax.self) {
                let mirrored = mirror(ifConfig) { enumCases($0, index: &index) }
                if !mirrored.equal.isEmpty { equal.append(mirrored.equal); hash.append(mirrored.hash) }
                continue
            }
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                let name = element.name.text
                let count = element.parameterClause?.parameters.count ?? 0
                let mine = index
                index += 1
                let tag = "\(Self.hash)(\(mine) as Swift::UInt, into: &hasher)"
                if count == 0 {
                    equal.append("case .\(name):\nif case .\(name) = rhs {\nreturn true\n}\nreturn false")
                    hash.append("case .\(name):\n\(tag)")
                    continue
                }
                let l = (0..<count).map { "l\($0)" }
                let r = (0..<count).map { "r\($0)" }
                let compare = zip(l, r).map { "\(Self.equal)(\($0), \($1))" }.joined(separator: " && ")
                equal.append("case let .\(name)(\(l.joined(separator: ", "))):\nif case let .\(name)(\(r.joined(separator: ", "))) = rhs {\nreturn \(compare)\n}\nreturn false")
                hash.append("case let .\(name)(\(l.joined(separator: ", "))):\n\(tag)\n" + l.map { "\(Self.hash)(\($0), into: &hasher)" }.joined(separator: "\n"))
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
