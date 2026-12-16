// Compiles (F3, documented): the harness factory is package (the harness is another module and
// `@_spi` needs a public declaration); HarnessOnlyLintTests refuses a call outside the harness.
import SwiftStateTurns
func host() -> Bool { let token = FlowAnswerToken.harness(); _ = consume token; return true }
