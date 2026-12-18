# A flow's commit link owes commands from its apply (#546 B3-1c, spec v6.1 §0 shape (b))

Status: open · rev 0.2 (Review's E1–E5 on the PR folded in; see Rev 0.2) · design baseline `1d3ae8ec4` (main), on 0a's API as planned at `c5c814b5d` (`plan/0a-owed-commands`). This plan changes documentation only; the code waits for 0a to merge.

Basis:
- **The maintainer's (C) decision on #546** (issuecomment-7802691241): a commit owes one-shot commands, which the host runs after the entry, and their outcomes return as independent inputs.
- **Spec v6.1 §0** (`plan/b31c-v6` @ `65a162021`): B3-1c's four deciding rounds are validate/apply rounds, which have no owe path today. Review chose shape (b): an apply returns its owes as a value, as `FlowStepNext.owes` does. The engine passes them to `turn.owe` at the commit; they are dropped on a refused or settled step, and validate may not owe.
- **Not load-bearing for B3-1c under (b):** the step link (#1637 1a), which the maintainer keeps (#1637, 2026-12-17).

Line references, at `1d3ae8ec4` (P2):
- FL = `Sources/SwiftStateTurns/Flow.swift`
- FB = `Sources/SwiftStateTurns/FlowBuilder.swift`
- FD = `Sources/SwiftStateTurns/FlowDecision.swift`

## Decision and scope

**Only the commit link's apply can owe.** A flow definition has at most one commit link (`commits: .cancelContract`). Its apply is where the decision is final:
- after it, no seam stops the instance (`isPastCommit`);
- before it, a later supersede, drain or cancel can still end the instance, and a command already run can't be taken back.

So owing is a property of the commit, as the (C) decision words it: "the commit owes one-shot commands". It is not a property of every apply.

- A pre-commit apply's model writes stay. They are the same kind as a gate's or an earlier link's, and the next link reads them. A pre-commit apply owes nothing.
- A flow with no commit link owes nothing from its links.
- A machine step owes through `turn.owe` directly (0a). v6's disconnect mail step and lag pass do this.

In scope:
- `FlowOwing<Next, Owed>`, what an owing commit apply returns;
- 8 builder overloads, one per commit spelling (P2: FB:310–349 framed, FB:1084–1120 frameless);
- the decision's and the apply link's erased result carrying the owes;
- the engine staging them into `staging.owes` at the two sites that run an apply: `decide` (FL:2629–2656, the `.validate` and `.prepare` links) and the `.apply` case (FL:2688).

0a then commits `staging.owes` through `turn.owe` (FL:3608 → 0a C1).

Out of scope:
- owes from validate: a validate reads and decides, and an owe is an effect of the accepted plan, so it belongs to apply;
- owes from a gate's body or a prepare's `files`: they run before the decision;
- any adapter command (0b, B3-1c PRs 2–4);
- the step link's owes (`FlowStepNext.owes`), which 0a moves onto `turn.owe` and which stay as they are.

## Pull requests

| Order | Change | Exit criterion |
|---|---|---|
| After 0a merges (this plan) | SwiftStateTurns: `FlowOwing`, the eight owing commit overloads, the erased result (D3), staging at `decide` and the `.apply` case (D4); `FlowCommitOwesTests` A1–A8 | Rows green in debug and release; O1–O4 red in the cloud; the allocation test unchanged |

B3-1c's first flow PR (PR 2, flipTimeout) is the first consumer and can land with or after it.

**Each consumer's deciding round must be its flow's commit link** (Review S2). At `1d3ae8ec4` (F = `TransportAdapter+Flows.swift`):
- flipTimeout's `run` (F:222) is already the commit (`.validate`, `commits: .cancelContract`);
- joinStart's `run` (F:290) is already the commit;
- disconnect's is not. Today `detach` (F:252) is a plain `.prepare`, and `keeperLeave` (F:261) is the commit. Spec v6 makes `detach` the deciding round that owes `.disconnectEnds` and the leave, so PR 4 moves `commits: .cancelContract` to `detach` and deletes the `keeperLeave` link.

**Exit criterion for type-check cost** (Review S1): the PR builds `TransportAdapter+Flows.swift`, `KeeperJoinFlow.swift`, `KeeperLeaveFlow.swift` and `FlowBuilderTests.swift` with `-Xfrontend -warn-long-expression-type-checking=200 -Xfrontend -debug-time-function-bodies`, before and after the overloads, and reports no new warning and comparable body times. If it regresses, the fallback is a distinct spelling with no return-type ambiguity: a required label `owing: M.Owed.self` on the owing commit twins, which also makes owing sites greppable. P3 measures the mirror (below).

## Design

### D1. The value
```swift
/// What an owing commit link's apply returns: the next link's value and the commands the
/// commit owes. Not a `FlowValue`, so no link but the commit can return it (D2).
package struct FlowOwing<Next: FlowValue, Owed: PlainData & Sendable>: Sendable {
    package let next: Next
    package let owes: [Owed]
    package init(_ next: Next, owes: [Owed])
}
```
- The builder's `Owed` is the host's `M.Owed` (0a C1).
- An empty `owes` is legal. It is the same as the plain overload's apply.

### D2. The builder: eight overloads, told apart by the closure's return type
- Each commit spelling gets a twin whose apply returns `FlowOwing<Next, M.Owed>` instead of `Next`:
  - framed (FB:310–349): `.apply`, `.validate`, `.prepare` and the carrying `.prepare`;
  - frameless (FB:1084–1120): the same four.
- Label, `yields:`, `commits:` and every other parameter are the same as the plain twin's. A call site picks the owing one by what its apply returns.
- **P1 checks the resolution** (Swift 6.4.2, `-swift-version 6`):
  - a plain apply on the commit spelling picks the plain overload, as a single-statement or a multi-statement closure;
  - an apply that returns `FlowOwing(…)`, or `.init(…, owes:)`, picks the owing one, as a single-statement or a multi-statement closure, `owes: []` included;
  - the same `FlowOwing` return on a link that isn't the commit doesn't type-check (`cannot convert value of type 'FlowOwing<Int, String>' to closure result type 'Int'`), because `FlowOwing` isn't a `FlowValue`.
  
  The typed builder therefore can't place an owe on any link but the commit. That isn't enough on its own (rev 0.2, Review E1): the package's own definitions are built with `FlowDefinition(…)` and the erased `FlowLink` cases (`KeeperJoinFlow.swift:349`, and the leave, drain and initialization definitions), and an erased apply can return `FlowApplied(_:owes:)` on any link. So the engine checks it too: where `.apply` (in `advance`) and `decide` (for `.validate` and `.prepare`, in the begin's and the result's entries) stage owes, a non-empty list on a link that isn't `definition.commitLink` ends the instance with the framework's answer `FlowError.owesOutsideCommit(link:)`. Its owes are never staged, and its model writes stay, as for any framework end. A link that owes nothing pays only the emptiness test.
- Every existing call site keeps its overload: no closure in Sources or Tests returns a `FlowOwing` today.

### D3. The erased result
- `FlowDecision.decide` and `FlowLink.apply`'s closure return the next value and the owes together. The erased owes are `[M.Owed]`.
- A plain overload's wrapper returns `[]`. That is Swift's static empty-array storage, which allocates nothing, the same reason 0a P4 gives for the empty hand-off.
- `FlowDecision.run`'s result becomes `Result<FlowApplied<M>, any Error>`, with `FlowApplied<M> = (value: any FlowValue, owes: [M.Owed])`.
- The deciding tripwire's `between` hook (#1239) stays between validate and apply, unchanged.

### D4. Staging
At the two engine sites that run an apply:
- `decide` (FL:2629), after an accepting decision: `staging.owes.append(contentsOf: applied.owes)`, before the link advances;
- the `.apply` case (FL:2688): the same.

Owes staged after the step's final check would be wrong. Owes staged before it are dropped with the step, because `staging` is the step's and a settlement never commits it. So:
- **A refused round owes nothing.** The commit link's validate refuses, apply doesn't run, and there's nothing to stage.
- **A settled step drops them.** The step's final check fails (a land failure posted while the step runs), and `finishStep` settles (FL:3242) without reaching FL:3608 (0a C1).
- **A fail-stopped step owes nothing.** `rule(.failStop)` returns before any link runs.
- **The order** is commit order: a step that commits several instances (a release's resumes, 0a R3) stages their owes in the order their commit links ran. A step round's owes and an apply's owes share the one list, in staging order.

The staging stays in `staging.owes`, the list the step rounds use, and isn't written to `turn.owe` at once. That is what keeps a settled step's owes out of the hook (mutant O1).

### D5. What the commit's command may do
Nothing new: 0a C5 holds for every owed command, whoever staged it.
- A command posts to its own core or to another member's mailbox, or launches a task that posts back.
- It never enters a core, and it decides nothing.

The outcome of a command a flow's commit owes comes back as an independent input, whose own turn decides it. It never comes back as a wake of the flow, which ended at (or after) its commit.

## Rows

All in `Tests/SwiftStateTurnsTests/FlowCommitOwesTests.swift`, on `FlowProbeMachine` with 0a's recording `runOwed` (`(entryKind, [Owed])`; the probe machine's `Owed` is `String`, today's `FlowOwed`).

| Row | Observation |
|---|---|
| A1 `commitOwes` (parameterized: `.apply`, `.validate`, `.prepare`, carrying `.prepare`; framed and frameless) | The commit link's apply returns `FlowOwing(v, owes: ["a", "b"])`. The entry that ran the commit hands off `["a", "b"]` once, in order. For a `.prepare` commit, that is the result's entry, not the begin's. The caller's answer is the flow's answer, and the next link gets `v` |
| A2 `refusedOwesNothing` | The commit link's validate refuses. The refusing entry's hand-off is `[]`, and the apply didn't run (its log line is missing) |
| A3 `settledDropsCommitOwes` | The commit's apply owes `["a"]` and calls `board.fail("x")` (`ProbeBoard`, whose `landFailure` the probe machine's `flowFinalCheck` reads), so the failure appears while the step runs, after the apply. Parameterized over the four commit spellings. The step settles, the hand-off is `[]`, and the caller gets the failure answer. **Killer for O1** |
| A4 `failStoppedOwesNothing` | The land failure is recorded before the entry. No link runs, and the hand-off is `[]` |
| A5 `commitOrder` | Two instances parked at a gate before their commit links, released by one `flowRelease` within `maxReleasesPerBatch`. The release entry hands off the first caller's owes, then the second's (0a R3's order) |
| A6 `stepAndCommitShareTheList` | One step runs a step round that owes `["s"]` (a step-link flow) and another instance's commit apply that owes `["c"]`. One hand-off carries both, in staging order |
| A7 `plainCommitOwesNothing` | On `FlowProbeMachine` (`Owed = String`, not `Never`), a commit link written with the plain overload hands off `[]` in its entry, parameterized over the four spellings. A `Never` host's keeper join/leave rows are 0a R14's "the hook is never called" and don't cover this |
| A9 `owesOutsideCommitFail` (rev 0.2) | A hand-built definition (the four spellings, built and then rebuilt with `FlowDefinition(…)` and no commit link) whose owing link isn't the commit. The caller gets `owesOutsideCommit`, the apply ran, and no owes reach `runOwed` |
| A8 `onlyTheCommitOwes` (must-not-compile, CI) | A non-commit `.apply`, `.validate` or `.prepare` whose apply returns `FlowOwing` doesn't type-check. P1's negative, as a must-not-compile case in the suite's CI job (not on the Mac) |

## Mutants (source mutants, listed in the PR body with their red rows; cloud kit)

| Mutant | Red rows |
|---|---|
| O1 the engine writes an apply's owes to `turn.owe` at once, before the final check, instead of staging them | A3 |
| O2 `decide` drops `applied.owes` | A1 (`.validate`, `.prepare`, carrying) |
| O3 the `.apply` case drops them | A1 (`.apply`) |
| O4 the release's resumes stage in reverse | A5 |
| O5 `owesOutsideCommitStaged` (rev 0.2): the engine's check passes a non-commit link's owes, which are staged | A9 |

A2 has no mutant of its own: with owes returned by apply, a refusal has nothing to stage, and the row pins that the apply didn't run.

## MUST NOT

- No owe from validate, a gate's body, a prepare's `files`, or any apply that isn't the commit link's.
- No owes staged anywhere but `staging.owes`, and no `turn.owe` from inside an apply. An apply has no `Turn` (FD:10–14), and that stays.
- No change to the step link's owes, to 0a's hand-off, or to C5.
- No code before 0a merges. The rows need its recording `runOwed`, and D4 needs FL:3608's `turn.owe`.

## Verification

- **Mac** (slot, debug):
  - `FlowCommitOwesTests`, `FlowStepLinkTests`, `FlowEngineRuleTests` with `--skip` for its exit tests, and `FlowBuilderTests`;
  - the lint filter (`ModelHoldsLintTests|TurnRulesLintTests|LinkWorkerAwaitLintTests|PlainDataLintTests`).
- **CI:**
  - the full suite;
  - A8's must-not-compile case;
  - release: the allocation test is unchanged (D3's empty `[]`).
- **Cloud:** O1–O5.

## Probes

Probes: P1, P2 — rev 0: `Notes/plans/probes/2026-12-17-flow-commit-owes/P1-owing-overload.sh` (with `P1-lib.swift`, `P1-use.swift`, `P1-refused.swift`), output `P1-owing-overload.out`; `P2-owe-sites.sh`, output `P2-owe-sites.out`.

- **P1 (verified):** a standalone mirror of the builder's commit overloads, compiled with swiftc (Swift 6.4.2, macOS, `-swift-version 6`) in a temporary directory, outside the package.
  - Each call's chosen overload is printed. The plain commit apply picks the plain overload as a single-statement or a multi-statement closure. A `FlowOwing` return picks the owing overload, as a single- or multi-statement closure, `.init(…)` and `owes: []` included.
  - The negative, an owing return on a non-commit apply, doesn't type-check.
  - It mirrors the overload shape, not the real builder. The real builder's resolution is A1 and A8.

  Output, verbatim:
```
# commit 1d3ae8ec40483c8603b3bb69839c3df2801d8fe5 · Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)
# macOS · swiftc -swift-version 6, outside the package
["plain:plain"] ["commitSingle:commit"] ["commitMulti:commit"] ["owingSingle:commitOwing"] ["owingMulti:commitOwing"] ["owingImplicit:commitOwing"] ["owingNone:commitOwing"]
# negative: an owing apply on a link that isn't the commit
refused.swift rejected:
error: cannot convert value of type 'FlowOwing<Int, String>' to closure result type 'Int'
error: cannot convert value of type 'FlowOwing<Int, String>' to closure result type 'Int'
```
- **P2 (verified):** a read-only census at `1d3ae8ec4` of the sites D4 changes. It covers:
  - the two sites that run an apply: `decide` with its `decision.run` calls, and the `.apply` case;
  - the step rounds' `staging.owes` appends;
  - the final check (FL:3242) and the commit's owes (FL:3608);
  - the eight commit spellings in FB;
  - the commit links Sources uses today: the keeper's join `.validate` and leave `.apply`, and the adapter's `.validate` ×2 and `.prepare`.

  Output: `P2-owe-sites.out`.
- **Assumption, checked by A3 when the code lands:** a land failure posted inside the commit's apply settles the step, as it does for a step round's owes today (0a R4). This is the engine's settlement rule (FL:3242), not new code.

Probes: P3 — rev 0.1 (Review S1): `Notes/plans/probes/2026-12-17-flow-commit-owes/P3-chain-timing.sh` (with `P3-lib.swift`, `P3-use.swift`, `P3-use-plain.swift`), output `P3-chain-timing.out`.
- **P3 (verified, mirror only):** the mirror's overload set has `apply` and `validate`, framed and frameless, plain and commit: eight overloads, or twelve with `-D OWING` adding the four owing commit twins.
  - The six-link chains have multi-statement closures and the commit link mid-chain: a `.validate` commit in the framed chain, an `.apply` commit in the frameless one.
  - Each chain is type-checked three times against each set, with `-warn-long-expression-type-checking=50`.
  - Result: no long-expression warning either way. Body times went from 13.5 ms to 14.1–14.4 ms (framed) and from 2.2 ms to 2.45 ms (frameless), a few percent. The owing build picks the owing twin at the commit link and the plain overload everywhere else.
  - The real builder has more spellings (`prepare`, `carrying`, `supersedes:`/`acquires:` defaults), so this does not replace the exit criterion on the real files. Output, verbatim:

```
# commit 1d3ae8ec40483c8603b3bb69839c3df2801d8fe5 · Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)
# macOS · swiftc -swift-version 6, outside the package
plain run 1: long-expression warnings=0; bodies: framed 13.49ms; frameless 2.18ms; 
plain run 2: long-expression warnings=0; bodies: framed 13.47ms; frameless 2.19ms; 
plain run 3: long-expression warnings=0; bodies: framed 13.53ms; frameless 2.26ms; 
owing run 1: long-expression warnings=0; bodies: framed 14.13ms; frameless 2.45ms; 
owing run 2: long-expression warnings=0; bodies: framed 14.41ms; frameless 2.45ms; 
owing run 3: long-expression warnings=0; bodies: framed 14.43ms; frameless 2.46ms; 
["a:plain", "b:plain", "c:plain", "commit:owing", "e:plain", "f:plain"]
["a:plain0", "b:plain0", "commit:owing0", "d:plain0", "e:plain0", "f:plain0"]
```

## Rev 0.1 (Review's plan GO on rev 0)

- **S1:** P3 (six-link chains with the commit mid-chain, in the mirror) and an exit criterion on the real flow files: long-expression warnings and body times before and after, with `owing: M.Owed.self` as the fallback spelling.
- **S2:** each B3-1c consumer's deciding round is its flow's commit link: flipTimeout's and joinStart's `run` already are; disconnect's PR 4 moves the commit to `detach` and deletes `keeperLeave`.
- **Nit:** A7 runs on `FlowProbeMachine` (`Owed = String`), where a plain commit hands off `[]`.

## Rev 0.2 (Review's E1–E5 on the PR)

Probes: none — rev 0.2 adds the engine check that D2 now describes; A9 and its mutant O5 are its evidence.

- **E1:** the engine refuses owes on a link that isn't the commit (D2), at both places that stage them.
- **E2:** A9, over the four spellings: `.apply` meets the check in `advance`, and `.validate` and both `.prepare` forms meet it in `decide`.
- **E3:** O5 turns A9 red.
- **E4:** D2 no longer says the check is unneeded.
