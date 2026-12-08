// expect-error: cannot convert value of type 'String' to closure result type
// A chain's apply answers with the action's declared Response (#586, #561), with a plan too.
import SwiftStateTree

let chainWrongResponse = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self).validate { (_: SnippetState, action: SnippetAction, _: ValidateContext) -> Verdict<Int> in
            .accept(action.amount)
        } apply: { (_: inout SnippetState, _: SnippetAction, _: Int, _: LandContext) in
            return "done"
        }
    }
}
