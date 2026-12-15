# B3-3d 1c-2e: the cell decides every join answer (#546)

Rev 0.1.1, plan only (0.1.1: §6 says how the probes move to main). Part of #546. The code it changes is 1c-2c's (the credited `.joinAnswered` and its decision); line numbers are 1c-2c's head 8edb192cd, where the probes ran. It lands after 1c-2c and 1c-2d.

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
- **the bind's writes** (registration, the rebind's ticket renewal, the supersede, the session's generation) run in cell 5 (`bound`) only;
- **the undo** of the in-step bind (`undoBindInStep`), the closed admission's undo (`joinEndUndoClosed`) and the abandoned joining mark run by cell, as the old exits ran them.

Deleted: `joinEndDecide`, `joinEndBind`, `pendingJoinEnds` and `PendingJoinEnd`, `nextJoinEndKey`, the `MembershipItem` the decision builds for the old chain, `JoinEndPlan`'s `needsEntryRead` and `proceeds`, `joinEndFinish`, `checkJoinAnswerCell` and its handler. `answerJoinEnd` and `refuseJoinEndAsStale` stop being key-based writers; their side records (the stale count, `markAnsweredByClose`, `endedConnectionBindsRefused`) move into the answer function's fallbacks. A census row checks that none of the deleted names is left.

## 3. The answer function (option (b), v2)

For an inserted entry (the keeper allowed the join and returned an entry generation), from the state before the decision writes:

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

A not-inserted answer is the keeper's own (a deny, the stale refusal at CanJoin, a thrown error, a void that lost to the cancel) and keeps today's mapping. H1 stays: a refusal whose entry is left by its generation is answered after that leave.

**Why one function and not more flags.** Every exit of the old bind answers by this one precedence (flipped, the waiter, the fallback), so a lookup per cell would repeat it nine times. Two of its inputs aren't flags: the waiter's failure is a value, and which C it was decides only the side record, not what the caller gets. Adding them as flags would grow the table past nine cells without changing any answer.

## 4. Evidence (probes at 8edb192cd, debug, the Transport and NIO suites)

- **P1 (P-cells)**: decisions per cell over both suites: 3185 `bound`, 81 `notInserted`, 29 `retired`, 25 `terminalAdmitted`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`. Never reached: `failedAfterAdmission` (4b; unreachable, C-F1) and `detached` (6).
- **P2 (P-cells-rows)**: a serial run naming the rows that reach each combination where the cell and the old branch read differently, with the old answer (§5).
- **P3 (P-answer-equivalence v1)**: §3's function without Z, computed beside the old answer at the same point: 3265 compared, 3264 agree, **1 disagreement**: `retired`, expected nil, actual `landClosed`, in "C-M4: a teardown before the answer's step answers a builder-less join the land's closing, not stale". The old `refuseJoinEndAsStale` reads Z; v1 didn't.
- **P4 (P-answer-equivalence v2)**: §3 as written: **0 disagreements over 3266 compared decisions** (3199 `bound`, 28 `terminalAdmitted`, 24 `retired`, 8 `waiterFailed`, 5 `retryable`, 2 `terminalUnadmitted`).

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
| ledger fallback | nil, not stale | differential "every scenario" ×6; final-frame close through the router; outbound-ceiling close; close outside the queue | the ledger counted as stale |
| mark fallback | nil, stale, answered by close | the pinned leave-sync row; f12 failureCloses; final-frame close at `.joinAnswerStep` and `.keeperJoinOutcome` | `markAnsweredByClose` dropped |
| unadmitted, not live / router's end | nil (stale) | the cell-7 row; attempt ended between insert and admission | the router's end skipped |
| unadmitted, ledger | nil | r19b; H1 retry; H1b; M8 | the ledger skipped |
| unadmitted, no transport | `notAttached` | the unattached row | `notAttached` → nil |
| cell 6 (`detached`) | — | **pending**: Review's S-1 fixture on #1588 (a refused admission, then a disconnect before the decision) becomes its row, in #1588 if red there, else in 2e | — |
| cell 4b (`failedAfterAdmission`) | — | none: unreachable (C-F1) | — |

The two rows that name the oracle (`TransportAdapterJoinFlipTests:464`, the disagreement handler) are re-anchored on the cell's obligations directly, since the oracle goes with the old path.

## 6. Pull request

One PR after 1c-2c and 1c-2d merge, Part of #546: the decision as §2–§3, the deletions, the census row, §5's mutants, P4 rerun on its head (0 disagreements is then the old path's absence, so the PR keeps P4's table as the record and the rows as the guard).

**The probes' commit.** P1–P4 ran at 8edb192cd, on 1c-2c's branch. 1c-2c merges first, by squash, so that commit won't be on main. Once it lands, P1–P4 are **rerun** on main's merged commit and the new `.out` files committed, each naming the commit it ran at. The old outputs' headers are never edited: a header names the commit its output came from.

## Pull requests

- 2e (after 1c-2c and 1c-2d merge, Part of #546): the decision as §2–§3, the deletions, the census row, §5's mutants; §6.

## Probes

Probes: all four at 1c-2c's head 8edb192cd, built and run on another macOS machine (Swift 6.4.3, debug), relayed; each patches `decideJoinAnswer` for the run and restores it. P1 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P1-cells.sh`, output `P1-cells.out`: decisions per cell and combination. P2 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P2-cells-rows.sh`, output `P2-cells-rows.out`, serial: the rows per divergent combination, with the old answer. P3 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P3-answer-equivalence-v1.sh`, output `P3-answer-equivalence-v1.out`: §3 without Z, 1 disagreement (C-M4). P4 — `Notes/plans/probes/2026-12-15-b3-3d-2e-the-cell-decides/P4-answer-equivalence-v2.sh`, output `P4-answer-equivalence-v2.out`: §3 as written, 0 disagreements over 3266.

Probes: none — rev 0.1.1 is wording only: §6 states that P1–P4 are rerun on main's merged commit after 1c-2c lands; no new output.
