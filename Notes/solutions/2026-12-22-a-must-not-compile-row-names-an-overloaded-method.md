---
title: "A must-not-compile row names an overloaded method with a type; a call lets each compiler version pick its own error"
module: must-not-compile set
date: 2026-12-22
problem_type: testing_practice
component: scripts/must-not-compile
symptoms:
  - "a must-not-compile row passes on one Swift version and fails on another, though both refuse the code"
  - "failed without the expected error: missing argument label in call"
root_cause: a_call_makes_the_compiler_choose_which_overload_to_complain_about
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

**Problem.** Two rows in one day failed on the pinned Linux compiler (6.4.3) after they were written against another expectation. #1741's row called `flowBegin(…)` on a host that lacks one of its overloads. #1754's row called `actor.post(message)` with a message only `post(guaranteed:)` takes. The code was refused both times, but the error was about a different overload: for #1754, "missing argument label 'guaranteed:' in call" instead of the type mismatch.

**Root cause.** For a call that matches no overload, the compiler picks the closest candidate and complains about that one. The choice isn't part of the language, and 6.4.2 and 6.4.3 choose differently.

**Fix.** The rows name the method by its full name and state the type it must not have, so there is one candidate and one answer:

```swift
let post: (A.M.Mail.Guaranteed) -> Bool = actor.post(_:)
```

The expected error is the mismatch between the two function types. If `post(_:)` ever took a `Guaranteed`, the line would compile and the row would go red.

**Prevention.**
- Where a method has overloads, a must-not-compile row names it (`post(_:)`, `flowBegin(_:replyToken:value:_:)`) with an explicit type. It doesn't call it.
- Don't fix such a failure by swapping in the new error text: "missing argument label" would also match a typo in the row.
- Ask of every row: what change to the library would make this compile? That change must be the one the row guards against.
