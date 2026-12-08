// expect-error: 'state' is a 'let' constant
// #769 §3.2: prepare reads State; it gets it as a constant.
import SwiftStateTree

@PlainData
struct PriceOutput: ResolverOutput {
    let price: Int
}

@PlainData
struct Price: Resolver {
    typealias Dependencies = NoServices
    let item: Int
    func resolve(_ deps: NoServices) async throws -> PriceOutput { PriceOutput(price: item) }
}

let land = Land("snippet", using: SnippetState.self) {
    Rules {
        HandleAction(SnippetAction.self).prepare { (state: SnippetState, action: SnippetAction, _: ValidateContext) -> Price? in
            state.total += 1
            return Price(item: action.amount)
        } apply: { (state: inout SnippetState, _: SnippetAction, _: PriceOutput?, _: LandContext) in
            SnippetResponse(total: state.total)
        }
    }
}
