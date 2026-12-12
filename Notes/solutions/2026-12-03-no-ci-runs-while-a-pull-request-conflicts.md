---
title: "A pull request that conflicts gets no CI runs: a local merge-tree can merge an index GitHub can't"
module: CI (GitHub Actions)
date: 2026-12-03
problem_type: gotcha
component: pull-request-ci
symptoms:
  - "A pull request shows no checks at all after a push, and nothing is queued"
  - "A close and reopen, or an empty commit, starts no workflow either"
  - "`git merge-tree` against main reports a clean merge, yet GitHub shows the pull request as conflicting"
root_cause: github_runs_no_pull_request_workflow_while_the_merge_conflicts_and_ignores_the_union_driver
resolution_type: tool_fix_and_method_rule
severity: medium
tags:
  - ci
  - github-actions
  - merge-conflict
  - gitattributes
  - solutions-index
related:
  - "#1029"
---

**Problem.** #1029 sat for 25 minutes with zero workflow runs. A push, a close and reopen, and an empty commit each started nothing.

Seen again on 2026-12-12, on #1361, in the plan index (`Notes/plans/README.md`): `git merge-tree` against main was clean, GitHub showed the pull request as conflicting, and the rebase duplicated two rows, which `scripts/check-plan-index.sh` then failed on.

**Root cause.** GitHub starts no `pull_request` workflow while the pull request can't be merged into its base: a `pull_request` run checks out the merge commit, and a conflicting pull request has none. The conflict was in rows of the solutions index (`Notes/solutions/README.md`). Locally the merge was clean, because `.gitattributes` gives that file the union merge driver and `git merge` / `git merge-tree` apply it. GitHub's mergeability check doesn't, so GitHub saw a conflict that no local command showed.

**Fix.** Merge main into the branch, run `scripts/solutions-index.py` (or `scripts/check-plan-index.sh` for the plan index) on the merged result, commit and push. `scripts/pr-ci-status.sh` now reads the pull request's `mergeable` / `mergeable_state` first and exits 1 with "no CI runs while the PR conflicts: merge main". Its self-test has a fixture for it. A `mergeable: null` (GitHub still computing) isn't read as a conflict; the runs decide.

**Prevention.** When a pull request has no runs at all, check `gh pr view <n> --json mergeable,mergeStateStatus` before pushing again. Don't trust a local clean merge for a file with a custom merge driver (`merge=union` here). The merge verdict is `scripts/pr-ci-status.sh`, never an empty `gh pr checks`.
