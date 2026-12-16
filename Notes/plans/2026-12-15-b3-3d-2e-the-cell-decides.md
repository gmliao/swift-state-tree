# B3-3d 1c-2e: the cell decides every join answer (#546)

Rev 0.3.5, plan only (0.3.5: P1–P4 rerun at main's 9743ab762 with #548, before 2e's code; 2e merged main and reran the owed-delay probe at the merge; 0.3.4: §6 says who reruns P1–P4 after #548 and at which head; 0.3.3: P1–P4 rerun on main's 96b078601 after 1c-2d merged; P2's serial ✘ and the owed-delay probe's three, four rows fixed in 2e; 0.3: P1–P4 rerun at 1c-2d's 24cde0f11 (main + 1c-2c + 1c-2d), §4 re-anchored there; #548's line in §6; 0.2.4: the three rows' fix in #1588; 0.2.3: the three serial failures named; 0.2.2: the reruns record every summary and every ✘; 0.2.1: Review's delta read on rev 0.2: the 4a row's witness, three nits; 0.2: Review's interim on rev 0.1 folded: §6's rerun before 2e's code, the three oracle rows' fates, cell 6 inherited from #1588, five shoulds; 0.1.1: §6 says how the probes move to main). Part of #546. The code it changes is 1c-2c's (the credited `.joinAnswered` and its decision); line numbers are 1c-2c's head 8edb192cd, where the probes ran. It lands after 1c-2c and 1c-2d.

## 1. What decides today

`.joinAnswered`'s step decides a join's answer in one synchronous segment (`decideJoinAnswer`). Since 1c-2c it takes §R6.3's cell (`JoinAnswerCell.of`, a total function of eight flags IATCLFWZ, plan `2026-12-13-b3-3d-one-join-chain.md`) **before** the old end chain's checks, then still runs the old chain:
- `joinEndDecide` decides and answers through a per-end rendezvous (`pendingJoinEnds`, `answerJoinEnd`, `refuseJoinEndAsStale`);
- three branches follow: the inserted, unadmitted end (`needsEntryRead`); **cell 4a, which the cell already decides** (the waiter failed: no bind, the hold undone, the entry left, the waiter's failure answered); and `joinEndBind` (the bind's writes, or one of its exits);
- **cell 7's last-session clear** is the cell's too;
- `checkJoinAnswerCell` compares the old path's obligations (leave, commit, clear) with the cell's, through a replaceable handler (a debug assertion by default).

So in production the cell decides 4a and 7's clear; everywhere else it is an oracle for the obligations. Nothing compares the **answer**.

## 2. The change

The decision becomes the cell's, in full:
- **the obligations** are the cell's (`owesLeave`, `commitsHold`, `owesLastSessionClear`), already checked against the old path on every decision the suites reach;
- **the answer** is one function shared by every cell (§3), read from the state before any write;
- **the bind's writes** (registration, the rebind's ticket renewal, the supersede, the session's generation) run in cell 5 (`bound`) only. The rebind's `sessionTickets.renew` failure inside `bound` (TA:4134–4145) is unreachable by a read: `resolve` (TA:4076) and `renew` run in one segment, so the ticket `resolve` just returned can't end before `renew`; it keeps an `assertionFailure` with today's answer in release, never a silent success;
- **the undo** of the in-step bind (`undoBindInStep`), the closed admission's undo (`joinEndUndoClosed`) and the abandoned joining mark run by cell, as the old exits ran them.

Deleted: `joinEndDecide`, `joinEndBind`, `pendingJoinEnds` and `PendingJoinEnd`, `nextJoinEndKey`, the `MembershipItem` the decision builds for the old chain, `JoinEndPlan`'s `needsEntryRead` and `proceeds`, `PendingJoinEnd`'s `finished` and `bindActRan`, `joinEndFinish`, `checkJoinAnswerCell` and its handler. `answerJoinEnd` and `refuseJoinEndAsStale` stop being key-based writers; their side records (the stale count, `markAnsweredByClose`, `endedConnectionBindsRefused`) move into the answer function's fallbacks. A census row checks that none of the deleted names is left.

**The callers at the core's end.** With the rendezvous gone, `joinAnswerCallers` is the one place a join's caller waits. Nothing in the Transport sources ends the adapter's core today, so no caller can be stranded by an end. 2e adds no production end. It adds a census guard instead: no Transport source ends the adapter's core. Whoever adds such an end later must resume every caller left in `joinAnswerCallers` there, with `MembershipItemRefused.ended` (the answer the decision's own missing-answer exit gives, TA:3634); the guard's message says so.

## 3. The answer function (option (b), v2)

For an inserted entry (the keeper allowed the join and returned an entry generation), from the state before the decision writes. W and flipped together can't occur (Review's read of every exit): a flip resolves the waiter with success.

1. **Admitted** (the record is `.admitted`):
   1. cell `bound` → the bind's success;
   2. else **flipped first** (`flippedSlot`) → the flip's success (`completedInTurn`);
   3. else **the waiter's stored failure** (not `.disconnected`) → that failure. W comes before Z: a waiter that already failed keeps its answer during the teardown (r26h);
   4. else the exit's fallback:
      - C by the transport's ledger (cell `terminalAdmitted`, the record not `closed`) → nil, counted in `endedConnectionBindsRefused`, not as stale;
      - a stale exit (the ticket ended: `retired`; the `closed` mark: `terminalAdmitted`, with `markAnsweredByClose`) → **`landClosed` under the teardown's latch Z**, else nil counted as stale.
2. **Unadmitted** (inserted, not admitted in the keeper's step):
   1. the attempt isn't live, or the router ended it (not `mayBeAdmitted`) → the stale fallback (Z → `landClosed`, else nil counted as stale);
   2. else the ledger refused the mapped generation → nil;
   3. else → `notAttached` (the keeper had no transport to admit through).

A not-inserted answer is the keeper's own (a deny, the stale refusal at CanJoin, a thrown error, a void that lost to the cancel) and keeps today's mapping. A not-inserted thrown answer keeps today's mapping through `JoinEndFailure` as fixed by M-1 in #1588 (user stdlib errors pass through unchanged). H1 stays: a refusal whose entry the decision itself leaves by its generation is answered after that leave; a refusal whose leave is a follow-up (the bind's exit, the closed admission's undo) is answered first, before the owed calls, as before.

**Why one function and not more flags.** Every exit of the old bind answers by this one precedence (flipped, the waiter, the fallback), so a lookup per cell would repeat it nine times. Two of its inputs aren't flags: the waiter's failure is a value, and which C it was decides only the side record, not what the caller gets. Adding them as flags would grow the table past nine cells without changing any answer.

## 4. Evidence (probes at main's 9743ab762: 1c-2c, 1c-2d and #548 merged, debug, the Transport and NIO suites)

**Rev 0.3.5, after #548 (#1604).** P1–P4 reran once at main's 9743ab762, before 2e's code; their `.out` files name that commit and replace rev 0.3.3's. All four runs are green in both bundles, P2's serial run included.
- **P1:** 3226 `bound`, 85 `notInserted`, 34 `retired`, 20 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`, 1 `detached`.
- **P2:** its divergent combinations and rows are identical to rev 0.3.3's: #548's rows reach no combination where the cell and the old branch read differently.
- **P3:** 3296 compared, 1 disagreement, C-M4, as before.
- **P4:** **0 disagreements over 3296**.

2e then merged main (a2be0d4fe, no conflict). `owed-delay.sh` at that merge is green in parallel and in serial (`owed-delay.out`), and so is a plain serial run of Transport, NIO and `KeeperRouterAttemptTests`.

Rev 0.3.3's numbers at 96b078601 follow.

Rev 0.3.3 reran P1–P4 at main's 96b078601 (1c-2d's merge, #1596), before 2e's code (§6); their `.out` files name that commit. Rev 0.3's numbers at 1c-2d's head 24cde0f11 and rev 0.1's at 8edb192cd are in git history. Line numbers in §4–§6 stay 24cde0f11's; each row is named too.

- **P1 (P-cells)**, a parallel run: 3221 `bound`, 83 `notInserted`, 31 `retired`, 24 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`, 1 `detached`; `failedAfterAdmission` (4b) never. Both bundles green.
- **P2 (P-cells-rows)**, serial: rev 0.3's divergent combinations and rows less one combination and two rows. `11011000 retired`/old `bind` is no longer reached: its one row, "A join's end doesn't overtake its own session's disconnect queued before it", is 1c-2d's rewritten S-1 row now ("A routed join's answer and its own session's disconnect, in either order, leave nothing of the player"), which holds the decision point and reaches no divergent combination; §5's flipped-first source keeps its other rows. `DiffLeaveTurnTests`' "The pinned row keeps the leave's sync in its turn" no longer reaches `11110000 terminalAdmitted`/`bind`; that combination keeps its other rows. One Transport ✘: `JoinFlipBeforeCommitTests:114` (1c-2b's "A tick land's joiner has its join frames before its mapping commits…"), which reads the mapping's commit right after the join's reply. Since #1588 the commit is an owed call after the answer, so the row raced it. 20/20 green alone at 96b078601; a 100 ms delay after the owed Task's `.registrationBound` hold turns it red every time (:114 and :118). Fixed in 2e: the row waits for the owed calls before it reads the commit. P2's other bundle (NIO) green.
- **P3 (P-answer-equivalence v1)**: 3292 compared, **1 disagreement**, the same as rev 0.3's: `retired`, expected nil, actual `landClosed`, in C-M4. Green.
- **P4 (P-answer-equivalence v2)**: **0 disagreements over 3292 compared decisions** (3222 `bound`, 34 `retired`, 20 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`, 1 `detached`). Green.
- **Owed-delay (the implicit-order sweep)**, on 2e's code: a legal 100 ms delay at the owed Task's start and after each of its holds, the whole Transport and NIO modules, parallel and serial. Its first run, at 2e's a5d0ff3fd with the P2 row's fix in the working tree, turned three more rows red, each reading an owed effect after the reply: f0b (`TransportAdapterDebugFreezeTests`, parallel: its baselines taken before carol's owed join sync request), r1t (`BindFenceTests`, serial: the late commit, now landed before stop's close is let go, as the row describes) and #1443's superseded routed join (`RoutedJoinSupersededTests`, serial: the hold's settle). Each now waits for the owed calls first. At 9d344da37 (`owed-delay.out`) both modes are green.

Rev 0.3's P1–P4 at 24cde0f11, for the record:

- **P1 (P-cells)**, a parallel run, so a few decisions move between cells from run to run: decisions per cell over both suites: 3198 `bound`, 83 `notInserted`, 31 `retired`, 24 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`, 1 `detached`. `detached` (6) is reached once, by #1588's Cell 6 row; `failedAfterAdmission` (4b; unreachable, C-F1) never. Its first run at the same commit (kept in the `.out`, §6) had one NIO ✘: the #908 back-pressure row (`DiffSelfCheckTests:514`, `syncPhasesDeferredByBackPressure == 1`), seen once and not reproduced: 10/10 alone, 3/3 in serial NIO runs, and the rerun quoted here is green. P2–P4's NIO bundles in the same build were green. That run's cells: 3200 `bound`, 35 `retired`, 20 `terminalAdmitted`, the rest as above.
- **P2 (P-cells-rows)**: a serial run naming the rows that reach each combination where the cell and the old branch read differently, with the old answer (§5). Green; besides rev 0.1's rows, it names #1588's: Cell 6, Cell 7, the :921 arm, r31, M8.
- **P3 (P-answer-equivalence v1)**: §3's function without Z: 3271 compared, 3270 agree, **1 disagreement**: `retired`, expected nil, actual `landClosed`, in "C-M4: a teardown before the answer's step answers a builder-less join the land's closing, not stale". The old `refuseJoinEndAsStale` reads Z; v1 doesn't. Green.
- **P4 (P-answer-equivalence v2)**: §3 as written: **0 disagreements over 3271 compared decisions** (3201 `bound`, 29 `retired`, 25 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`, 1 `detached`). Green.

The comparison covers inserted entries only; not-inserted answers are unchanged code.

## 5. Rows per answer source

Each source of §3 keeps a row that reaches it (P2). 2e's PR runs a mutant per source, each red on its row:

| Source | Answer | Rows (P2) | Mutant |
|---|---|---|---|
| `bound` | success | every joining row (3199 decisions) | the bound cell answers nil |
| flipped first | success | #259; ledger refused then newer; join doesn't overtake disconnect; routed flipped then removed; E1; E2; f15; pending mapping never routable; r1s; r2; r2b; r3; flipped then ended (finalFrameClose); live land-failure close; bind refused after mapping; routed flipped then land destroyed; r31; S2 teardown after admission | flipped skipped |
| the waiter's failure | `landClosed` | G3 ×2; teardown between admission and end ×2; teardown during transport registration through the router ×2 | the waiter skipped |
| | `eventOverflow` (W before Z) | r26h | Z before W |
| | `JoinFlipError` (reconnect) | the router variant ×2 | the waiter skipped |
| Z on a stale exit | `landClosed` | C-M4 | Z ignored (P3's v1 is this mutant, red there) |
| ledger fallback | nil, not stale | differential "every scenario" ×6; final-frame close through the router; outbound-ceiling close; close outside the queue; r2h (added in 2e: none of these reads the stale count, so the mutant survived them) | the ledger counted as stale |
| mark fallback | nil, stale, answered by close | the pinned leave-sync row; f12 failureCloses; final-frame close at `.joinAnswerStep` and `.keeperJoinOutcome` | `markAnsweredByClose` dropped |
| unadmitted, not live / router's end | nil (stale) | the cell-7 row; attempt ended between insert and admission; M8 (the router's end after the insert). 1c-2d's `voidBySupersede` is a new writer of the same end, between insert and admission: M8 covers the branch, and 2e adds a void-after-insert row once 1c-2d lands | the router's end skipped |
| unadmitted, ledger | nil | r19b; H1 retry; H1b; M8 | the ledger skipped |
| unadmitted, no transport | `notAttached` | the unattached row | `notAttached` → nil |
| cell 6 (`detached`) | — | inherited from #1588: Review's S-1 fixture (a refused admission, then a disconnect before the decision) is lifted into #1588 as cell 6's row | 2e's mutant on cell 6's branch, red on that row |
| cell 4b (`failedAfterAdmission`) | — | none: unreachable (C-F1) | — |

### The three rows that use the oracle

`setJoinAnswerCellDisagreementForTesting` goes with the oracle. Three tests call it at 8edb192cd:

| Row | What the oracle does there | Fate in 2e |
|---|---|---|
| `TransportAdapterJoinFlipTests:464`, flip timeout while the answer is held | records disagreements and expects none; its mutant (the 4a gate dropped) bound the timed-out join, and the oracle and the entry check at :497 saw it | **oracle-free witness**, the row's own checks: `.timeout` answered; the keeper's entry gone (:497, where round-2 mutant R1 went red); `sent.kinds(for: s1) == []` (no join response, the session not flipped). Not "no member": a direct 4a join keeps its membership, slot and ticket until its disconnect (`failInTurnJoin`'s contract, TA:2606–2609). Not "no mapping": the fixture's transport is `FlipFrames`, not a `WebSocketTransport`, so that check would be vacuous. Optionally a disconnect after, then no member and the slot released. 2e's mutant on cell 4a's branch (bind instead) must be red on these checks |
| `JoinEndChainTests:757`, cell 7's takeover | silences the oracle so the row's own checks decide | **the silencing line is removed**; the row stays as is. Round-2 mutant R5 (the owed clear dropped) stays equivalent on this row, as its doc says (the close already released the slot) |
| `JoinAnswerLedgerSnapshotTests:61`, C-F6 | the row's whole subject: the flags and the old bind read the ledger at two moments and the oracle saw a disagreement no code made; its mutant kill reads the oracle at :78 | **retired, with a reason**: the race was between two readers of the ledger in one decision. With `joinEndBind` deleted, the cell's flags are the snapshot's only reader, so there is no second read to disagree with. 2e's census checks that `decideJoinAnswer` reads the ledger once (the snapshot) |

## 6. Pull request

**The probes before the code.** P1–P4 ran at 8edb192cd, on 1c-2c's branch, which is squash-merged, so that commit won't be on main. P4 can't run after 2e: with the old path gone there is nothing to compare with. So once 1c-2c and 1c-2d are on main (the old path still there, M-1's fix in), P1–P4 are **rerun** on main's commit, and their new `.out` files, each naming that commit, replace these as the plan's evidence before 2e's code changes start. The line numbers here are re-anchored at that rerun. A header is never edited: it names the commit its output came from.

**What a rerun records.** Each rerun's `.out` records every bundle's summary line and every ✘ line: the scripts grep them, not `tail -1`. A ✘ in the run is explained in the plan (a known issue named, or fixed first) before its counts are quoted. The `.out` files committed at rev 0.1 came from the scripts' earlier form, which printed only the last bundle's summary (NIO's, green); that line hid failures in the serial Transport runs. Their counts stand as a reading of the decisions the run printed, not as a green run; the rerun on main is the evidence. P1–P4's scripts now have the fixed form (rev 0.2.2); git history holds the form that made today's outputs. The three failures were in `TakeoverRetiresOldSessionTests` at 8edb192cd (:921 `teardownBeforeEndCheck`, :1157–1159 `registerOnMainRebinds`, :1770 `joinEndDoesntPassItsOwnSessionsStart`). #1588 re-anchored those three rows at a22d5a971 to hold the decision point (`.joinAnswerStep`/`.registrationBound`, both orders as arguments). :921 and :1157 weren't races but outcome changes by order, and neither is a defect. The rerun on main follows #1588's merge, and any ✘ left is explained first.

**#548.** #548 keeps Z reply-only (Z → 4a was tried and reverted: it left a flip-ready admission; production can't reach Z ∧ T-current, rows d1/d1b); its rows (x2/x2b/x2c/d1/d1b, r6b/r6c, D1n, the keeper's router-attempt rows) are in the whole-module bundles already; what is owed is a run with them. #548 (#1604) lands before 2e, and P3/P4 need the old path 2e deletes, so the order is: after #548 merges, 2e's author reruns P1–P4 once at main's new head, before 2e's code (P4: 0 disagreements expected; #548's Z rows are the ones to read, given P3's C-M4), and their `.out` files replace rev 0.3.3's. Then 2e merges main and reruns `owed-delay.sh` at the merged head, parallel and serial: that also gives #548's rows the after-each-hold delay, which #1604's own sweep (a delay at the owed Task's start only) didn't.

**The rerun (rev 0.3).** Done at 1c-2d's head 24cde0f11 (main, 1c-2c, 1c-2d), stacked before both merge; its outputs replace rev 0.1's and name that commit. **Rev 0.3.3** reran them once more on main's 96b078601 after both merged, since a squash merge leaves 24cde0f11 off main; those outputs replace rev 0.3's.

**The PR.** One PR after that rerun, Part of #546: the decision as §2–§3, the deletions, the census rows, the callers' end row, §5's mutants and the three oracle rows' fates. The PR guards with §5's rows and mutants, not with P4.

## Pull requests

- 2e (after 1c-2c and 1c-2d merge, Part of #546): the decision as §2–§3, the deletions, the census row, §5's mutants; §6.

## Probes

Probes: all four at 1c-2c's head 8edb192cd, built and run on another macOS machine (Swift 6.4.3, debug), relayed; each patches `decideJoinAnswer` for the run and restores it. P1 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P1-cells.sh`, output `P1-cells.out`: decisions per cell and combination. P2 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P2-cells-rows.sh`, output `P2-cells-rows.out`, serial: the rows per divergent combination, with the old answer. P3 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P3-answer-equivalence-v1.sh`, output `P3-answer-equivalence-v1.out`: §3 without Z, 1 disagreement (C-M4). P4 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P4-answer-equivalence-v2.sh`, output `P4-answer-equivalence-v2.out`: §3 as written, 0 disagreements over 3266.

Probes: none — rev 0.1.1 is wording only: §6 states that P1–P4 are rerun on main's merged commit after 1c-2c lands; no new output.

Probes: none — rev 0.2 folds Review's interim on rev 0.1; the oracle rows' fates read the three tests at 8edb192cd (`git show`), no new output.

Probes: none — rev 0.2.1 folds Review's delta read on rev 0.2; the 4a row's witness reads `TransportAdapterJoinFlipTests` at 8edb192cd (`git show`: its checks at :491–500, its fixture's `FlipFrames` transport), no new output.

Probes: none — rev 0.2.2 changes P1–P4's summary lines (every bundle's summary and every ✘, for the rerun on main) and §6's rule; the committed outputs are rev 0.1's, from the earlier form, as §6 says; no new output.

Probes: none — rev 0.2.3 names the three serial failures behind rev 0.1's outputs and orders the rerun after #1588's fix; no new output.

Probes: none — rev 0.2.4 states #1588's re-anchor of the three rows at a22d5a971 (from the review's triage); no new output.

Probes: P1–P4 rerun at 24cde0f11 (1c-2d's head: main, 1c-2c, 1c-2d), macOS, Swift 6.4.2, debug; the same four scripts, their outputs replaced: `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P1-cells.sh` (output `P1-cells.out`: the green rerun, then the first run with its ✘), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P2-cells-rows.sh` (`P2-cells-rows.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P3-answer-equivalence-v1.sh` (`P3-answer-equivalence-v1.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P4-answer-equivalence-v2.sh` (`P4-answer-equivalence-v2.out`).

Probes: none — rev 0.3.1 adds r2h to §5's ledger row: the 2e mutant run showed the ledger-as-stale mutant surviving every row listed there (none reads the stale count); r2h kills it. No new probe output.

Probes: none — rev 0.3.2 folds Review's early read of 2e's code (S-1 to S-4 as rows, each shown red by a mutant in the PR; the H1 wording); no new probe output.

Probes: P1–P4 rerun at main's 96b078601 (1c-2d's merge), macOS, Swift 6.4.2, debug, outputs replaced: `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P1-cells.sh` (`P1-cells.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P2-cells-rows.sh` (`P2-cells-rows.out`, its ✘ explained in §4), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P3-answer-equivalence-v1.sh` (`P3-answer-equivalence-v1.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P4-answer-equivalence-v2.sh` (`P4-answer-equivalence-v2.out`); the owed-delay probe at 2e's 9d344da37: `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/owed-delay.sh` (`owed-delay.out`).

Probes: none — rev 0.3.4 is wording only: §6 names the rerun after #548 (who, which head, the order against 2e's code and the owed-delay run at the merged head); no new output.

Probes: P1–P4 rerun at main's 9743ab762 (#548 merged), macOS, Swift 6.4.2, debug, outputs replaced: `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P1-cells.sh` (`P1-cells.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P2-cells-rows.sh` (`P2-cells-rows.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P3-answer-equivalence-v1.sh` (`P3-answer-equivalence-v1.out`), `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P4-answer-equivalence-v2.sh` (`P4-answer-equivalence-v2.out`); the owed-delay probe at 2e's merge of main, a2be0d4fe: `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/owed-delay.sh` (`owed-delay.out`).
