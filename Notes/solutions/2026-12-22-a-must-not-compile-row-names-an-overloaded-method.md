---
title: "A must-not-compile row names an overloaded method with a type, and copies its expected error from a compiler run"
module: must-not-compile set
date: 2026-12-22
problem_type: testing_practice
component: scripts/must-not-compile
symptoms:
  - "a must-not-compile row fails though the compiler refuses the code"
  - "failed without the expected error: missing argument label in call"
root_cause: the_expected_error_was_guessed_and_a_call_reports_the_closest_overload
resolution_type: established_pattern
severity: low
tags:
  - must-not-compile
  - overloads
  - toolchain
  - diagnostics
related:
  - "#1741"
  - "#1754"
---

**Problem.** Two rows failed on their first run of the set (Linux, 6.4.3) on one day. #1741's row called `flowBegin(…)` on a host that lacks one of its overloads. #1754's row called `actor.post(message)` with a message only `post(guaranteed:)` takes. The code was refused both times, but the error was about a different overload: for #1754, "missing argument label 'guaranteed:' in call" instead of the type mismatch.

**Root cause.** #1754's expected text was written from the declarations, never copied from a compiler run, so the row had matched no compiler: 6.4.2 on macOS gives the same label error as Linux. With overloads such a guess is easily wrong. For a call that matches none of them, the compiler reports the candidate it finds closest, which needn't be the one the row is about, and the language doesn't fix that choice.

**Fix.** The rows name the method by its full name and state the type it must not have, so there is one candidate and one answer:

```swift
let post: (A.M.Mail.Guaranteed) -> Bool = actor.post(_:)
```

The expected error is the mismatch between the two function types. If `post(_:)` ever took a `Guaranteed`, the line would compile and the row would go red.

**Prevention.**
- Copy the expected error from a compiler run. A row whose text was written by hand hasn't been checked.
- Where a method has overloads, a must-not-compile row names it (`post(_:)`, `flowBegin(_:replyToken:value:_:)`) with an explicit type. It doesn't call it.
- Don't fix such a failure by swapping in the new error text: "missing argument label" would also match a typo in the row.
- Ask of every row: what change to the library would make this compile? That change must be the one the row guards against.
