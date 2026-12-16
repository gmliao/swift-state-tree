# #1069: a keeper-only leave unbinds the adapter's session (#1335 F4's last check, with #1586)

Status: rev 0.3.2, in code (0.3.2: the hold parks the notice, not the retire's output, Review's ruling on the code PR; a takeover's kick and a join answer's owed leave retire nothing, found in code; 0.3.1: Review's four shoulds and the nit, and the second track's two must-fixes, three shoulds and nit; rebased on main dbf0abdfa, where 2e has merged). The maintainer chose Branch A, close on retire, with its own close code (recorded on #1069); Branch B is dropped. The rejoin question is still pending; the plan assumes the host's obligation. Rev 0.3 is written against main 0bffd453b and checked against 2e (#1608, merged as dbf0abdfa) and #1609, which lands in the same adapter area first. Earlier revisions: rev 0.2.1 wrote both branches of the close question; rev 0.2 folded a second reader's GO with five musts (a spike on main) and aligned with #1592 round 2; rev 0.1 was against main f74db384e.

## Problem

A host can change keeper membership behind the adapter (`keeper.leave(playerID:clientID:sessionID:)`). The keeper removes the entry and runs OnLeave, but the adapter keeps the session bound under the ended entry's ticket: every later frame passes the membership stamp check and is refused at the keeper's intake as `senderSuperseded`, and nothing tells the client (#1069).

P1 (verified, main f74db384e):

```
P1069 joined=s1 bound=true members=[s1] entry=(c1, s1, epoch 1)
P1069 after keeper-only leave: bound=true members=[s1] entry=nil leaves=1
```

## What exists

- The keeper already reports every entry removal to the adapter, in the step that made it: `KeeperEntryNotice.removed(player, generation)` (`LandKeeper.leaveBegin` → `behavior.entryNotices.post`), delivered as the adapter core's mail `.entryRemoved(player, generation)` through `KeeperEntryNoticeSink` (#546 row c).
- The adapter's machine reads it only as a fence for registrations: `entryMarks[player].retiredThrough` (`AdapterMachine.handleMail`). Nothing unbinds a session from it.

So #1069's option 1 ("tell the adapter") needs no new protocol: the notice is there, and its reader is in the turn core.

## Proposal

1. **The output and its key.** `handleMail(.entryRemoved(p, g))` also emits `.retireSessionsOfEntry(p, g)` for a new key `.entryRetires`, which the same step starts when it isn't live (`if !turn.isLive(.entryRetires) { _ = turn.start(.entryRetires) }`) and nothing ever ends while the adapter lives: the pattern of 1c-2c's `.joinAnswers`. There is no always-live key on main: `.land` is started only by a debug probe (AdapterMachine:372), and an output for a key that isn't live is dropped, counted in `droppedOutputs` (a second reader's spike hit exactly that). A row asserts `droppedOutputs` unchanged across a retire, as r31b does for the join answer.
2. **What the retire ends.** Its flush, in one segment, takes every session the membership coordinator holds under `SenderTicket.entry(g)` for `p` and runs the parts of `endSupersededSession` (TransportAdapter, `supersedeSessions`) that end a session's own state:
   - `failInTurnJoin(sessionID:reason:removeRecord: true)` with a new `JoinFlipError.removedByHost` (a public enum case, which needs no approval);
   - the session's inbound queue ended, its frames counted as dropped. Once #1609 lands this is `endInboundQueue(sessionID)`; until then it is `inboundAfterFlip`, dropped as the supersede drops it today.
     - **Pinning it (Review S1).** #1609's `sessionTicketSiteCensus` covers only the `renew` and `issue` sites. The retire's PR extends it to `sessionTickets.end(` sites: each must call `endInboundQueue` or be listed with its reason, as the census already does for the sites that can't hold a flipped queue.
     - **A row too:** a drain held mid-dispatch when the retire runs. The frame it popped is dropped at its entry check; the frames still queued are counted as dropped.
     - **Name drift:** the census names `joinEndBind`, which 2e deletes (`bindJoin` takes its place). Whichever of #1609 and 2e merges second renames it.
   - `invalidateMembership`, `unregisterSession`;
   - `sessionTickets.end`, the lag state's end (`.lagEnd`), `connectionGenerations` removed;
   - the session inserted into `endedSessions` (its later frames are dropped), and its `memberJoinAttempts` entry removed;
   - a router answer still owed is taken first, as the supersede takes it (#1451). Its frame: the router prebuilds a supersede's JOIN_DENIED before the admission (`JoinAttemptEnd.supersededAnswer`, JoinTimeout.swift:256); the retire needs its own denial, so the router prebuilds a second one (`removedAnswer`) with `removedByHost` at the same point, sent with the close as one writer element as the supersede's is (#1443).
     - **The guarantee (second track MF1).** What the plan promises is exactly-once *ownership*: the answer is taken once, so the retire and the router never both answer. Delivery is best-effort, under the writer's existing rules, as for the supersede. If the writer refuses the element (`OutboundWriter.enqueue` past its byte ceiling or after it finished), the close goes out detached, and the client gets 4018 with no JOIN_DENIED. A failed prebuild is the same close-only case. The router's later answer finds nothing to send. **Row:** the writer at its ceiling when the retire runs: one detached 4018, no JOIN_DENIED, no router answer, `answered` once. A stronger delivery guarantee would be a separate issue covering the supersede and the retire alike.
     - **The router (second track should).** `.removedByHost` joins `.superseded` in two places. It goes in the router's already-answered branch (`LandRouter`, the `.superseded` case that sends nothing, since the adapter owns the answer). And `closesSession` returns `true` for it, so the session is marked refused, and a later frame's handshake-budget 1008 can't overtake the queued denial. It never goes through the generic final-frame failure branch. **Row:** the writer held, and another inbound frame arriving before the 4018 is reported: no 1008, one close.
   - the close: **4018 `removedByHost`**, reason "removed by the host", the same 500 ms close grace as `superseded`, behind the frames queued for the session (`closeSessionBehindQueuedFrames`, as the supersede). A client doesn't rejoin on it by itself: the host removed the player and decides whether it comes back. **4018 is free:** see P2.
3. **The player's own state.** When the retired session was the player's last, the flush also runs `clearPlayerStateIfLastSession(p)`. That call makes one synchronous keeper call: the sync stream's clear (`recordSyncStreamClear(…, outsideTurn: true)` → `keeper.assumeIsolated { $0.submitSyncStream(…) }` when recording is on), as the `.clearPlayerAfterJoinLeave` flush already does. **Row:** recording on, the clear recorded once. What it covers: (sync caches, per-player tables, the sync stream's clear, the initial-sync mark, the slot): a supersede doesn't (its player has the new session), and the spike used it. A player with another session bound keeps its state.
4. **Idempotent by generation.** The adapter's own leaves and disconnects and a takeover's kick have already unbound the session before the notice is stepped, so the flush finds no session under `.entry(g)`; a newer entry of the player is untouched. The spike: with the adapter's disconnect first, the retire found nothing; with the notice held while the adapter disconnects, and in the other order, one end and one OnLeave either way; with g1's notice held while p1 rejoined under g2, s2 stayed bound, and a mutant without the generation compare unbound s2 while the keeper still had p1. That mutant's red is a kept row.
5. **Out of scope.** An `.unfenced` binding isn't retired: no notice names it. That is a registration that read no keeper entry (`registerSession` binds `.entry(g)` when its read found the entry and `.unfenced` only when it found none, TransportAdapter:2113). The flush compares the coordinator's *stored* ticket, since an unfenced registration never downgrades a fenced one (`MembershipCoordinator` 105–110).
   - **The fence**, by an exact compare of (player, `.entry(g)`): a `g1` notice retires a `g1` binding only. A `g2` binding, an `.unfenced` one and another player's are kept.
   - **Two rows on the compare:** the no-compare mutant (§4), and the reverse case, a `g2` removal while a binding still carries `g1`: kept.
6. **Against 2e's cell (#1608).** The retire ends the session's ticket, but it never removes the join answer's record: in 2e only the answer's decision removes that record (a precondition). This is the same as the supersede, which 2e already meets.
   - A decision after the retire reads the ticket as not current, so it lands in the `retired` cell.
     - **Its answer:** the flipped answer comes first; otherwise the waiter's failure, `removedByHost` from `failInTurnJoin`.
     - **Its owed leave by generation:** it finds the entry already gone and is dropped, counted as `notFound` once #1611 lands, with no second OnLeave.
   - **Rows, the retire against the answer's decision and the flip** (the second track's matrix):
     - after the admission, before the decision and the flip: denial and 4018, then the decision lands in `retired`;
     - after a bound decision, before the flip: the waiter resolved with `removedByHost`;
     - after the flip, before the decision: close only, and the decision answers the flip's success;
     - after both: close only, behind the frames already queued.
     Each expects one answer, one 4018 close, one OnLeave and the router's denial at most once. A further row, which the second track left unprobed: an older binding under the same session ID while another join is in progress before its admission.
