---
title: "A test that calls another file's helpers can crash the compiler's LLVM verifier (\"Broken module found\")"
module: SwiftStateTreeTests
date: 2026-12-05
problem_type: gotcha
component: test-build
symptoms:
  - "error: fatal error encountered during compilation; please submit a bug report"
  - "note: Broken module found, compilation aborted!"
  - "Running pass \"verify\" on module \".../KeeperCorePathTests.o\""
root_cause: compiler_llvm_verifier_crash_on_cross_file_call_shape
resolution_type: established_pattern
severity: low
tags:
  - toolchain
  - compiler-crash
  - llvm
  - test-build
related:
  - "#953"
---

## Problem

While #953 step 5 was being built, one new test (`subNanosecondFreezeBudgetParks`) sat in `KeeperCorePathTests.swift`. It called three helpers from `KeeperCoreDifferentialTests.swift` (`coreJoin`, `coreTicklessAction`, `coreDrain`), which had been made internal for it (from `private`). The debug build of the `SwiftStateTreeTests` target stopped with a compiler crash, not a diagnostic:

```text
<unknown>:0: error: fatal error encountered during compilation; please submit a bug report (https://swift.org/contributing/#reporting-bugs)
<unknown>:0: note: Broken module found, compilation aborted!
4.	Running pass "verify" on module ".../SwiftStateTreeTests-p.build/Objects-normal/arm64/KeeperCorePathTests.o"
```

The crash names no source line. The batch's other files compiled.

## Root cause

The compiler's IR for `KeeperCorePathTests.o` failed LLVM's module verifier. The trigger wasn't narrowed below "this test, in this file, calling those helpers across files":
- the same test body, moved into `KeeperCoreDifferentialTests.swift` next to the helpers (made `private` again), built and passed;
- rewriting the `Duration` literal (`.nanoseconds(1) / 2` to `Duration(secondsComponent:attosecondsComponent:)`) and the `#expect(await …)` shape didn't change the crash.

Seen on Apple Swift 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1) locally, debug build. The pinned CI toolchain, 6.4.3 on Linux, is unknown: a scratch branch with the cross-file placement is built there to find out. Until then, call this a crash seen on 6.4.2, not a confirmed toolchain bug.

## Fix

The test lives in the file that owns its helpers, and the helpers stay `private`. When `KeeperCoreDifferentialTests` is deleted and its fixtures move, the 0.5 ns test (`subNanosecondFreezeBudgetParks`) moves with them.

## Prevention

- A "Broken module found" crash names no line. Bisect by placement first: move the newest test next to the helpers it calls. Rewriting its expressions is the second step, not the first.
- Before calling it a toolchain bug, build the same placement on the pinned toolchain (CI or a cloud job). If it reproduces there, reduce it to a minimal repro for swiftlang/swift.
