# A prose-only push to a ready pull request reuses the previous head's full run (#1061)

Status: rev 1, plan only. CI and `scripts/` only; nothing under `Sources/` or `Tests/`.

## Problem

On a ready pull request, a push that changes only prose starts the full CI again, and the older head's heavy runs are cancelled before they finish. Example: #1037 went 3d21f931 → 0cbf1bd5 with a 13-line `Notes/plans` change, and lost its in-flight heavy runs. Each workflow's `concurrency` group is per pull request with `cancel-in-progress`, and `scripts/pr-ci-status.sh` judges only the newest head.

Wanted (from #1061): when the delta from the last head with a full run to the new head is prose only,
1. that head's heavy runs aren't cancelled;
2. the merge verdict accepts their pass, plus the new head's cheap checks, and names the head it reused.

A delta that touches anything else keeps today's behavior. Draft pull requests and pushes to `main` are out of scope.

## Probes

All Actions probes ran on draft #1064, opened from the throwaway branch `probe/1061-ci-reuse` at fee213b3, with no `ci:full` label. It is now closed and the branch deleted. The PR carried two probe workflows whose only work is a 6-minute `sleep`, so the repository's heavy jobs skipped (draft) and no Swift build ran. Pushes:
- A 68523a04 (code: `Tools/probe-1061/marker.txt`);
- B 18151dec (prose only: `Notes/probe-1061.md`);
- C cf84c1f8 (code).

**P1. Today's shape: a per-PR group, `cancel-in-progress`, and `paths-ignore` on `Notes/**`, `docs/**`, `**/*.md`.** A prose-only push still starts a run and cancels the older one:

```
04:01:45  47263248590 probe-1061 paths-ignore 18151dec in_progress     <- B started a run
          47263179024 probe-1061 paths-ignore 68523a04 completed cancelled  (at 04:00:18)
```

For `pull_request`, GitHub filters paths on the pull request's whole diff against its base, not on the push's delta. So `paths-ignore` only skips a pull request whose every file is prose. The heavy workflows already carry that filter, and it didn't help #1037. Ruled out: `paths-ignore` can't leave the older run alive, so a separate verdict can't rely on it.

**P2. A per-head group (`…-pr-<n>-<head sha>`, so no push cancels another head's run), plus a `gate` job that compares `before..head` and cancels the older heads' runs itself only when the delta isn't prose only.** The heavy job `needs: gate` and skips on a prose-only delta.

B, the prose-only push: the gate found the delta prose only, skipped B's heavy job, and A's run lived on.
```
gate  2026-12-04T04:00:09.9920720Z delta 68523a0460ab…..18151dec8fff…:
gate  2026-12-04T04:00:09.9921472Z Notes/probe-1061.md
gate  2026-12-04T04:00:09.9951083Z prose_only=true
04:01:45  47263248473 probe-1061 gate 18151dec completed success     (heavy skipped)
          47263179081 probe-1061 gate 68523a04 in_progress           <- A still running
```

C, the code push: the gate cancelled A's run.
```
2026-12-04T04:03:07.5925603Z delta 18151dec8fff…..cf84c1f8641c…:
2026-12-04T04:03:07.5926498Z Tools/probe-1061/marker.txt
2026-12-04T04:03:07.5946294Z prose_only=false
2026-12-04T04:03:08.3728411Z cancel run 47263179081
A gate run: completed cancelled 2026-12-04T04:03:24Z
  job gate: completed success 2026-12-04T03:59:43Z
  job heavy: completed cancelled 2026-12-04T04:03:23Z
```

P2 does what (a) asks. The job needed `permissions: actions: write` for `gh run cancel` with `GITHUB_TOKEN`. The older run keeps going for the gate's ~15 s before the cancel lands.

**P3. Which `.md` files aren't prose: tests or builds read them.** Searched for `.md` paths in Tests, Sources and Examples, plus `.md` files inside a DocC catalog:

```
Tests/SwiftStateTreeNIOTests/ResolverDocExamplesTests.swift:117:  for page in ["docs/core/resolver.md", "docs/core/resolver.zh-TW.md"] {
Tests/SwiftStateTurnsTests/WorkedExampleTests.swift:177/179:  *.docc/*.md + docs/turns/README.md, README.zh-TW.md
== .md under a .docc: 4   (Sources/SwiftStateTurns/SwiftStateTurns.docc/…)
```

Swift tests compare these against code, and only the heavy jobs run those tests. `scripts/check-turns-doc-blocks.py`, the cheap stand-in for the turns pages, runs in `pre-push-checks.sh` but in no CI job. So these files are not prose here. `Package.swift` excludes the `Sources/**/README.md` files from the build, so they are prose.

**P4. Which checks the new head still needs.**
- `Notes/plans/**` is checked by the Plan index workflow (`plan-index`, `plan-probes`). Its own `pull_request` paths start it on the new head, with `BEFORE` set to the push's `before`.
- `Notes/solutions/**` is checked by the cheap `lints` job of Swift Build & Test (`lint-lessons`, the solutions index). Its `if` has no draft or heavy condition, so it runs on the new head whatever the gate decides.

Nothing more is needed. These are cheap checks the verdict already reads on the head.

**P5. Proving the delta: #1037's real push, a merge of `main` in between, and a force push.** The real push:

```
E=3d21f931 H=0cbf1bd5   ancestor: yes   merges in E..H: 0
files: Notes/plans/2026-12-03-k2-2-4d-5-cutover.md
runs on E: Swift Build & Test / Windows / Differential harness / E2E: completed cancelled, prs=[]
```

In a scratch worktree in sst-dev64: E, then a merge of `origin/main`, then H with one `Notes/` file:

```
ancestor E of H: yes
merges in E..H: 1
two-dot diff E..H: Notes/probe.md, … Sources/SwiftStateTree/Runtime/LandKeeper.swift, … scripts/lint-turns.sh
-- force push: ancestor X of E: no
```

Three conclusions:
- A merge of `main` brings `main`'s files into `E..H`. Even when `main`'s side happens to be prose only, the tree under test has changed. So the rule is: E must be an ancestor of H, and `E..H` must contain no merge commit. Both are cheap and exact.
- A force push fails the ancestor test.
- The runs API listed #1037's runs with `pull_requests: []`. So the earlier head's runs are found by `head_sha`, as `pr-ci-status.sh` already finds the head's own unlisted runs, not through the pull request link.

## Design

### Prose set: one file, read by both sides

`scripts/ci-prose-paths.txt` holds the set, in this order:
1. Include `Notes/**`, `docs/**`, `**/*.md`.
2. Exclude `**/*.docc/**`, `docs/core/resolver*.md`, `docs/turns/README*.md` (P3).

A path is prose if it matches an include and no exclude. Two readers:
- the gate script;
- `pr-ci-status.sh`.

A cheap check, run in `lints` and in `pre-push-checks.sh`, keeps the exclude list complete. It greps `Tests/`, `Sources/` and `Examples/` for string literals ending in `.md`, and fails on one the list doesn't exclude. A new doc test then can't silently make its page "prose".

### The gate in each heavy workflow

This covers the five workflows with a `full-ci` job that run on `pull_request`:
- Swift Build & Test;
- Windows;
- E2E;
- Differential harness;
- Autobahn.

`nightly.yml` keeps its own shape.

1. **Concurrency.** For a `pull_request` event that today joins `pr-<n>`, the group becomes `pr-<n>-<head sha>`. The non-PR branches of each expression, and the ones for a label other than `ci:full`, stay as they are. A second event on the same head (`ready_for_review` after `synchronize`, or a `ci:full` label) still replaces that head's run.
2. **A `prose-gate` job.** It is cheap, runs first, has job-level `permissions: actions: write`, checks out the head with full history, and runs `scripts/ci-prose-gate.sh`:
   - `prose_only=true` only when all of these hold:
     - the event is `synchronize` with a `before`;
     - `before` is an ancestor of the head;
     - `before..head` has no merge commit;
     - every changed file is prose.
   - Otherwise (`opened`, `reopened`, `ready_for_review`, `labeled`, a force push, a merge, a code file) it cancels this workflow's runs that are not completed, belong to the same pull request (by branch), and have another head SHA. Then it reports `prose_only=false`.
   - It cancels only its own workflow's runs (`--workflow <file>`), so each workflow handles its own. The check is per push (`before`), so a chain of prose pushes keeps the last full head's runs alive, and the first code push after them cancels them all.
3. **The heavy jobs and `full-ci`** gain `needs: prose-gate`, and `&& needs.prose-gate.outputs.prose_only != 'true'` in their existing `if`. On a prose-only head, `full-ci` skips, so the head has a run whose full CI skipped, which the verdict resolves below.

A cancel that fails (for example a fork's read-only token; this repository takes none today) fails the gate. The heavy jobs then don't start, and the verdict is "not passed". It fails loudly, never silently.

### The verdict in `pr-ci-status.sh`

For each heavy workflow, where the head's newest run has `full-ci` skipped, its `prose-gate` job succeeded, and the pull request is ready:
1. List this workflow's `pull_request` runs for the head branch, newest first, with a full run (`full-ci` success). Take the newest head E that is an ancestor of H, has no merge in `E..H`, and whose `git diff --name-only E H` is all prose. It fetches E and H if needed, and refuses with "couldn't judge" if it can't.
2. Judge E's run by today's rules:
   - in progress → 3;
   - a failure → 1;
   - every heavy job succeeded → pass.
3. Print the reuse: `PASS <workflow>: reused E <sha> (prose-only delta, N files)`.

The cheap workflows (and the cheap jobs of the head's own run) are judged on H as today. Exit 0 names every reused head. The squash merge still pins H (`--match-head-commit`). Its tree differs from E's only in prose.

What this doesn't change: a `pull_request` run tests the merge of its head with the base at the time, so E's run tested E with an older `main`. That is today's property for any head whose run finished before `main` moved, and this plan doesn't widen it beyond prose.

### Tests

- `scripts/ci-prose-gate.sh --self-test` uses a temporary git repository to cover:
  - prose only;
  - one code file;
  - a `.docc` file;
  - `docs/turns/README.md`;
  - a merge of the base;
  - a non-ancestor `before` (force push);
  - no `before`.
- `pr-ci-status.sh` gets new self-test fixtures:
  - reuse accepted;
  - E's run still in progress (3);
  - E's run failed (1);
  - code in `E..H` (1, today's "skipped the full CI");
  - a merge in `E..H` (1);
  - no earlier full run (1);
  - several prose pushes in a row (the oldest full head reused).
- The exclude-list lint gets a fixture with an unlisted `.md` literal.
- After merge, the first ready pull request that takes a prose-only push is checked by hand: its older runs stay alive, and the verdict prints the reuse line.

## Steps

One PR, with commits in this order:
1. the prose list and its lint;
2. `ci-prose-gate.sh` and its self-test;
3. the five workflows;
4. `pr-ci-status.sh` and its fixtures;
5. AGENTS.md, CLAUDE.md and the draft-gate comments updated to say a prose-only push reuses the previous full run.

## Questions

- Q1: should `deep-research/**` data files (JSON, CSV) count as prose? This plan says no: they aren't `.md`, and some feed `regenerate.py --check`.
- Q2: should Autobahn take the gate, or keep cancelling? It is path-filtered to transport sources, so a prose-only push to a pull request that triggers it is rare. This plan gives it the gate, for one rule everywhere.
