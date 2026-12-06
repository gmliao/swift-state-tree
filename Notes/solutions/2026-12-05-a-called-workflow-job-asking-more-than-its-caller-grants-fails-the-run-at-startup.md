---
title: "A called workflow's job that asks for more permissions than its caller grants fails the whole run at startup, even when that job would skip"
module: CI (GitHub Actions)
date: 2026-12-05
problem_type: gotcha
component: nightly-workflow
symptoms:
  - "A scheduled Nightly run ends `startup_failure` with zero jobs; `gh run view` says only \"likely failed because of a workflow file issue\""
  - "The run page says: The nested job 'prose-gate' is requesting 'actions: write', but is only allowed 'actions: none'"
  - "The push and pull request runs of the called workflows stay green"
root_cause: reusable_workflow_job_permissions_are_checked_against_the_caller_grant_at_startup_regardless_of_if
resolution_type: config_fix_and_method_rule
severity: high
tags:
  - ci
  - github-actions
  - nightly
  - reusable-workflow
  - permissions
related:
  - "#1061"
  - "#1068"
  - "#1073"
---

**Problem.** The scheduled Nightly on main 7420cf03 (run 47461527279) ended `startup_failure` with no jobs. The last green scheduled run was aeaa6475. Every push and pull request run of `build-and-test.yml` and `e2e-tests.yml` in between was green.

**Root cause.** #1068 added a `prose-gate` job to both heavy workflows with job-level `permissions: { contents: read, actions: write }` (it cancels the runs of older pull request heads). `nightly.yml` calls both through `uses:` from jobs that set no `permissions:`, so they get the workflow's top-level `contents: read` and nothing else. A called workflow's jobs can get at most what the calling job grants, and GitHub checks each callee job's `permissions:` against that grant when the run starts: the `if:` doesn't count, so the `prose-gate` job, which always skips on a nightly call (`!inputs.full_matrix`), still failed the whole run. The callees' own push and pull request runs never go through that check (they aren't called), and a pull request runs the nightly only when it changes `nightly.yml` or `scripts/nightly-*.sh`, so nothing ran the combination before the scheduled run on main.

**Fix.** The nightly's `build-and-test` and `e2e` caller jobs grant `contents: read` and `actions: write`, with a comment saying the grant follows the callees' job permissions. Checked by a `workflow_dispatch` of the nightly on the fix branch reaching job start.

**Prevention.** Keep every job's `permissions:` in a workflow that has `on: workflow_call` within the grant of each job that calls it; find the callers with `grep -rn 'uses: ./.github/workflows/' .github/workflows/`. Widen a caller only for a scope the callee really needs, and scope the callee down when a caller grants a write scope: a calling job's grant reaches every callee job without its own `permissions:`, so give the callee a workflow-level `permissions:` (for example `contents: read`) and leave the wider scope on the one job that asks for it, as `build-and-test.yml` and `e2e-tests.yml` do since #1082. Since a pull request's own runs don't exercise the call, dispatch the caller on the branch (`gh workflow run nightly.yml --ref <branch>`) and see it start the called jobs before merging. For this run, `gh run view` printed only "likely failed because of a workflow file issue"; the run's web page carried the validation error quoted above. Since #1079, `scripts/check-workflow-permissions.py` (in `scripts/pre-push-checks.sh` and the lints job) fails a calling job whose grant is below any `permissions:` block of the workflow it calls, nested calls included, so the first rule no longer relies on memory; the dispatch still proves the run starts. Its reader is strict, and strict means refusing a near-miss, not skipping it: its first version skipped a job whose keys sat at another indent, or a quoted or spaced `permissions`/`uses` key, and so passed a call it never read (#1082 review). Its second version still took any `uses` value not starting with `./` as an external call and skipped it, so an anchored, tagged or folded local call passed unread (#1082 review, round 2). A line-based check refuses every form close to the one it reads (exit 2), gives every value it branches on an allowlisted shape, not only its keys, and pins each refusal with a self-test case.

**The verdict script, a second trap.** Once the nightly ran on this pull request, `scripts/pr-ci-status.sh` failed it: it exempted the gate jobs' skips by exact name (`prose-reuse`), but in a caller's run a called workflow's jobs are named `<calling job> / <job>` (`build-and-test / prose-gate`, `e2e / prose-reuse`), and those skip by design on a nightly call. The script now compares a job's bare name, the part after the last ` / `, against the gate jobs, and lets a called workflow's `prose-gate` skip (the run's own `prose-gate` still must run). Any rule that names a job must say whether it means the run's own job or a called one.
