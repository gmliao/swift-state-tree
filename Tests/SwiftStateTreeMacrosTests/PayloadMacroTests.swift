import SwiftSyntaxMacros
import SwiftSyntaxMacrosGenericTestSupport
import Testing
import SwiftStateTreeMacros

final class PayloadMacroTests {
    let testMacros: [String: Macro.Type] = [
        "Payload": PayloadMacro.self
    ]
    
    @Test("Payload macro rejects optional fields")
    func testPayloadRejectsOptionalFields() {
        expectMacroExpansion(
            """
            @Payload
            struct InvalidPayload: ActionPayload {
                typealias Response = EmptyResponse
                var name: String?
            }
            
            struct EmptyResponse: Codable, Sendable {}
            """,
            expandedSource: """
            struct InvalidPayload: ActionPayload {
                typealias Response = EmptyResponse
                var name: String?
            }
            
            struct EmptyResponse: Codable, Sendable {}

            extension InvalidPayload {
                /// Compiled, never called: each line fails to compile unless the value it reads is PlainData.
                static func _plainDataCheck() {
                    @available(*, deprecated, message: "the @PlainData checks; never called")
                    func check(_ value: inout Self) {
                        SwiftStateTurns::PlainDataCheck.field(value.name)
                    }
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Payload field 'name' cannot be Optional; use a concrete value with a default instead",
                    line: 4,
                    column: 9
                )
            ],
            macros: testMacros
        )
    }

    /// A `let` with an initial value is never decoded: Swift's synthesized `Decodable` skips it,
    /// so the field always holds its initializer while the wire, the schema and the record list
    /// it like any other field (#611).
    @Test("Payload macro refuses a let with an initial value")
    func refusesAnInitializedLet() {
        expectMacroExpansion(
            """
            @Payload
            struct Heal: ActionPayload {
                typealias Response = EmptyResponse
                let amount: Int = 5
                var bonus: Int = 0
                let target: String
            }

            struct EmptyResponse: Codable, Sendable {}
            """,
            expandedSource: """
            struct Heal: ActionPayload {
                typealias Response = EmptyResponse
                let amount: Int = 5
                var bonus: Int = 0
                let target: String
            }

            struct EmptyResponse: Codable, Sendable {}

            extension Heal {
                /// Compiled, never called: each line fails to compile unless the value it reads is PlainData.
                static func _plainDataCheck() {
                    @available(*, deprecated, message: "the @PlainData checks; never called")
                    func check(_ value: inout Self) {
                        SwiftStateTurns::PlainDataCheck.field(value.amount)
                        SwiftStateTurns::PlainDataCheck.field(value.bonus)
                        SwiftStateTurns::PlainDataCheck.field(value.target)
                    }
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Payload field 'amount' is a 'let' with an initial value, which decoding never sets; make it a 'var' or remove the initial value",
                    line: 4,
                    column: 9
                )
            ],
            macros: testMacros
        )
    }
}