7. **Phase.** The retire lands after #1609, which touches the same adapter code; 2e (#1608) has merged.

**A lost notice (Review S2).** `KeeperEntryNoticeSink` counts a refused post as `overflowed`. Recovery raises the sink's generation, so stale *reads* can't bind. A lost `.entryRemoved` is never re-derived, though, so its session keeps #1069's bug. That is a watch gap without a relist (Kubernetes' list-watch after "resourceVersion too old"). The fix is a relist: after `recovered`, the keeper posts a snapshot of its current entries (player → generation) in a step of its own, and the adapter retires every binding whose `.entry(g)` isn't in it. That needs a new notice kind on the keeper's side, so it isn't in PR 1. Instead:
- **PR 1:** a **Known limit**, named in the docs' 4018 paragraph: the retire's guarantee holds for *delivered* removal notices. Nothing retires a binding whose notice was lost. A later notice of a newer generation doesn't match it, and only the session's own disconnect, a supersede or the teardown ends it.
- **A row pinning today's outcome:** `.entryRemoved` refused by a full mailbox. It asserts:
  - the binding survives, with no 4018;
  - the sink's generation changes at the recovery;
  - frames after the recovery are refused one by one;
  - a fresh registration after the recovery binds.
- **A follow-up issue for the relist, filed with PR 1 (#1622).** Its row flips the pinned outcome: the session retires after the recovery.

Rows (red first on main): P1 kept (the session unbound after a keeper-only leave, its next action not refused one by one); a newer entry of the player untouched (red under the no-generation-compare mutant); the adapter's own disconnect before and after the notice (one end, one OnLeave); the router's owed answer taken once; the player's state cleared when the session was its last; `droppedOutputs` unchanged across the retire; a notice overflow (a missed notice can't retire, and a read after the recovery doesn't either).

### Two removals the retire leaves alone (rev 0.3.2, found in code)

§4 assumed every removal the adapter didn't ask for is a host's, and that the adapter's own leaves unbind their session before the notice is stepped. The first run of the code refuted both, for two removals:

- **A takeover's kick.** The kick removes the old entry in the newer join's intake. The old session ends as a supersede (4017), either by the kick's retirement (`retireKickedSessionBody`, in the same `.join` step as intake, so before the adapter's core can step any notice) or, when that retirement finds the session not bound under the kicked entry, by the newer session's admission (`supersedeSessions`). In the second case the core stepped the removal between the two and closed the old session with 4018 instead (`RoutedJoinSupersededAtFlipTests`, red). The keeper now posts the kick's removal as its own notice, `KeeperEntryNotice.takenOver(p, g)` (`leaveBegin(byTakeover: true)` from `joinIntakeApply`); the adapter's `.entryTakenOver` raises `retiredThrough` as `.entryRemoved` does and retires nothing. Exits between the kick and the admission: a land failure closes every session (4016); the kick's retirement guards `players[p] == nil`, which the newer join can't break before its insert. A keeper with no attached in-turn adapter has no kick retirement, yet an adapter can still bind its session (the test-only direct `registerSession` surface; Codex's Q4 on the code PR): so the kick posts `takenOver` only when `storedSyncsInTurn` (exactly when `retireKickedSessionBody` acts), and a plain `.removed` otherwise, which the adapter retires with 4018. Every removal has exactly one ender. Row: `unattachedTakeoverRetiresTheOldSession`. Row: the newer join's connection goes after the kick and before its admission, and the old session still ends with 4017.
- **A join answer's owed leave.** The decision has answered the join (the answer is recorded, not yet sent by the router) and leaves its entry by generation (`leaveForJoinAnswer`); the session can still be bound when the notice is stepped, and the retire took the router's owed answer and replaced the decided frame (the landClosed retry hint, an overflow's error and 1000) with "removed by the host" (TakeoverRetiresOldSessionTests' teardown rows and r23c, red). The adapter marks the entry (`ownEntryLeaves`, a set of `EntryOfPlayer`) in the segment that makes the keeper call; the retire skips a marked entry and consumes the mark. After the call returns, a core query takes the mailbox (`.takeMailbox`, a no-op query used only as a mail-first fence: every entry takes the mailbox before its body; it takes a dispatch ordinal, so a recorded adapter core would show one per own leave), so a delivered notice has consumed the mark by then, and whatever is left is dropped in the same segment: a failed leave or a notice lost to a full mailbox leaves no mark. The teardown clears the set too. Who ends the still-bound session: the router's final frame and close then the transport's disconnect (overflow, timeout, onJoinFailed, notAttached); the land's teardown (landClosed); whatever ended its ticket (the retired cell). Review's alternative, a retire that takes only an undecided answer and goes close-only after a decided one, would still replace the decided frame with a bare 4018, so the set stays.

