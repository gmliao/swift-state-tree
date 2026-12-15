# P11: a trait sees a non-throwing `#expect` failure, and a known issue (#1568 rev 0.5, Review must 2)

A throwaway opt-in Swift Testing suite, run once on the dev Mac at #1568's head and removed (verbatim below). Each test carries `.compactMapIssues` (`IssueHandlingTrait`, the public issue hook), whose closure records the issue in a flag and returns it unchanged. The body reads the flag after the failing expectation.

- The closure runs synchronously when `#expect` fails: the body's next line already sees the flag. So a harness trait can set a per-scope flag and dump when its scope ends.
- A known issue (`withKnownIssue`) reaches the closure too, and `Issue` has no public `isKnown`: such a dump also fires in a passing test with known issues (an extra dump, never a missed one).

```swift
import Foundation
import Testing

// Throwaway probe for #1568 rev 0.5 (Review must 2): can a trait see a non-throwing `#expect`
// failure, and a known issue, so a harness scope can dump on it? Opt-in.
final class JournalIssueFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [String] = []
    func add(_ kind: String) { lock.withLock { kinds.append(kind) } }
    var seen: [String] { lock.withLock { kinds } }
}
let journalIssueFlag = JournalIssueFlag()

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["JOURNAL_REVIEW"] == "1"))
struct JournalIssueTraitProbeTests {
    @Test(.compactMapIssues { issue in
        journalIssueFlag.add("nonThrowing: \(issue)")
        return issue
    })
    func nonThrowing() {
        #expect(1 == 2, "probe: a non-throwing expectation fails")
        print("PROBE inside body after #expect, flag:", journalIssueFlag.seen)
    }

    @Test(.compactMapIssues { issue in
        journalIssueFlag.add("known: \(issue)")
        return issue
    })
    func known() {
        withKnownIssue { #expect(1 == 2, "probe: a known issue") }
        print("PROBE inside body after withKnownIssue, flag:", journalIssueFlag.seen)
    }
}
```
