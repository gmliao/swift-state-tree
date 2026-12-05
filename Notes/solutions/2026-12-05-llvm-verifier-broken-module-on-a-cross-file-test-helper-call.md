---
title: "A \"Broken module found\" crash on an older toolchain can hide an ordinary access-control error"
module: SwiftStateTreeTests
date: 2026-12-05
problem_type: gotcha
component: test-build
symptoms:
  - "error: fatal error encountered during compilation; please submit a bug report"
  - "note: Broken module found, compilation aborted!"
  - "Running pass \"verify\" on module \".../KeeperCorePathTests.o\""
  - "function must be declared private or fileprivate because its result uses a private type"
root_cause: internal_function_returning_a_private_type_undiagnosed_on_6_4_2
resolution_type: established_pattern
severity: low
tags:
  - toolchain
  - compiler-crash
  - llvm
  - access-control
  - test-build
related:
  - "#953"
---

## Problem

During #953 step 5, a new test (`subNanosecondFreezeBudgetParks`) sat in `KeeperCorePathTests.swift`. It called three helpers from `KeeperCoreDifferentialTests.swift`, `coreJoin`, `coreTicklessAction` and `coreDrain`, which had been changed from `private` to internal so the other file could reach them.

The debug build of `SwiftStateTreeTests` on Apple Swift 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1) didn't report a diagnostic. The compiler crashed instead:

```text
<unknown>:0: error: fatal error encountered during compilation; please submit a bug report (https://swift.org/contributing/#reporting-bugs)
<unknown>:0: note: Broken module found, compilation aborted!
4.	Running pass "verify" on module ".../SwiftStateTreeTests-p.build/Objects-normal/arm64/KeeperCorePathTests.o"
```

The crash names no source line.

## Root cause

The code was invalid. Two of the helpers, now internal, return types that are still `private` to their file: `coreJoin` returns `CoreDiffJoinResult` and `coreTicklessAction` returns `CoreDiffActionResult`.

The pinned toolchain, Swift 6.4.3 on Linux, diagnoses it. It built the same placement (scratch commit c11eddf6, debug and release) and reported ordinary errors:

```text
KeeperCoreDifferentialTests.swift:1350:6: error: function must be declared private or fileprivate because its result uses a private type
KeeperCoreDifferentialTests.swift:1432:6: error: function must be declared private or fileprivate because its result uses a private type
```

Apple Swift 6.4.2 missed the error and emitted IR that LLVM's module verifier rejected.

Two dead ends: rewriting the test's expressions (a `Duration` literal, an `#expect(await …)` shape) didn't change the crash. Moving the test into the helpers' file, with the helpers `private` again, built and passed.

## Fix

The test stays in the file that owns its helpers, which stay `private` (#953 step 5). If the test is moved later, make the helpers' result types internal along with the helpers. When `KeeperCoreDifferentialTests` is deleted and its fixtures move, the 0.5 ns test moves with them.

## Prevention

- When an older local toolchain crashes with "Broken module found", build the same code on the pinned toolchain (CI or a cloud job) before you look further. A newer compiler may diagnose an ordinary error that the older one crashes on.
- To make a helper visible to another file, check the access level of every type in its signature, not only the function's own.
