# A prose-only push to a ready pull request reuses the previous head's full run (#1061)

Status: rev 3, plan only. CI and `scripts/` only; nothing under `Sources/` or `Tests/` except the annotations in step 1.

- Rev 1 got NOT GO from Review-2 (review 6183075756): 1 must-fix, 5 shoulds, 3 nits.
- Rev 2 makes these changes:
  - **Must-fix:** renames count both paths (P6), on both sides.
  - The gate reads the compare API, not a checkout (P7).
  - The gate skips a label event other than `ci:full`.
  - It cancels only runs created before its own run, and a re-run cancels nothing.
  - A fork keeps today's per-PR group, and the verdict refuses reuse for a fork.
  - The `.md` lint requires an annotation on every reader.
  - A workflow with no run on `before` doesn't skip.
  - Today's filter is described correctly.
  - Assumptions are marked as such.
- Rev 2 got NOT GO from Review-2 (review 6183145503): 1 must-fix, 1 should, 2 nits.
- Rev 3 makes these changes:
  - **Must-fix:** the verdict reads the prose list at the pull request's base, and a change in `E...H` to the list, the gate script, the lint, a workflow or `pr-ci-status.sh` is never prose.
  - The compare API's silent caps are spelled out: 300 files means at the limit, and fewer commits than `total_commits` means past it (P8).
  - The cancel rule skips descendants of this head.
  - The lint walks tracked files only, and covers every `Package.swift`.
- Rev 3 got a GO from Review-2 (review 6183224637), with 1 should and 2 nits, all folded in:
  - the verdict runs from main's copy of `pr-ci-status.sh`, documented in step 5;
  - the gate reads the list at the base too;
  - the guarded-path check counts `previous_filename`.

## Problem

On a ready pull request, a push that changes only prose starts the full CI again, and the older head's heavy runs are cancelled before they finish. Example: #1037 went 3d21f931 → 0cbf1bd5 with a 13-line `Notes/plans` change, and lost its in-flight heavy runs. Each workflow's `concurrency` group is per pull request with `cancel-in-progress`, and `scripts/pr-ci-status.sh` judges only the newest head.

