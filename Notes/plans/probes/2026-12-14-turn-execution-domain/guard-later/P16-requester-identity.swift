// probe: swiftc
// Question (P16, #1533 MF4, live): today the keeper's bound sync requester is held weakly
// (`KeeperBoundRequester.object`), compared by object identity: if the adapter that bound is
// released, another can bind. What does the toy do under three identity choices when A binds, A is
// released, and B binds: (1) the weak object identity (today), (2) a persistent logical name,
// (3) an object identity stored as `ObjectIdentifier` only (the address can be reused: not run
// here, a reasoning point, see the plan). And how do attach and detach differ (attach rebinds and
// bumps the generation, detach rebinds nothing)?
//
// No domain, no prelude: this is about the identity choice, not about calls.
final class Requester { let name: String; init(_ name: String) { self.name = name } }

struct WeakIdentity {          // today: `weak var object: AnyObject?`
    weak var bound: Requester?
    var generation = 0
    mutating func bind(_ r: Requester) -> Bool {
        if let bound { return bound === r }
        bound = r; generation += 1; return true
    }
    mutating func attach() { bound = nil; generation += 1 }   // attach clears the bound requester and rebinds
    mutating func detach() {}                                   // detach rebinds nothing
}
struct PersistentName {        // the alternative: a logical name stored for good
    var boundName: String?
    mutating func bind(_ r: Requester) -> Bool {
        if let boundName { return boundName == r.name }
        boundName = r.name; return true
    }
}

var weakIdentity = WeakIdentity()
var named = PersistentName()
var a: Requester? = Requester("adapter")
print("A binds: weak \(weakIdentity.bind(a!)), named \(named.bind(a!))")
print("A binds again: weak \(weakIdentity.bind(a!)), named \(named.bind(a!))")
let b = Requester("adapter-2")
print("B (another instance) while A is bound: weak \(weakIdentity.bind(b)), named \(named.bind(b))")
a = nil
print("A released; B binds: weak \(weakIdentity.bind(b)), named \(named.bind(b)) (the name never frees)")
var c: Requester? = Requester("adapter")
print("C reuses A's name while the name is held: named \(named.bind(c!)) (an impostor is admitted under the old name)")
c = nil
weakIdentity.detach()
print("detach: bound still B: \(weakIdentity.bound === b), generation \(weakIdentity.generation)")
weakIdentity.attach()
print("attach: bound cleared: \(weakIdentity.bound == nil), generation \(weakIdentity.generation)")