### Review's r0 on the code PR (rev 0.3.2)

- **S1, the land's end.** From `landClosingLatch` on, the teardown owns every session's end: `retireSessions` returns at once, and a host's removal stepped after the latch gives the session the teardown's close, not 4018. Row: `removalAfterTheClosingLatchRetiresNothing` (red without the guard).
- **H1.** The teardown's clear of `ownEntryLeaves` is deleted: the leave's return drops each mark, and a clear while a leave is in flight would drop a live mark. The retire after the latch skips anyway (S1), so no row isolates H1 on its own: its window (after the mark, during the keeper call) has no hold.
- **H2, a retire inside the keeper's step.** The keeper's in-step port calls (`admitJoiningSessionInStep`, `retireSessionInStep`, the in-turn sync and settle phases, …) make adapter core queries, and a query takes the mailbox first. A removal not yet stepped was retired there, and its clear (`recordSyncStreamClear` → `keeper.assumeIsolated { submitSyncStream }`) re-entered the keeper inside its own step, which ended the land (`landShuttingDown`; row `pendingRemovalDuringAnInStepPortCall`, red). The in-step wrappers now count their depth (`keeperStepDepth`), and a retire stepped at depth > 0 is deferred to the adapter's next job (`deferredRetires`), after the keeper's step; it is idempotent by generation there too. Not taken: posting the retire as mail (the next in-step query would take it too), and the in-step `SyncStreamClearSink` (another player's clear in a step chosen by scheduling, which replay would have to reproduce). Main's `.clearPlayerAfterJoinLeave` isn't exposed: it is emitted from an input, and an in-step query takes only mail; the mail-driven `.decideJoinAnswer` flush makes no synchronous keeper call (its keeper calls are in its owed task).
- **S2, a host's raw keeper join.** It goes through `joinIntakeApply`'s takeover (`byTakeover: true`), and `retireKickedSessionBody` ends the old session with 4017 in the same step (the adapter is attached, so `storedSyncsInTurn`). Row: `rawKeeperJoinTakeoverClosesWith4017`.

### Review's r1 and Codex's track on the code PR (rev 0.3.2)

- **Q3 (must-fix): no mailbox-taking query while bound.** A core query takes the mailbox first. `endServerClosedSession` ran `endInboundQueue` before it unbound the session, so a removal notice stepped there retired the session a second time: two queued closes, and the client got 4018 instead of 4017 (Codex's P4 at 0b9b760d4). The supersede's and the retire's end now drop the binding (`invalidateMembership`, `unregisterSession`, the ticket's end) before their first query, after `failInTurnJoin`; the disconnect's own-state end does the same (`endSessionOwnState(_:unbind:)`, its player, member entry and dropped-event count read before). Then a nested retire finds no binding, and `keeperStepDepth` stays only for H2's re-entry into the keeper. Row: `supersedeRacedByAPendingRemoval` (P4 ported; at ba2e90d15 it is green because the admission is in-step and H2 defers it, and red with that deferral disabled; with the unbind-first order it stays green with the deferral disabled). The host's `registerSession` path (`registerBind`) and the join answer's `bindJoin` take the mailbox and end the session in one synchronous segment, so no notice can be pending at their end and the order is equivalent there. The disconnect is not (Codex D3 on the code PR, which corrected this plan's r1 text): its entry takes the mailbox, but its detach is a flow worker that awaits `interimAct`, and the flow fence's read takes no mail, so a removal can be appended in that gap. A hold point there (`disconnectBeforeDetach`) and the row `removalPendingInTheDetachGap` pin it: green with the unbind first, red with the unbind after `endInboundQueue` and H2's deferral kept (kit M13). `removalPendingAcrossTheDisconnect` covers only the entry's take.
- **P1, P2 as rows:** `decidedAnswerOwedLeaveAcrossTheTeardown` (the owed leave held at the keeper's `.leave`, the teardown, the release: the overflow's answer and 1000) and `pendingRemovalAtTheTeardown` (no 4018 after the latch).
- **R1:** a sync stream clear submitted to the keeper from inside its step asserts in debug builds.

### Codex's delta on the code PR (r2)

- **The takeover notice is redundant at this head (kit M3, equivalent).** A kick that posts a plain `.removed` instead of `takenOver` changes nothing observable: the kick's in-step retirement ends the old session through `endServerClosedSession`, which unbinds before its first mailbox-taking query (r1), so the removal, stepped then or deferred, finds no `.entry(g)` binding. A probe at the code PR's r2 head with M3 applied: in the three takeover rows, `sessionsRemovedByHost` stays 0 and the client gets one 4017, the row that holds the old session's flip at the kick included. Generation idempotence does the work; the code PR keeps `takenOver` (no structural change after its GO), and #1333's C-3 collapses the kick's notice into `.removed` (its plan's W5).
- **A second adapter's binding (Codex D5, nit).** Adapter A, unattached, holds a binding for entry g; adapter B takes the keeper's first attachment and then the takeover, whose kick posts `takenOver` to B's sink only, so A keeps its binding. Reaching it needs the test-only `registerSession` on A (no production path binds through an unattached adapter), so it goes with that surface in #1333's C-3 (W10); no code here.
- **The deferred retire runs in a later adapter job**, not necessarily the next one; its generation checks make any intervening work safe (Codex D4's wording).

### The same rule as #1592, from the other side

#1592 round 2 adds `leaveEntryOrIdentity(playerID, generation, clientID, sessionID)` for the adapter's disconnect: the keeper leaves the entry of that generation whatever IDs it carries, and an entry that moved on goes through the identity checks with the plan's IDs, decided in the keeper's own step. The fallback is there because the disconnect is a keeper call and the keeper's entry can move under the adapter (a host's keeper-only leave and rejoin under the session's own IDs moves it to a new generation).

The retire uses **no identity fallback**: it makes no keeper *membership* call (no leave; its only keeper call is the sync stream's clear above); it ends the adapter's own binding, which names exactly one entry (`SenderTicket.entry(g)`). A fallback by IDs would retire a binding the notice doesn't name.

One interaction to pin. #1592's R2 (`rejoinedEntryUnderTheSameIDsIsLeftByDisconnect`): a host's keeper-only leave and rejoin under s1's own IDs, then s1's disconnect leaves the new entry (main: `players=0`; #1592's numbers, read, not re-probed here). With the retire, g1's removal unbinds s1 before g2's insert is stepped, so the later disconnect finds no member and leaves nothing: the g2 entry would stay (`players=1`). A second reader probed it on #1592's 6e86d42ed with a throwaway retire spike (2 s caps):
- the retire as written: R2 ends at `players=1 entry=(c1, s1, epoch 2) 2j/1l`, the epoch-2 entry stays;
- the retire with a kept identity (the retire records (player, client), and the disconnect leaves by identity with the recorded client and s1): R2 `players=0 entry=nil 2j/2l`; R3 (cx, s9) and R3b (c1, s9) are not left; R0 stays `1j/1l` with no second OnLeave.

**The decision: Branch A, close on retire.** The retire closes the session with 4018 after ending its state. The connection's disconnect then finds no member and leaves nothing.

That changes existing rows; the census below lists every one.

**`AdapterLateRegistrationTests.refusedReregistrationPreservesCommittedTransportMapping` (:355–377, second track MF2).** It removes the keeper entry with a raw `keeper.leave` (:372) while a repeat registration is held. It then expects the refused repeat to keep the earlier committed mapping (`[s1]`, active, no holds). That first registration bound `.entry(g)`, so the retire now closes `s1`, and the transport's disconnect removes the mapping. The row's purpose stays: a refused repeat doesn't undo a mapping it didn't insert. So in the retire's PR it holds the retire's close (its output, held at a hold point) while it checks the repeat's rollback. It then releases the close and asserts the mapping gone and one 4018.

**Every raw keeper leave in the tests (Review MF2: the census).** Under Branch A, every keeper-only leave of a session the adapter binds by `.entry(g)` now retires that session and closes it with 4018. Main dbf0abdfa has 22 such calls (`git grep "keeper.(leave|leaveEntry)("` over the Transport and NIO tests). Each gets a verdict:
- **no binding:** the retire finds nothing, unchanged;
- **bound, no adapter read after:** unchanged;
- **bound, reads after:** a new expectation, or a hold on the keeper's notices so the row's original purpose survives.

**The hold (rev 0.3.2, Review's ruling on the code PR).** It parks the *notice*, not the retire's output: the adapter's deliver closure (the one `TransportAdapter` installs with `entryNoticeSink.setDeliver`) parks every notice kind, first in first out, while a test holds it (`holdEntryNoticesForTesting()`, debug builds only, one `ForTesting` declaration). A parked row reads the adapter as it was before the notice: `entryMarks` unchanged, the session still bound. The release posts the parked notices in order through the sink, as if delivered then. While parked, the sink reports each notice accepted, so it stays `live` and no overflow is simulated: the lost-notice row needs a real refusal. A notice the mailbox refuses at the release takes the normal overflow path; the release doesn't retry it. A hold at the retire's flush was the first idea; it would hold the retire after `entryMarks` had moved, so a row could not read the adapter from before the notice.

| Site | Binding at the leave | Verdict |
|---|---|---|
| NIO `MonitorTicketTests` :399, :414 | none (raw keeper joins) | unchanged |
| `AdapterLateRegistrationTests` :219, :393 | none (the registration is held after its read, before its bind) | unchanged: the notice still refuses the bind |
| `AdapterLateRegistrationTests` :372 | `.entry(g)` (the first registration bound) | reads the mapping after: the notices held while the refused repeat's rollback is checked, then released, and the mapping gone and one 4018 expected |
| `HeldLeaveResolverLaneTests` :65, :68 | none (a raw keeper, no adapter) | unchanged |
| `IntakeAdmittedMembershipTests` :272 (`keeperLeave`, 11 callers: T1–T7 and the re-registration rows) | `.entry(g)` (library joins through the adapter) | reads the intake fence's refusals after: these rows test the stamp fence, which still covers the frames stepped between the removal and the retire. Each holds the notices across its frame, so the fence decides as today. One new row lets the retire run first: the frame is dropped as the session's (`endedSessions`), and the client sees 4018 |
| `LandKeeperInputTurnTests` :594 | `.entry(g)` (`simulateRouterJoin`) | reads keeper state and the turn log only; recording is off, so the retire adds no keeper turn: unchanged |
| `LandLifecycleLogTests` :125, `LandManagerTests` :290, :359, `LandReleaseTests` :168 | none (raw keeper joins) | unchanged |
| `LeaveByEntryGenerationTests` :68 (R2) | `.entry(g)` | below |
| `RoutedJoinSupersededTests` :460 | none (A joined on the raw keeper) | unchanged |
| `TakeoverRetiresOldSessionTests` :1283–1284 | `.entry(g)` (`admitJoin`) | reads keeper state only after: unchanged; the retire's close runs after the row's reads |
| `TakeoverRetiresOldSessionTests` :1321 | the old session already superseded by the replacement's admission before the notice | the retire finds no `.entry(old)` binding: unchanged |
| `TransportAdapterBroadcastOnlySyncTests` :61, :108 | none (a keeper on a mock transport) | unchanged |
| `TransportAdapterNewestWinsTests` :468, :470 | none (raw keeper joins) | unchanged |

The retire's PR runs the whole Transport and NIO modules with the retire held off and on; any row this table calls unchanged that turns red is reclassified in the PR body.

**#1592's R2.** A host's keeper-only rejoin under the session's own IDs (`rejoinedEntryUnderTheSameIDsIsLeftByDisconnect`, LeaveByEntryGenerationTests.swift:51) is the host's to leave, as `registerSession`'s contract says. The retire's PR changes R2's expectation from `players=0, 2j/2l` to `players=1, 2j/1l` (the retire runs first), renames the row to say the rejoined entry stays, and names the change in its body. A second row pins the other order: the disconnect takes its leave plan before the removal notice is stepped, so the identity fallback still reaches the rejoined entry, and the retire then finds no binding. The spike's numbers for this branch are quoted above.

Branch B (keep the connection open and record a detached identity) is dropped with the decision; rev 0.2.1 has it.

## #1586, the neighbour

#1586 is fixed by #1592 (55a2570a0: the disconnect leaves by the entry's generation, then by identity in the same step). It was the same seam seen from the other side, but the notice doesn't cover it: the keeper's identity leave drops the mismatched client, so nothing is removed and no notice is posted. Its fix is on the adapter's side: the disconnect's leave already knows the member's entry generation (`LeavePlan.memberEntry`, read before the membership goes) but leaves by IDs when no attempt is in flight (`keeperLeave`). Leaving by that generation (`leaveEntry`) whenever it is known removes the identity compare. Both fixes rest on one rule: the keeper's leave and the adapter's binding name the entry by its generation, never by the IDs.

## Open questions

- ~~Close the unbound session, or leave it connected?~~ Decided: close, with 4018 (Branch A).
- **Pending, with the maintainer, and half moot under Branch A (Review S3):** a host's keeper-only *rejoin* under the same IDs (#1069's "Reach"). Rebinding is moot: the retire has closed the connection, so there is nothing to rebind. What stays is an entry with no session (R2's `players=1`) that only the host's leave removes. While it stays, the land never reaches its empty-room destroy. The plan keeps this **the host's obligation** (`registerSession`'s contract). PR 1 says so in one sentence in the 4018 doc paragraphs (`failure-handling.md`, `transport/README.md`, their `.zh-TW.md` twins) and in `keeper.leave`'s and `registerSession`'s doc comments: a keeper-only rejoin's entry is the host's to leave, and it keeps the land from emptying.

## Pull requests

- **PR 1, the retire (Part of #1069; after #1609; #1608 has merged):**
  - **adapter:** the `.entryRemoved` reader's output and its key, and the flush (§Proposal 1–4);
  - **API:** `SessionClose.Code.removedByHost` (4018) and `JoinFlipError.removedByHost`, both additive public enum cases and named in the PR's Public API list;
  - **router:** the `removedAnswer` it prebuilds;
  - **SDK (Review S4):** a `REMOVED_BY_HOST_CLOSE_CODE` constant, with the same contract as 4017's: the app is told once, a pending action fails with `ConnectionClosedError` carrying 4018, and the SDK opens no new socket. Its doc says not to rejoin by itself, since the host removed the player. A TS test mirrors 4017's (`runtime-row-addressing.test.ts:228`). The SDK reconnects on no close code today; the test pins that for 4018;
  - **docs:** the 4018 line in `docs/core/failure-handling.md`, `docs/transport/README.md` and their `.zh-TW.md` twins;
  - **tests:**
    - R2's changed expectation and its disconnect-first twin;
    - the census's rows (MF2): :372 and the intake fence's rows with the notices held, plus the retire-first intake row;
    - §Proposal's rows, red first on main;
    - the four rows against the decision and the flip (§6);
    - the writer-ceiling row (MF1);
    - the router's held-writer row;
    - the reverse-generation row;
    - the recording row;
    - the held-drain row and the census's `end(` sites (S1);
    - the lost-notice row (S2);
    - the TS 4018 test (S4).
  - Full track: adapter membership and its core.
- **The rejoin answer:** if it is "rebind", that change is a follow-up PR; if it is "host's obligation", nothing more.

## Probes

P2 (rev 0.3): close codes in use, by `git grep`, no build. It ran at 60617c830, which is main 0bffd453b plus this plan's commit and changes no source file. The server uses 4008 and 4010–4017; 4009 and 4015 are unassigned; 4012 and 4013 are reserved. The SDK names 4013, 4016 and 4017. 4018 is used nowhere, so it doesn't collide.


Probes: P1 — `Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P1-keeper-only-leave.swift`, output `P1-keeper-only-leave.out`, main f74db384e: the session stays bound after a keeper-only leave.

Probes: none — rev 0.2.1 quotes a second reader's relayed throwaway run on #1592's 6e86d42ed (the retire as written and with a kept identity, R0/R2/R3/R3b, 2 s caps), as it does its earlier spike on main; rev 0.2 folds a second reader's throwaway spike on main (its numbers quoted in §Proposal 4) and #1592's own rows (read); no probe file was added.


Probes: P2 — `Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P2-close-codes.sh`, output `P2-close-codes.out` (`git grep`, no build). Rev 0.3 also reads three things by `git show`: #1609's head 6201a75cd (`endInboundQueue` on every session end, and its census row); 2e's 25af9596b (the answer's record removed only by its decision; `endSupersededSession`); and #1592's R2 row on main.

Probes: none — rev 0.3.1 folds Review's read: S1 reads #1609's `sessionTicketSiteCensus` at 6201a75cd (`git show`: `renew`/`issue` sites only, `joinEndBind` named); S2 reads `KeeperEntryNotices.swift` (`overflowed`/`recovered`) on main; S4 reads the SDK's 4017 test and `git grep -i reconnect sdk/ts/src` (no reconnect by close code); no new probe file.

Probes: P2 rerun at rev 0.3.1's head after the rebase on dbf0abdfa (its output replaced: the earlier header named a commit the rebase dropped). Rev 0.3.1's second-track folds read three things on main dbf0abdfa by `git show`: TransportAdapter:2113 (`registerSession`'s ticket); `AdapterLateRegistrationTests` :355–377; and `OutboundWriter.enqueue`'s refusals. No new probe file.

Probes: none — rev 0.3.2 is the code PR's plan edit: its two findings (a takeover's kick, a join answer's owed leave) came from the code's own test rows on the first run (`RoutedJoinSupersededAtFlipTests`, TakeoverRetiresOldSessionTests' teardown rows and r23c red), which are kept as the PR's rows, with the takeover's worst-exit row added; the mail-first fence query is named from Review's read of TurnActor (`beginEntry` → `takeMailBeforeStep`); no probe file.

Probes: none — rev 0.3.2's r0 fold: S1, H2 and S2 are answered by the PR's own rows (H2's and S1's red on 0b9b760d4 before the fix), no probe file.

Probes: none — rev 0.3.2's r1 fold ports Codex's probes P1, P2 and P4 on the code PR as rows, red first where the fold changes the outcome (P4 with H2's deferral disabled, Q4's unattached row at ba2e90d15); no probe file.
Probes: none — r2 records Codex's delta on the code PR: its D3 detach-gap probe ported as the row `removalPendingInTheDetachGap` (red under kit M13), and the M3 probe at the code PR's r2 head (three takeover rows, sessionsRemovedByHost 0 and one 4017 with M3 applied); no probe file.