Wanted (from #1061): when the delta from the last head with a full run to the new head is prose only,
1. that head's heavy runs aren't cancelled;
2. the merge verdict accepts their pass, plus the new head's cheap checks, and names the head it reused.

A delta that touches anything else keeps today's behavior. Draft pull requests and pushes to `main` are out of scope.

## Probes

Unless a probe says otherwise, the Actions probes ran on draft #1064, opened from the throwaway branch `probe/1061-ci-reuse` at fee213b3, with no `ci:full` label. It is now closed and the branch deleted. The PR carried two probe workflows whose only work is a 6-minute `sleep`, so the repository's heavy jobs skipped (draft) and no Swift build ran. Pushes:
- A 68523a04 (code: `Tools/probe-1061/marker.txt`);
- B 18151dec (prose only: `Notes/probe-1061.md`);
- C cf84c1f8 (code).

**P1. A per-PR group, `cancel-in-progress`, and `paths-ignore`.** The heavy workflows today ignore `'*.md'`, which GitHub reads as root files only (`*` stops at `/`), plus `docs/**` and `Notes/**`. The probe used the wider `Notes/**`, `docs/**` and `**/*.md`. Even so, a prose-only push still starts a run and cancels the older one:

```
04:01:45  47263248590 probe-1061 paths-ignore 18151dec in_progress     <- B started a run
          47263179024 probe-1061 paths-ignore 68523a04 completed cancelled  (at 04:00:18)
```

For `pull_request`, GitHub filters paths on the pull request's whole diff against its base, not on the push's delta. So `paths-ignore` only skips a pull request whose every file is ignored. Ruled out.

**P2. A per-head group (`…-pr-<n>-<head sha>`), plus a `gate` job that cancels the older heads' runs only when the delta isn't prose only.** The heavy job `needs: gate` and skips on a prose-only delta.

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

For `gh run cancel` with `GITHUB_TOKEN`, the job declared `permissions: actions: write`. The older run keeps going for the gate's ~15 s before the cancel lands.

**P3. Which `.md` files tests or builds read.** Searched for `.md` paths in Tests, Sources and Examples, plus `.md` files inside a DocC catalog:

```
Tests/SwiftStateTreeNIOTests/ResolverDocExamplesTests.swift:117:  for page in ["docs/core/resolver.md", "docs/core/resolver.zh-TW.md"] {
Tests/SwiftStateTurnsTests/WorkedExampleTests.swift:177/179:  *.docc/*.md + docs/turns/README.md, README.zh-TW.md
== .md under a .docc: 4   (Sources/SwiftStateTurns/SwiftStateTurns.docc/…)
```

Swift tests compare these against code, and only the heavy jobs run them. So they are not prose. `Package.swift` excludes the `Sources/**/README.md` files from the build, and Review-2 checked that removing one is only a warning, so they are prose. The search above is a pattern match, and it misses a computed path (`hasSuffix(".md")`, `"docs/turns/\($0)"`). That is why the lint in the design requires an annotation rather than matching a pattern.

**P4. Which checks the new head still needs.**
- `Notes/plans/**` is checked by the Plan index workflow (`plan-index`, `plan-probes`). Its own `pull_request` paths start it on the new head, with `BEFORE` set to the push's `before`.
- `Notes/solutions/**` is checked by the cheap `lints` job of Swift Build & Test. Its `if` (build-and-test.yml:481) has no draft or heavy condition, so it runs on the new head whatever the gate decides.

Nothing more is needed.

**P5. Merges and force pushes.**

#1037's real push:
```
E=3d21f931 H=0cbf1bd5   ancestor: yes   merges in E..H: 0
files: Notes/plans/2026-12-03-k2-2-4d-5-cutover.md
runs on E: Swift Build & Test / Windows / Differential harness / E2E: completed cancelled, prs=[]
```

In a scratch worktree in a Linux container: E, then a merge of `origin/main`, then H with one `Notes/` file:
```
ancestor E of H: yes
merges in E..H: 1
two-dot diff E..H: Notes/probe.md, … Sources/SwiftStateTree/Runtime/LandKeeper.swift, … scripts/lint-turns.sh
-- force push: ancestor X of E: no
```

Three conclusions:
- A merge of `main` changes the tree under test, so `E..H` must contain no merge commit.
- A force push fails the ancestor test.
- Runs list `pull_requests: []`, so earlier runs are found by head SHA.

**P6. Renames hide their source path (Review-2's must-fix, reproduced).** A temporary repository, `git mv Sources/A/Code.swift Notes/Code.md`:

```
name-only:
Notes/Code.md
-c diff.renames=false --no-renames --name-only:
Notes/Code.md
Sources/A/Code.swift
--name-status (renames on):
R100	Sources/A/Code.swift	Notes/Code.md
```

The delta's path list must include both sides of every rename or copy.

**P7. The compare API instead of a checkout** (`repos/{o}/{r}/compare/{base}...{head}`). Read-only calls on this repository's history:

```
== 3d21f931...0cbf1bd5 (#1037's push)
status=ahead ahead_by=1 behind_by=0 total_commits=1
commit 0cbf1bd5 parents=1
file modified Notes/plans/2026-12-03-k2-2-4d-5-cutover.md prev=-
== 41986e9b~1...41986e9b (a rename)
status=ahead
file renamed Tests/…/join-during-writer-backlog.inturn.json.tick.json prev=Tests/…/join-during-sync-cycle-inturn.inturn.json.tick.json
== c0e72b59...aeaa6475 (siblings, not an ancestor)
status=behind ahead_by=0 behind_by=2
== 2344d21b^1...2344d21b (a merge in range)
status=ahead total_commits=3 files=25
merge commit 2344d21b parents=2
```

One call gives all four facts:
- `status == "ahead"` (or `identical`) means `base` is an ancestor of `head`;
- a commit with two parents is a merge;
- `files[].filename` and `files[].previous_filename` give both sides of a rename;
- `files[].status` gives each file's change.

The documented limits are 250 commits and 300 files. Past either limit, or on any API error, the delta counts as non-prose. P8 shows how to tell "past the limit".

**P8. The compare API truncates silently** (Review-2's check, reproduced):

```
== dd904ef2...main
total_commits=500 commits=250 files=300 keys=ahead_by,base_commit,behind_by,commits,diff_url,files,html_url,merge_base_commit,patch_url,permalink_url,status,total_commits,url
```

The response has no file total, and the list stops at exactly 300. Commits stop at 250, but `total_commits` gives the real count. So the rules are:
- `len(files) >= 300` is at the limit, and counts as non-prose;
- `len(commits) < total_commits` is past the commit limit, so the merge check can't see every commit, and that counts as non-prose too.

**Assumptions, not probed.** The post-merge check (Tests) verifies them:
- a second event on the same head (`ready_for_review` after `synchronize`, a `ci:full` label) replaces that head's run in its per-head group, as it does in today's per-PR group;
- a fork's token is read-only, so `actions: write` is downgraded. The design no longer depends on this: forks keep today's group and never cancel.

Probes: a32083ab (rev 3's GO follow-ups) is prose only and adds no new probe. The implementation gives the main-copy WARN, the gate's list read at the base, and the `previous_filename` guard their own fixtures (Tests).

## Design

### Prose set: one file, read by both sides

`scripts/ci-prose-paths.txt` holds the set, in this order:
1. Include `Notes/**`, `docs/**`, `**/*.md`.
2. Exclude `**/*.docc/**`, `docs/core/resolver*.md`, `docs/turns/README*.md` (P3).

A path is prose if it matches an include and no exclude. A delta is prose only when every path in it is prose, counting both sides of a rename or copy (P6). The gate and `pr-ci-status.sh` both read the list. Both compute the delta from the compare API (P7, with P8's limits), so they can't disagree on renames.

**Which revision of the policy judges a delta.** A pull request can edit the list, the gate or the verdict in the same change that edits code. Suppose H widens the includes to `Sources/**` and also changes Swift code. A list read at H would call every path prose, including the list itself.

The gate runs the pull request's own workflow and script, so it can't guard against this. The verdict is the guard, and it never reads its policy from the input it judges:
- `pr-ci-status.sh` reads `scripts/ci-prose-paths.txt` at `pull_request.base.sha`, through the contents API. It already reads unchanged workflow files at the base the same way. It never reads the list from its local checkout or from H.
- A fixed set of **guarded paths** is never prose, whatever any version of the list says. This set is written in `pr-ci-status.sh` itself, not in the list:
  - `scripts/ci-prose-paths.txt`;
  - `scripts/ci-prose-gate.sh`;
  - the reader lint;
  - `.github/workflows/**`;
  - `scripts/pr-ci-status.sh`.

  A change to any of them in `E...H` makes the delta non-prose. A rename counts if either side of it is guarded: `filename` and `previous_filename` both count, as in the prose check (P6). The gate applies the same guarded set, so an honest pull request gets a full run instead of a verdict of 1. A dishonest gate (one the pull request rewrote) can at most skip its own heavy jobs, which the verdict then refuses to cover.

The first pull request that adds the list has none at its base. The verdict then reuses nothing, so the pull request that introduces this feature runs in full.

**The reader lint.** It runs in `lints` and in `pre-push-checks.sh`. It walks **tracked files only** (`git ls-files`, or `git grep`). A filesystem walk would enter the gitignored `Examples/*/.build/checkouts`, whose dependencies carry many `.md` literals. It flags every line in `Tests/`, `Sources/`, `Examples/`, **every `Package.swift`** (a future `resources: [.copy("….md")]` makes a `.md` file a build input) and the TypeScript test trees (`sdk/ts`, `Tools/CLI`, `Examples/*/WebClient`) that contains:
- a `".md"` literal, or
- an `"md"` literal (`pathExtension == "md"`), or
- a string ending in `.md`.

A flagged line passes only with an annotation that settles it:
- `// ci-prose: <an exclude from the list>`, which must name an exclude that exists in the file;
- or `// ci-prose: not read`, for a literal that names no file the code opens. An example is `Package.swift`-style excludes in an example package.

Step 1 annotates today's readers: `WorkedExampleTests.swift:177` and `:179` name `**/*.docc/**` and `docs/turns/README*.md`, and `ResolverDocExamplesTests.swift:117` names `docs/core/resolver*.md`. A new reader then needs a decision, not a pattern match.

### The gate in each heavy workflow

This covers the five workflows with a `full-ci` job that run on `pull_request`:
- Swift Build & Test;
- Windows;
- E2E;
- Differential harness;
- Autobahn.

`nightly.yml` keeps its own shape.

1. **Concurrency.**
   - For a same-repository `pull_request` event that today joins `pr-<n>`, the group becomes `pr-<n>-<head sha>`.
   - A fork's pull request (`head.repo.full_name != github.repository`) keeps `pr-<n>`. That is today's behavior: the new push cancels the older run.
   - The non-PR branches of each expression, and the ones for a label other than `ci:full`, stay as they are.
2. **A `prose-gate` job.** It is cheap, runs on `ubuntu-22.04` (in the Windows workflow too), has job-level `permissions: actions: write`, and needs no checkout of history: it fetches only `scripts/ci-prose-gate.sh` and `scripts/ci-prose-paths.txt`. It reads the list **at `github.event.pull_request.base.sha`**, as the verdict does. Otherwise a PR that changed the list in a commit before E would make the gate skip a delta the verdict won't cover.
   - **Its `if`** is the cheap jobs' label rule, `github.event.action != 'labeled' || github.event.label.name == 'ci:full'`. A label other than `ci:full` skips the gate, which then cancels nothing. The heavy jobs skip with it, as today.
   - **`prose_only=true`** only when all of these hold:
     - the event is `synchronize` with a `before`;
     - the pull request is from this repository;
     - compare `before...head` is `ahead`, within its limits (P8), has no merge commit, touches no guarded path, and every path is prose;
     - **this workflow has a `pull_request` run on `before`** whose `full-ci` succeeded or is in progress, or whose own gate reported prose only. A workflow that a prose file newly triggers (Autobahn's `paths` include `scripts/autobahn/**`, so `scripts/autobahn/README.md` would start its first run) gets a full run, not a skip with nothing to reuse.
   - **Otherwise** it reports `prose_only=false` and, for a same-repository pull request, cancels this workflow's runs on the branch that:
     - are not completed;
     - have another head SHA;
     - were **created before this run**;
     - have a head that **isn't a descendant of this head**. One compare per candidate. This holds even if GitHub created the runs out of push order, for example C's run before B's.
   - It never cancels a newer run. Two cases:
     - With quick pushes B (code) then C (prose), B's gate may run after C's run starts. It cancels A, but not C.
     - A re-run (`github.run_attempt > 1`) cancels nothing. "Re-run all jobs" on an old head keeps its original payload, and the newer runs belong to the newer heads.

     Review-2 also suggested "cancel nothing when this head is no longer the pull request's head". With B then C, though, that leaves A's older code run alive, because C's prose gate cancels nothing. The created-before rule covers both of Review-2's cases without that gap.
   - It cancels only its own workflow's runs (`--workflow <file>`). The check is per push (`before`), so a chain of prose pushes keeps the last full head's runs alive, and the first code push after them cancels them all.
3. **The heavy jobs and `full-ci`** gain `needs: prose-gate`, and `&& needs.prose-gate.outputs.prose_only != 'true'` in their existing `if`. On a prose-only head, `full-ci` skips, so the head has a run whose full CI skipped, which the verdict resolves below.

### The verdict in `pr-ci-status.sh`

For each heavy workflow, where the head's newest run has `full-ci` skipped, its `prose-gate` job succeeded, and the pull request is ready:
1. Refuse reuse for a fork's pull request: it is judged as today.
2. List this workflow's `pull_request` runs on the head branch, newest first, with a full run (`full-ci` success or in progress). Take the newest head E for which compare `E...H`:
   - is `ahead`;
   - is within P8's limits;
   - has no merge;
   - touches no guarded path;
   - and is all prose by the list **at `pull_request.base.sha`**, counting both sides of renames.

   The verdict reads neither the list nor the guarded set from H, nor from its local checkout.
3. If no such E exists, report "not passed: no earlier full run to reuse; label `ci:full` to run it on this head". A newly triggered workflow normally gets a full run from the gate. This message covers what is left.
4. Judge E's run by today's rules:
   - in progress → 3;
   - a failure → 1;
   - every heavy job succeeded → pass.
5. Print the reuse: `PASS <workflow>: reused E <sha> (prose-only delta, N files)`.

The cheap workflows (and the cheap jobs of the head's own run) are judged on H as today. Exit 0 names every reused head. The squash merge still pins H (`--match-head-commit`). Its tree differs from E's only in prose.

What this doesn't change: a `pull_request` run tests the merge of its head with the base at the time, so E's run tested E with an older `main`. That is today's property for any head whose run finished before `main` moved, and this plan doesn't widen it beyond prose.

### Tests

**`scripts/ci-prose-gate.sh --self-test`** runs on recorded compare and runs-API fixtures. It needs no network. Its cases:
- prose only;
- one code file;
- a `.docc` file;
- `docs/turns/README.md`;
- **a rename from `Sources/…swift` to `Notes/….md`**;
- a merge in range;
- `behind` or `diverged` (force push);
- the limits: exactly 300 files (non-prose); exactly 250 commits with `total_commits` 251 (non-prose); 299 files and 250 commits of 250 (judged);
- a guarded path in the delta (the list, the gate script, a workflow): non-prose;
- an API error;
- no `before`;
- a label other than `ci:full` (gate skipped);
- `ci:full` (gate runs, cancels);
- a fork (no cancel, `prose_only=false`);
- no run of this workflow on `before` (full run);
- the cancel set:
  - an older run is cancelled;
  - a newer run is kept;
  - a run whose head is a descendant of this head is kept, even if it was created first;
  - a re-run attempt cancels nothing.

**`pr-ci-status.sh` self-test fixtures:**
- reuse accepted;
- E's run still in progress (3);
- E's run failed (1);
- code in `E..H` (1);
- **a rename from code into prose (1)**;
- a merge in `E..H` (1);
- **the PR widens the prose list**: H adds `Sources/**` to the list and changes a Swift file. Expected 1: the list is read at the base, and the list is a guarded path;
- a change to `pr-ci-status.sh` or a workflow in `E...H` (1);
- a rename whose source side is guarded (a workflow moved to `Notes/x.md`) (1);
- the script run from a blob that differs from `origin/main`'s (a WARN line);
- the compare limits: exactly 300 files, and 250 commits of 251 (1);
- no list at the base, the first PR that adds it (reuses nothing);
- a fork (judged as today);
- no earlier full run (1, with the `ci:full` hint);
- several prose pushes in a row (the oldest full head reused).

**The reader lint** gets fixtures:
- an unannotated `.md` literal fails;
- `hasSuffix(".md")` fails;
- `"md"` fails;
- an annotation naming a missing exclude fails;
- `ci-prose: not read` passes;
- an untracked file (a `.build/checkouts` stand-in) isn't read;
- a `.md` resource in a `Package.swift` fails.

**After merge**, the first ready pull request that takes a prose-only push is checked by hand:
- its older runs stay alive;
- the verdict prints the reuse line;
- a later `ready_for_review` or `ci:full` event on one head replaces that head's run (the assumption above).

## Steps

One PR, with commits in this order:
1. the prose list, the reader lint and the annotations on today's readers;
2. `ci-prose-gate.sh` and its self-test;
3. the five workflows;
4. `pr-ci-status.sh` and its fixtures;
5. AGENTS.md, CLAUDE.md and the draft-gate comments updated to say a prose-only push reuses the previous full run, and to make the trust root explicit.
   - The guard is code in `pr-ci-status.sh`, so it holds only when the verdict runs **main's** copy, never the pull request's.
   - The documented verdict command becomes `git show origin/main:scripts/pr-ci-status.sh | bash -s <n>`, after a `git fetch origin`. The script's header already supports it.
   - CLAUDE.md (Common Commands and Git Conventions) and AGENTS.md change to match.
   - The script prints a WARN line when it runs from a file whose blob differs from `origin/main`'s.

   Today the verdict runs from whatever checkout the caller is in, so this hole predates the plan. The plan relies on the script as the guard, though, so it closes the hole here.

## Questions

- Q1 (agreed by Review-2): `deep-research/**` data files stay non-prose. Their READMEs fall under `**/*.md`.
- Q2 (agreed by Review-2): Autobahn takes the gate too. The gate's "a run on `before`" rule covers the prose file inside its `paths`.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
