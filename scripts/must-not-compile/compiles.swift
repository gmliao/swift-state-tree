// expect: compiles
// The control: the chain forms and a non-throwing single closure typecheck, so a failure
// in the other snippets comes from what they test, not from the setup.
import SwiftStateTree

// A single-closure action that can't fail.
let compilesSingleAction = Land("snippet-single", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self) { (state: inout SnippetState, action: SnippetAction, _: LandContext) in
            state.total += action.amount
            return SnippetResponse(total: state.total)
        }
    }
}

// A chain outside a builder is a typed AnyActionHandler, answering with the action's own Response.
let compilesChainHandler: AnyActionHandler<SnippetState> = HandleAction(SnippetAction.self).validate { (_: SnippetState, _: SnippetAction, _: ValidateContext) -> Verdict<Void> in
    .accept
} apply: { (state: inout SnippetState, _: SnippetAction, _: LandContext) in
    SnippetResponse(total: state.total)
}

let compilesLand = Land("snippet", using: SnippetState.self) {
    ClientEvents { Register(SnippetEvent.self) }
    Rules {
        OnJoin { (state: inout SnippetState, _: LandContext) in state.total += 1 }
        HandleAction(SnippetAction.self).validate { (state: SnippetState, action: SnippetAction, _: ValidateContext) -> Verdict<Int> in
            guard action.amount > 0 else { return .refuse(SnippetError()) }
            return .accept(state.total + action.amount)
        } apply: { (state: inout SnippetState, _: SnippetAction, total: Int, _: LandContext) in
            state.total = total
            return SnippetResponse(total: total)
        }
        HandleEvent(SnippetEvent.self) { (state: inout SnippetState, event: SnippetEvent, _: LandContext) in
            state.total += event.amount
        }
        HandleServerInput(SnippetInput.self).validate { (_: SnippetState, input: SnippetInput, _: ValidateContext) -> Verdict<Void> in
            Verdict {
                guard input.amount > 0 else { throw SnippetError() }
            }
        } apply: { (state: inout SnippetState, input: SnippetInput, _: LandContext) in
            state.total += input.amount
        }
        OnLeave { (state: inout SnippetState, _: LandContext) in state.total -= 1 }
    }
}

// The lifecycle handlers (#593): destroy handlers and a single OnInitialize that can't fail,
// and OnInitialize's chain (with and without a plan).
let compilesLifecycle = Land("snippet-lifecycle", using: SnippetState.self) {
    Lifetime {
        OnInitialize().validate { (state: SnippetState, _: ValidateContext) -> Verdict<Int> in
            guard state.total == 0 else { return .refuse(SnippetError()) }
            return .accept(1)
        } apply: { (state: inout SnippetState, total: Int, _: LandContext) in
            state.total = total
        }
        DestroyWhenEmpty(after: .seconds(1)) { (state: inout SnippetState, _: LandContext) in state.total = 0 }
        OnFinalize { (state: inout SnippetState, _: LandContext) in state.total = 0 }
    }
}

let compilesSingleInitialize = Land("snippet-single-initialize", using: SnippetState.self) {
    Lifetime {
        OnInitialize { (state: inout SnippetState, _: LandContext) in state.total = 1 }
    }
}

// The chain without a plan, the one `throw-in-oninitialize-apply.swift` refuses.
let compilesVoidInitialize = Land("snippet-void-initialize", using: SnippetState.self) {
    Lifetime {
        OnInitialize().validate { (state: SnippetState, _: ValidateContext) -> Verdict<Void> in
            Verdict {
                guard state.total == 0 else { throw SnippetError() }
            }
        } apply: { (state: inout SnippetState, _: LandContext) in
            state.total = 1
        }
    }
}
