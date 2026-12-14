// Question (P1b, #1533): which closure captures does `assumeIsolated` accept under Swift 6 region
// isolation, and where does each refusal land? Each CASEn is compiled with
// `swiftc -swift-version 6 -emit-sil -o /dev/null -D CASEn` (`-emit-sil`: region isolation runs
// only when SIL is made). Not rerun by CI (expected failures); diagnostics are in the `.out`.
// Standalone: no prelude; `Handle` plays the part of `Near` (a non-Sendable struct).
actor Callee { var n = 0; func bump() -> Int { n += 1; return n } }
actor Host {}
actor Caller { var local = 0; nonisolated let host = Host() }

struct Handle {                       // not Sendable on purpose
    let target: Callee
    #if CASE_A
    // The rev 0 shape: the domain's `assumeIsolated` closure captures `self` (the handle) and a
    // plain (non-`@Sendable`) body, in a method that holds the caller's isolation.
    func call(from caller: isolated Caller, _ body: (isolated Callee) -> Int) -> Int {
        caller.host.assumeIsolated { _ in
            let id = ObjectIdentifier(target)
            _ = id
            return target.assumeIsolated { body($0) }
        }
    }
    #endif
    #if CASE_B
    // A non-Sendable body (no `@Sendable`) captured by the `assumeIsolated` closure.
    func call(from caller: isolated Caller, _ body: (isolated Callee) -> Int) -> Int {
        let target = self.target
        return target.assumeIsolated { body($0) }
    }
    #endif
    #if CASE_C
    // A `@Sendable` body that captures the caller's isolated mutable state.
    func use(from caller: isolated Caller) -> Int {
        let target = self.target
        return call(target, from: caller) { _ in caller.local += 1; return caller.local }
    }
    #endif
    #if CASE_C0
    // Control: a `@Sendable` body that captures an immutable `Sendable` value.
    func use(from caller: isolated Caller) -> Int {
        let target = self.target
        let delta = 5
        return call(target, from: caller) { callee in callee.n + delta }
    }
    #endif
}

#if CASE_C || CASE_C0
func call(_ target: Callee, from caller: isolated Caller, _ body: @Sendable (isolated Callee) -> Int) -> Int {
    target.assumeIsolated { body($0) }
}
#endif

@available(*, unavailable) extension Handle: Sendable {}   // explicitly not Sendable, as `Near` is
