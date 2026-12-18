---
title: "A disassembly check that greps demangled names must anchor on the branch target, not a substring of the line"
module: SwiftStateTurns
date: 2026-12-18
problem_type: gotcha
component: specialization-check
symptoms:
  - "check-turns-inlinable: FAILED: direct branch to a generic query entry"
  - "objdump shows calls to `merged $defer #1 <A where A: TurnActor>() -> () in ...receiveAndQuery(...)` from functions that never call receiveAndQuery"
root_cause: a_whole_line_pattern_matched_another_functions_name_inside_a_merged_helpers_symbol
resolution_type: tool_fix_and_method_rule
severity: medium
tags:
  - specialization
  - symbols
  - ci
  - checks
related:
  - "#1694"
  - "#1671"
---

**Problem.** #1694 (0a) gave every turn entry function the same `defer { endEntryIfOpen() }`, `receiveAndQuery` included. Its full CI then failed the release specialization check (`scripts/check-turns-inlinable.sh`, the #1671 leg): "direct branch to a generic query entry". No code called the generic query entry.

**Root cause.** Each `defer` compiles to a `$defer` helper. The helpers were identical, so the optimizer merged them into one symbol, which kept one of the original names: `merged $defer #1 <A where A: TurnActor>() -> () in (extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(…)`. The generic bodies of `continueBatch`, `complete`, `timerWoke`, `fireDeadline` and `gateReturned` call that helper. The check grepped the whole demangled line for `(extension in SwiftStateTurns):…receiveAndQuery(` after a space or `<`, so it found the entry's name after the helper's `in` and read each call as a branch to the entry.

**Fix.** The check now reads each branch line's target operand: the text inside `<…>` after the address (objdump), or the operand after the mnemonic (otool). It anchors the entry's name at the start of that operand, so a `generic specialization <…> of …` target no longer needs its own exclusion. A fixture of both forms runs before the scan and with `--self-test`: a merged-`$defer` target and a specialization target pass, and a direct branch to the generic `receiveAndQuery` or `checkedQuery` fails. Under the old pattern the two merged-`$defer` fixtures fail. The turn core is unchanged: moving `receiveAndQuery`'s `defer` elsewhere would only have dodged a name the optimizer happened to pick.

**Prevention.**
- A disassembly check that greps demangled names anchors on the branch's target operand, never on a substring of the line. Merged and outlined helpers (`merged $defer`, `merged … closure`, `outlined …`) carry other functions' names after `in`.
- Keep fixtures for the check's own pattern in each disassembler's form, with a near miss beside every hit, and run them in the check.
- To debug such a check, list each matching branch with its enclosing function: `objdump -d | awk '/^[0-9a-f]+ <.*>:$/ { fn = $0 } /call|jmp|bl / && /checkedQuery|receiveAndQuery/ { print fn " :: " $0 }' | swift demangle --compact`.
