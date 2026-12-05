---
title: "A workflow that parses as YAML can hold a run block that bash can't parse"
module: .github/workflows
date: 2026-12-05
problem_type: tooling_trap
component: ci-workflows
symptoms:
  - "the workflow file parses, ShellCheck passes, and the step fails with \"syntax error near unexpected token\" when it runs"
  - "a grep -qF pattern holding a test name with its own double quotes"
root_cause: yaml_parse_and_shellcheck_do_not_check_the_shell_inside_run_blocks
resolution_type: code_fix
severity: medium
tags:
  - ci
  - shell
  - quoting
  - github-actions
related:
  - "#1094"
  - "2026-11-08-early-exit-reader-under-pipefail.md"
---

# A workflow that parses as YAML can hold a run block that bash can't parse

## Problem

#1094's first head added checks that a wall-clock test ran its parameterized cases:

```bash
if [ "$status" = 0 ] && ! grep -qF "✔ Test "A timer started beside a self-rescheduling chain stops it before the chain's cap" with 4 test cases passed" "$log"; then
```

Both workflow files parsed, and the pre-push checks passed. `bash -n` on the four `run:` blocks failed with "syntax error near unexpected token `('". The step would have failed on every runner that reached it, after the build and tests, so the failure would have shown only in a full CI run.

## Root cause

The test name holds double quotes, which close the pattern's own quotes early. The apostrophe in "chain's" then opens a single-quoted string that runs on to a later line.

Nothing before CI read the shell inside a `run:` block:
- a YAML parse sees the block as one string;
- ShellCheck runs on tracked script files, not on workflow blocks;
- the pipefail-reader test (`deep-research/test_pipefail_readers.py`) reads the blocks, but splits them into words line by line and skips a line it can't split.

## Fix

- The check puts the name in a variable and escapes only the pattern's quotes: `name="…"`, then `grep -qF "Test \"$name\" with 4 test cases passed" "$log.clean"`, as an older check in the same workflow does.
- `deep-research/test_workflow_bash_syntax.py` runs `bash -n` on every `run:` block that GitHub runs with bash or sh. It picks blocks by the same effective-shell rule as the pipefail-reader test, and reuses its workflow reader. CI runs it with the other deep-research tests, and `scripts/pre-push-checks.sh` runs it when a workflow changes. Run against #1094's first head, it reports all four failing blocks: three in `build-and-test.yml` and one in `build-and-test-windows.yml`.

## Prevention

- Build a quoted pattern from a variable when the text has quotes of its own. Don't nest the text's quotes inside the pattern's.
- A change that edits a workflow's shell gets `bash -n` before review, which the pre-push checks now run.
