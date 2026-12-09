// #1180, Review r1's red route: an internal file-scope `==` with the generated member's own
// signature, in another file than the key. A concrete `a == b` on two `Leaf`s here calls it
// (it is more specific than the member at that spot); a key that holds a `Leaf` doesn't,
// because its generated `==` compares through `TurnKeyCheck.equal`
// (`TurnKeyGeneratedTests.parentReachesOnlyWitnesses`).
func == (lhs: Leaf, rhs: Leaf) -> Bool {
    fileScopeOperatorCalls.hit()
    return true
}
