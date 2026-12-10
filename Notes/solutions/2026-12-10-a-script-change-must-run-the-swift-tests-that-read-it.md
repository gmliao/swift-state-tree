---
title: "A script change must run the Swift tests that read the script: a draft's CI skips them, and a faked tool's output must match the new parsing"
module: scripts
date: 2026-12-10
problem_type: testing_practice
component: check-turns-inlinable
symptoms:
  - "a scripts-only draft passes its checks, then a Swift test fails on the train"
  - "InlinableCheckScriptTests: Expectation failed: missing == required"
  - "a test that extracts a shell function and fakes nm or swift breaks after the script changes"
root_cause: swift_tests_extract_script_functions_and_fake_tool_output_in_the_old_format
resolution_type: established_pattern
severity: medium
tags:
  - scripts
  - testing
  - ci
  - draft
related:
  - "#1105"
  - "#1228"
  - "#1232"
---

**Problem.** #1228 changed `scripts/check-turns-inlinable.sh` so it reads only defined text symbols (`nm -B`, then an awk filter on `address T name`) and moved the matcher into helper functions that `missing_in` calls. `Tests/SwiftStateTurnsTests/InlinableCheckScriptTests.swift` builds a harness from that script: it cuts the source from `missing_in() {` onward and fakes `nm` with a one-word line. After the change the cut left out the new helpers, and the awk filter dropped the fake's line, so the lookalike case failed. The draft's checks were green because a draft's CI doesn't build Swift. The script's own end-to-end run and the shell self-tests passed too: neither runs the Swift test. The failure showed up first in train #1232, on Linux.

**Fix.** The harness now cuts from `defined_text_symbols() {`, and its fake `nm` prints `nm -B` lines: one defined `T` symbol and one undefined `U` line, which must be dropped. The lookalike case was checked red first: with the type pattern's `^…$` anchors removed, the test fails on `missing == required + "\n"`. With the anchors back, it passes.

**Prevention.** Before pushing a change to a script, find the tests that read it, `git grep -l '<script path>' -- Tests`, and run them with `swift test --filter`, even when the pull request touches only scripts. When such a test fakes a tool (`nm`, `swift`, `grep`), its fake output must use the format the script now parses, and the cut it takes from the script must include every function the extracted code calls.
