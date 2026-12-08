---
title: "`sh -c` inside a pipefail script runs without pipefail: a failed producer passes as an empty result"
module: shell scripts (Benchmarks gate and run scripts, scripts/)
date: 2026-12-08
problem_type: tooling_trap
component: shell-pipelines
symptoms:
  - "a check over a pipeline's output passes although the producer failed"
  - "a share or count computed from the output is 0, and a 'below the limit' check passes on it"
root_cause: sh_is_dash_on_debian_and_ubuntu_and_a_new_shell_does_not_inherit_set_o_pipefail
resolution_type: code_fix
severity: medium
tags:
  - shell
  - pipefail
  - measurement
  - methodology
related:
  - "#1097"
  - "2026-11-08-early-exit-reader-under-pipefail.md"
---

# `sh -c` inside a pipefail script runs without pipefail: a failed producer passes as an empty result

## Problem

`Benchmarks/KeeperStepBench/gate.sh` runs under `set -euo pipefail`. Its metadata evidence ran
`sh -c "perf script ... | swift demangle"` and computed a share from the output. Review of #1097
PR C found that a failed or empty `perf script` passed: the pipeline's status was
`swift demangle`'s 0, the awk saw no samples and printed `0.00`, and the check `share < 1`
passed. The script's header promised the opposite: an empty parsed report stops the gate.

## Root cause

`sh` is dash on Debian and Ubuntu (the `swift:*-noble` images). `sh -c` starts a new shell; it
doesn't inherit the parent's `set -o pipefail`, and dash has no `pipefail` before version 0.5.11.
So the pipeline inside it reports only its last command's status. A computed ratio with a
`total > 0 ? … : 0` guard then turns "no input" into the best possible value.

## Fix

`bash -o pipefail -c "…"` for the nested pipeline, and the awk prints its sample total with the
share: the gate stops when the total is 0, and the evidence line names the total.

## Prevention

- Inside a pipefail script, don't nest a pipeline in `sh -c`; use `bash -o pipefail -c`, or run
  the pipeline in the script itself.
- A computed ratio or count that a check compares must also report its denominator, and the check
  must fail when the denominator is 0. "No data" must never read as "within the limit".
