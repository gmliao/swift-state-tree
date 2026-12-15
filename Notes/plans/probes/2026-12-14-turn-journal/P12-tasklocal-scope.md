# P12: a TaskLocal bound in the harness body reaches the issue trait (#1568 rev 0.5.1, Review should 1)

Run by Review on mac-mini-2 (`~/sst-runs/1568-p11tl`, macOS, Apple Swift 6.4.3), a scratch package
separate from this repository. Each case binds a fresh flag in a `@TaskLocal` around its body;
the trait's `.compactMapIssues` closure marks the bound flag (or a global `unscoped` one) and
returns the issue unchanged. Each of four parallel cases records one issue in its body and one in
an awaited child `Task`. Each case's flag counts its own two issues, and the unscoped flag none:
the binding reaches the trait for the body's issues and an inheriting child task's, per case, in
parallel. A detached task inherits no binding, and an issue after the scope ends isn't seen.

Command: `cd <dir> && P11TL=1 swift test 2>&1 | grep -E "P11TL|✘ Test run|✔ Test run|error:"; swift --version 2>&1 | head -1`
(the `✘` is expected: 8 deliberate issues, 4 cases × body and child task; no `error:` lines).

## Package.swift

```swift
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "P", platforms: [.macOS(.v15)],
    targets: [.target(name: "P"), .testTarget(name: "PTests", dependencies: ["P"])])
```

## Sources/P/P.swift

```swift
public enum P {}
```

## Tests/PTests/ScopeFlagTests.swift

```swift
import Foundation
import Testing

final class ScopeFlag: @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var hits = 0
    init(_ name: String) { self.name = name }
    func hit() { lock.withLock { hits += 1 } }
    var count: Int { lock.withLock { hits } }
}
enum Scope { @TaskLocal static var flag: ScopeFlag? }
let unscoped = ScopeFlag("unscoped")

let trait: IssueHandlingTrait = .compactMapIssues { issue in
    (Scope.flag ?? unscoped).hit()
    return issue
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["P11TL"] == "1"))
struct ScopeFlagTests {
    @Test(trait, arguments: ["a", "b", "c", "d"])
    func parallel(name: String) async {
        let flag = ScopeFlag(name)
        await Scope.$flag.withValue(flag) {
            #expect(Bool(false), "body issue \(name)")
            await Task { #expect(Bool(false), "child-task issue \(name)") }.value
            Task.detached { }
        }
        print("P11TL \(name): scoped hits=\(flag.count) unscoped total=\(unscoped.count)")
    }
}
```
