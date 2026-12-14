// Tests/SwiftStateTurnsMacrosTests/TurnRulesLintDomainTests.swift
//
// The `domain` rule (#1533, PR 2) on the SwiftSyntax reader of TurnRulesLintTests.swift: a type
// that conforms to DomainMember (in its declaration, in an extension in any file, or through a
// protocol that refines it) declares `let domain` as a stored member and no other `domain`, and
// declares no `unownedExecutor`: the conformance supplies it, so a member can't name another
// executor than its domain's (P11 of Notes/plans/2026-12-14-turn-execution-domain.md). The files
// of the core targets are exempt: they declare the protocol and its default.
//
// The fixtures are filtered to the rule's own findings: the repository-wide lists are the other
// tests'. scripts/lint-turns.sh --self-test holds the same cases for the line reader.

import Testing

private let declares = "[domain] a DomainMember declares 'let domain' as a stored member"
private let stored = "[domain] a DomainMember's domain is a stored let, not a var or a computed property"
private let executor = "[domain] a DomainMember takes its executor from the conformance: it declares no unownedExecutor"

private func findings(_ files: [String: String]) -> [String] {
    TurnRulesLint.check(files).filter { $0.contains("[domain]") }
}

@Suite("TurnRulesLint: domain")
struct TurnRulesLintDomainTests {
    @Test("Members with a stored let domain, and namesakes that are not members, have no finding")
    func passing() {
        let report = findings([
            "Sources/App/Members.swift": """
            actor Keeper: DomainMember {
                nonisolated let domain: TurnDomain
                init(domain: TurnDomain) { self.domain = domain }
                func local() { var domain = self.domain; domain = self.domain; _ = domain }
                func nested() { func unownedExecutor() {} }
            }
            actor Spread {
                let domain: TurnDomain
            }
            extension Spread: DomainMember {}
            protocol Landed: DomainMember {}
            actor Refined: Landed {
                let domain = TurnDomain()
            }
            // A struct that shares a member's bare name is not a member.
            struct Namesake { var domain: Int; var unownedExecutor: Int }
            class Plain { var domain: Int = 0 }
            // A static is not the member's binding: it can't satisfy the requirement.
            actor Statics: DomainMember {
                let domain: TurnDomain
                static var domain = 0
                static var unownedExecutor: Int { 0 }
            }
            enum Inner {
                actor Nested: DomainMember { let domain: TurnDomain }
            }
            // A qualified extension of another type of a member's bare name is not the member's.
            extension Elsewhere.Spread { var domain: Int { 0 } }
            """,
            // Not a member: no DomainMember in sight.
            "Sources/App/Other.swift": "actor Flat { var domain: Int = 0; var unownedExecutor: Int = 0 }\n",
            // The core targets declare the protocol and its default.
            "Sources/SwiftStateTurns/Domain.swift": """
            public protocol DomainMember: Actor { nonisolated var domain: TurnDomain { get } }
            extension DomainMember {
                public nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
            }
            actor InCore: DomainMember { nonisolated var domain: TurnDomain { shared } }
            """,
        ])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }

    @Test("Each way a member's domain or executor is not the conformance's has one finding")
    func failing() {
        let report = findings([
            // 1: no stored let at all. 2, 3: a var, and a computed property.
            "Sources/App/Missing.swift": """
            actor Missing: DomainMember {}
            actor Var: DomainMember {
                var domain: TurnDomain
            }
            actor Computed: DomainMember {
                let other: TurnDomain
                nonisolated var domain: TurnDomain { other }
            }
            """,
            // A conformance and a computed domain in other files, and an executor of its own.
            "Sources/App/Base.swift": "actor Split { let domain: TurnDomain }\nactor Late { var domain: TurnDomain }\n",
            "Sources/App/Conforms.swift": "extension Split: DomainMember {}\nextension Late: DomainMember {}\n",
            "Sources/App/Override.swift": """
            extension Split {
                nonisolated var domain: TurnDomain { elsewhere }
            }
            extension Split {
                nonisolated var unownedExecutor: UnownedSerialExecutor { elsewhere.unownedExecutor }
            }
            """,
            // The executor inside the declaration, and through a refining protocol.
            "Sources/App/Own.swift": """
            actor Own: DomainMember {
                let domain: TurnDomain
                nonisolated var unownedExecutor: UnownedSerialExecutor { domain.unownedExecutor }
            }
            protocol Landed: DomainMember {}
            actor ViaProtocol: Landed {
                var domain: TurnDomain
            }
            protocol Deeper: Landed {}
            actor Deep: Deeper { var domain: TurnDomain }
            """,
            // A default supplied outside the core, on the protocol or on a refinement.
            "Sources/App/Default.swift": """
            extension DomainMember {
                nonisolated var domain: TurnDomain { shared }
                nonisolated var unownedExecutor: UnownedSerialExecutor { shared.unownedExecutor }
            }
            extension Landed { nonisolated var domain: TurnDomain { shared } }
            extension CoreLanded { nonisolated var domain: TurnDomain { shared } }
            """,
            // A qualified extension of a type that declares its own conformance is the member's.
            "Sources/App/Qualified.swift": "enum Outer { actor Inner: DomainMember { let domain: TurnDomain } }\nextension Outer.Inner {\n    nonisolated var unownedExecutor: UnownedSerialExecutor { shared.unownedExecutor }\n}\n",
            // A refinement declared in the core counts too.
            "Sources/SwiftStateTurns/Domain.swift": "public protocol DomainMember: Actor {}\nprotocol CoreLanded: DomainMember {}\n",
        ])
        // Compared as sets of lines: the report's text order puts line 10 before line 3.
        let expected = [
            "Sources/App/Base.swift:2: \(declares)",
            "Sources/App/Base.swift:2: \(stored)",
            "Sources/App/Default.swift:2: \(stored)",
            "Sources/App/Default.swift:3: \(executor)",
            "Sources/App/Default.swift:5: \(stored)",
            "Sources/App/Default.swift:6: \(stored)",
            "Sources/App/Missing.swift:1: \(declares)",
            "Sources/App/Missing.swift:2: \(declares)",
            "Sources/App/Missing.swift:3: \(stored)",
            "Sources/App/Missing.swift:5: \(declares)",
            "Sources/App/Missing.swift:7: \(stored)",
            "Sources/App/Override.swift:2: \(stored)",
            "Sources/App/Override.swift:5: \(executor)",
            "Sources/App/Own.swift:3: \(executor)",
            "Sources/App/Qualified.swift:3: \(executor)",
            "Sources/App/Own.swift:6: \(declares)",
            "Sources/App/Own.swift:7: \(stored)",
            "Sources/App/Own.swift:10: \(declares)",
            "Sources/App/Own.swift:10: \(stored)",
        ]
        #expect(report.sorted() == expected.sorted(), "\(report.joined(separator: "\n"))")
    }

    @Test("The words in a comment or a string are not a declaration")
    func ignored() {
        let report = findings([
            "Sources/App/Words.swift": """
            actor Quiet: DomainMember {
                let domain: TurnDomain
                // var domain: TurnDomain
                /* var unownedExecutor: Int */
                let text = "var domain: TurnDomain; var unownedExecutor: Int"
            }
            """,
        ])
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
    }
}
