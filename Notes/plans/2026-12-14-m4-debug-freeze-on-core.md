# Plan: the debug freeze on the adapter's core (#1312 M4, B2 row A29)

Rev 1.1, plan only. Base: main at ba1efb32. Line references are at 18fafb19 unless they name #1556's head (`f47035476`): Sources didn't change between the two except `TurnDomain.swift`, and P2 was rerun at main ba1efb32. It expands the outline in `2026-12-14-action-reply-fence.md` §5 "M4" and answers its open questions (Codex r1 M8).

**Rev 1.1** answers Codex's confirm on rev 1 (d999f9b5f: one must left, M2). Review's round on rev 1 found the same defect on its own, with a third arm: a failed g1's late caller got `.released`. A single `freezeEnded` record couldn't hold two overlapping resume chains: an admission cleared it while an older chain still ran, and a chain's end cleared the newer one's flag. Rev 1.1 keeps the ended spans per generation, each removed only by its own chain's end and its own callers' second entries (§2.1, §2.2, §2.4), adds both of Codex's orders to f0 and f0b, and adds Review's refreeze row to f0b. Review's nit: the two in-step queries' answers emit nothing (§2.6).

**Rev 1** folds in Review's round on rev 0 (8ec553458: 1 must, 1 should) and Codex's (5 must, 7 should, 4 nit):
- **Review's must:** `debugFreeze()` makes two core entries, so the second re-checks the record before it parks: the condition-variable predicate rule (§2.2). `debugResume` follows the same rule (Codex M2).
- **Codex M1, probed red on today's code (P5):** a cancelled settle's keeper drain freezes the keeper over a newer generation, and the older resume then thaws it. The keeper's half changes after all (§2.9), with that order as a red-first row (f11).
- **Codex M2, confirmed by probe (P6):** the last `debugResume`, and a failed freeze's callers, are answered when the resume chain ends, as today's caller awaits `debugReleaseFreeze` (§2.4).
- **Codex M3, probed (P3):** on all four paths that reach the in-step reads (the settle, an ordinary sync, the repair, the lag sync), the adapter core is neither stepping, reading nor in a segment. The mirror is dropped: both reads are core queries, and the record is the one source of truth (§2.6).
- **Codex M4, refuted by probe (P4):** an event queued while the publish is held survives a nested freeze, an ordinary sync, the repair and the lag sync; it is still present at the held release and delivered after the resume. So rev 0's drop of the publish's sample stands. The release's sample moves into the release's own segment, today's place (§2.4).
- **Codex M5:** the two durations move into the model, set through steps, read at admission; a set doesn't re-arm a live timer (§2.1, §2.5).
- **The shoulds:** P2's writer regex and its test readers (S1); P1 c's distinct payloads (S2); P1's completion markers and exact logs (S3); a post-wake hold and a completion event for f2 (S4); the failure barrier, registered per generation (S5); the deferred bit is one bit, the record's, with the mirror gone (S6); the attachment read at each keeper call (S7).
- **The nits:** "three requests"; the sync phase at TA:4351; the probe headers; the probe directory renamed `-on-core`.
- **Review's should:** f4 gets a `.settleBeforeCommit` arm. **Review's answers:** the publish's read of the land's end through a behavior closure is fine. Its mirror assert has no subject now that P3 dropped the mirror.

**What moves.** Today the adapter's half of the debug freeze is actor code:
- one struct on the actor, `debugFreezeState` (TA:1056);
- one ticket table, `debugFreezeTickets` (TA:1061);
- two `Task`s the actor keeps: the settle (TA:7536) and the auto-resume timer (TA:7856).

After M4, the freeze is a record in `AdapterMachine`, under a core key. The settle is a request under that key, the auto-resume timer is that key's timer, and the release ends the key. The keeper's half (`freezeStep`, `resumeStep`, KM:1524, 1599) is on the keeper's core already and doesn't change.

## 0. Where M4 depends on #1556

M4's pull request comes after #1556 merges, and it is written against #1556's API:
- **The settle presents the adapter's attachment.** At #1556's head the settle calls `keeper.settleTurnErased(attachment: keeperAttachment, fence:)`. The settle request carries the attachment the admission step read (§2.3), so a detach between the admission and the settle's keeper turn is refused `.notCurrent`, as it is at #1556's head.
- **The resume's deferred sync presents it too:** `syncTurnNow(attachment:reason:ticket:)` (#1556's TA diff).
- **A keeper never attached refuses the settle.** At #1556's head, `.refused(.notCurrent)` becomes `DebugFreezeError.released`: #1556 rewrote the row "A keeper never attached settles through the adapter it syncs with" (TransportAdapterDebugFreezeTests:991) as "#1522 R9: a keeper never attached refuses the adapter's settle". M4 keeps that row as #1556 left it (§4).
- **The settle phase runs on the one attached adapter.** `runSettlePhaseInTurn` (`TransportAdapter+LandKeeperTransport.swift:101`) is reached only through the attachment. M4 changes what it reads (§2.6), not who reaches it.

Nothing in M4 needs #1556's attach-once rule itself. The dependency is the attachment parameter on the keeper calls.

## 1. Today: the reachability census (P2)

`Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P2-census.sh` lists every entry, every field and its writers, and the paths that don't exist. What it finds:

**Entries.** Three production callers, all from the admin routes through `NIOLandServer` (`NIOLandServer.swift:347, 352, 357`): `debugFreeze()`, `debugProjection(playerID:)` and `debugResume(freezeToken:)`.
- `isDebugFrozen()`, `setDebugFreezeAutoResumeTimeout(_:)` and `setDebugFreezeSettleDeadline(_:)` have no production caller. They are public, and tests call them (6, 4 and 4 files).
- The `isDebugFrozen` that `LandKeeper.swift:1467` calls is the keeper's own, not the adapter's.

**In-step reads.** Two functions are called from inside the keeper's port calls, on the shared executor:
- `debugDeferSyncIfFrozen()` (TA:4351, in `runSyncPhaseInTurnResult`, reached from `runSyncPhaseInTurn`, `+LandKeeperTransport.swift:88`). It reads the count and writes `deferredSyncNow`.
- `debugIsCurrent(_:)` (TA:7760, in `runSettlePhase`, reached from `runSettlePhaseInTurn`, `:101`). It reads the generation and the count.

Rev 0 read `Flow.swift:276` ("in the fence's segment") as: both can run while the adapter's core is in a segment, where a query is refused (TA:4619). That was wrong (Codex M3). A flow worker's act closes its read before its body (`Flow.swift:3289, 3315`), and the refusal checks `isStepping || isReading`, not the segment. P3 reads the three flags at both reads on every path that reaches them, and all are false (§2.6).

**Fields and writers** (P2's list, TA lines; assignments only, `==` excluded since rev 1):

| Field | Written by | Removed by |
|---|---|---|
| `count` | freeze (7538), the caller's error path (7554), resume (7603), release (7798) | release |
| `generation`, `token` | the first freeze of a span (7531, 7532) | never (kept; the next freeze bumps them) |
| `settleTask` | the first freeze (7536) | release (7803), cancelled |
| `settled` | the first freeze (7533, cleared), the publish (7700) | release (7804) |
| `deferredSyncNow` | the in-step defer (7630), the publish (7699), release (7808, 7814) | release |
| `autoResumeTask`, `autoResumeGeneration` | every freeze call (7853, 7856) | release (7800, 7801) |
| `autoResumeTimeout`, `settleDeadline` | the two setters (7619, 7624) | never (configuration) |

The ticket is issued at 7535, checked after each await (7650, 7665, 7687), checked at the publish (7694, `ifCurrent`), and ended by the release (7797).

**Test readers** (rev 1, Codex S1). Besides TransportAdapterDebugFreezeTests (`autoResumeTask`, `settled`, `generation`, `deferredSyncNow`), five rows in four files read `debugFreezeState` directly: TransportAdapterRequestedSyncTurnTests:239, 247 and TransportAdapterJoinFlipTests:926, 945 (`deferredSyncNow`), TransportAdapterPendingEventsAcrossCyclesTests:718 (`deferredSyncNow`), and TransportAdapterSyncBackPressureTests:336 (`token`). The code PR gives them a test read of the record (`freezeForTesting`) instead.

**Holds.** The freeze awaits five holds: `.settleBeforeCommit` (7668) and `.settleBeforePublish` (7691) in the settle; `.resumeAfterSync` (7828) in the resume; `.debugFreezeAutoResumeFired` and `.debugFreezeAutoResumeStale` (7867, 7870) between the timer's sleep and its check.

**Paths that don't exist** (no rows for them, §4):
- **The adapter core's end.** No adapter step ends `.land`, and nothing calls `endAll` (P2: "(none)"). A freeze outliving the core is unreachable; M4 adds no row for it.
- **A reevaluation keeper's settle.** A reevaluation keeper takes no transport (`LandKeeper.swift:258`), so its settle turn never runs.
- **The setters during a freeze.** They take effect "at the next freeze" (TA:7617, 7622, the setters' doc). No production caller sets them.

## 2. Design

### 2.1 The record and the keys

`AdapterMachine` gets one optional record, plain data, and the freeze's configuration:

```swift
package struct AdapterFreeze: Sendable {      // @PlainData
    var generation: UInt64                     // this span's, as today's `generation`
    var token: String                          // the caller's UUID, made outside the step
    var count: Int
    var settled: FreezeSettledFacts?           // tickId, membershipEpoch: what the response needs
    var deferredSyncNow: Bool                  // the deferred bit (§2.6)
    var awaiting: Int                          // callers whose second entry is still to come (rev 1.1)
}
var freeze: AdapterFreeze? = nil
var freezeGeneration: UInt64 = 0               // bumped by each span's first freeze; never reset
/// Each released span that someone still needs (rev 1.1): its outcome, whether its resume chain
/// still runs, and how many callers' second entries are still to come (§2.2).
var freezeEnded: [UInt64: FreezeEnded] = [:]   // FreezeEnded: (outcome, resuming: Bool, awaiting: Int)
var freezeAutoResumeTimeout: Duration          // from DEBUG_FREEZE_TIMEOUT_SECONDS at init
var freezeSettleDeadline: Duration = .seconds(10)
```

- **`freezeEnded[g]`** (rev 1.1, Codex's confirm on rev 1) is keyed by generation, so overlapping chains don't share one record.
  - **Written by:** the release step, with `resuming: true` and `awaiting` carried from the record.
  - **`awaiting`:** the callers that will make a second entry for `g`. An admission that doesn't answer `settled` adds 1 to the record's `awaiting`, as does the last `debugResume` that releases.
  - **Removed by:** the entry for `g` is removed when `resuming` is false and `awaiting` is 0. Only `g`'s chain end and `g`'s own second entries change it, and no admission or other generation touches it.
- **`FreezeOutcome`** is plain data: `.released`, `.settleTimedOut`, `.landClosed`, `.landFailed(LandFailure)`, `.outputClosed(LandFailure?)`. These are the errors the settle throws today (TA:7650–7700), and the caller's entry maps each back to the error it throws today.
- **Keys:** `Key.freeze` is live while a record exists. Its request is the settle, and its timer is the auto-resume. `Key.freezeResume(UInt64)`, one per released generation, carries the resume's requests (§2.4).
- **Barrier keys**, per generation (Codex S5): `BarrierKey.freezeSettled(UInt64)`, the callers waiting for a span's settle; `BarrierKey.freezeResumed(UInt64)`, the callers waiting for a released span's resume chain.
- **The settled copy** (`any StateNodeProtocol`) can't be stored in a `@PlainData` model (`PlainData.swift:6–8`: no existential unless its protocol refines `PlainData`). It lives on the flow behavior (`AdapterFlowBehavior`, a class the adapter owns), in a slot keyed by generation (`FreezeSettledSlot`, a `Mutex`). Only the settle's result step writes it, and only the release step clears it. `debugProjection` reads it with the record's generation.
- **The durations** (Codex M5) are the model's. `setDebugFreezeAutoResumeTimeout(_:)` and `setDebugFreezeSettleDeadline(_:)` send a control input that sets them. The next admission reads them; a set doesn't touch a live span (§2.5). Today a test sets the timeout mid-freeze, after the fire (TransportAdapterDebugFreezeTests:920), so its next freeze doesn't resume: that meaning holds.

### 2.2 The entries

- **`debugFreeze()`, two entries:**
  1. The entry makes the token (`UUID().uuidString`, outside any step) and asks the core `query(.freezeAdmit(token:))`.
  2. The admission step:
     - With no record: it bumps `freezeGeneration`, makes the record, starts `.freeze`, and makes the settle request under it (§2.3). It leaves `freezeEnded` alone (rev 1.1).
     - Every admission: `count += 1`. The timer is armed at `now + freezeAutoResumeTimeout`, re-arming a live one (§2.5).
     - It answers `.freezeAdmitted(generation, token, count, reused, settled: Bool)`. Unsettled, it adds 1 to the record's `awaiting`: this caller's second entry is still to come.
  3. A settled span answers the caller at once. Otherwise the caller sends `sendAndWait(.awaitFreezeSettled(g), cancellation: .ignoresCancel)`. Today's `settleTask.value` ignores the caller's cancellation too.
  4. **The await step re-checks before it parks** (Review's must). The settle's result step can run between the two entries.
     - **The record of `g` is live and settled:** answer `true` now; a waiter that only parked would miss the release, a lost wakeup.
     - **Live, not settled:** park on `.freezeSettled(g)`, taking 1 from the record's `awaiting` (the release carries the rest).
     - **No record of `g`, and `freezeEnded[g]` exists:** its outcome. A failure with `resuming` set parks on `.freezeResumed(g)` until `g`'s chain ends (§2.4); otherwise the step answers at once (a success outcome answers `.released`, as TA:7562 does today). Either way it takes 1 from `awaiting`, and removes the entry once nothing needs it. Today's late caller holds its own span's `settleTask` (TA:7544), so it gets that span's error, not `.released`, also after a newer span began.
     - **Live and settled:** it also takes 1 from `awaiting`.
     - **No record of `g` and no `freezeEnded[g]`:** unreachable while `awaiting` counts this caller; the step answers `.released` and trips a debug assert.
  5. After the answer, the entry reads the record: a released or newer span throws `.released`, as TA:7562 does. Otherwise it builds the response.
- **`debugResume(freezeToken:)`, two entries** (Codex M2):
  1. `query(.freezeResume(token:))`. A token that doesn't match the live record's answers `.notMatched(count)`, and a reference that isn't the last answers `.dropped(count)`. The last one runs the release (§2.4) in the same step and answers `.released(g)`.
  2. After `.released(g)`, the entry sends `sendAndWait(.awaitFreezeResumed(g))`. Its step re-checks `freezeEnded[g]`: `resuming` set → park on `.freezeResumed(g)`; otherwise answer now. Either way it takes 1 from `awaiting` (the releasing query added it), and removes the entry once nothing needs it. Only then does `debugResume` return `resumed: true`. Today's last resume returns after `debugReleaseFreeze` (TA:7606–7607): the keeper resumed, the deferred sync ran, and the joins' turn was requested. Rows read the keeper right after (TransportAdapterDebugFreezeTests:332–335, 500–501).
- **`debugProjection(playerID:)`:** a `core.read` of the record and the slot. It stays a synchronous read: its only callers are admin routes, outside any segment.
- **`isDebugFrozen()`:** a `core.read`.
- **The setters:** control inputs (§2.1).

### 2.3 The settle, a request under `.freeze`

The worker (`perform(.freezeSettle(g, fence))`) runs today's `debugSettle` body (TA:7644–7705) up to its publish:
- `keeper.debugDrain(generation:timeout:)`;
- the writer wait;
- the hold `.settleBeforeCommit`;
- `keeper.settleTurnErased(attachment:fence:)`, looping on `.refused(.writerBusy)`;
- the hold `.settleBeforePublish`.

**The attachment** (Codex S7) is read at each keeper call, through an isolated helper on the adapter (`keeperAttachment` read and the call made in one segment), as #1556's settle reads it at its call (#1556's TA:7679). An attach between the admission and the settle's keeper call is seen by that call; row f9 pins the order. The resume's sync reads it the same way, at its call (#1556's TA:7836).

It returns `.freezeSettleResult(g, Result<Settled, FreezeOutcome>)`. The ticket checks after each await (TA:7650, 7665, 7687) go away:
- **A release ends `.freeze`.** The core cancels the worker (`AbandonedWorkerCancellationTests`: "A key's end cancels its request's worker"), so a writer wait or a retry ends at once, as today's `settleTask?.cancel()` does. **The worker's keeper call isn't retracted:** a drain it already submitted runs on (Codex M1, §2.9).
- **A late result doesn't step.** The worker's result, if it comes, goes to `handleLateResult` (P1 c, with distinct payloads): it never reaches the handler of the next span's request, even though that span uses the same key.

This is refusal by absence: what was the ticket is now the key's generation.

**The result step:**
- **Success, with the record live:** the step reads the land's end facts first. These are the publish's three nonisolated reads (TA:7697–7698: `keeper.failure ?? outputGate.failure`, `keeper.isDraining`), through a behavior closure, so they are still read in the publish's segment.
  - A failed or closing land is answered as a failure (below).
  - Otherwise the step writes the slot and `settled`, releases `.freezeSettled(g)`'s waiters with `true`, and emits `.freezePublished(g)`.
- **The publish's events-kept sample** (TA:7699) is dropped, as in rev 0. The release samples it in its own segment (§2.4, today's TA:7807). Codex M4 asked whether an event the publish saw can be gone by the release. P4 shows it isn't: an event queued while the publish is held survives a nested freeze, an ordinary sync, the repair and the lag sync, is present at the held release, and is delivered after the resume. Row f7 keeps that order.
- **Failure:** the step runs the release with the outcome (§2.4).
  - **The failure barrier** (Codex S5): `.freezeSettled(g)`'s waiters are released once, by `flowHostRelease(where: { $0 == .freezeSettled(g) })`, which removes each waiter as it returns it (`Barrier.swift:244–255`). Each is re-parked on `.freezeResumed(g)` with the outcome in its hold payload, and answered once more, when the chain ends. A waiter is answered exactly once: the release removes it from the first key before it parks on the second.
  - **Why the failure releases the span:** today each failing caller drops its own reference, and the last one releases (TA:7551–7559). Every reference held when the settle fails belongs to a caller still waiting on it: a reference added after a success doesn't wait, and a resume that dropped the last reference released the span already. So today's outcome is also "the failure releases the span, and every waiter gets the error". **Assumption**, settled by row f3 (both callers parked first).

### 2.4 The release and the resume

**The release step** (the last resume, the timer, or a failed settle):
- `turn.end(.freeze)`: the settle request is cancelled and the timer dropped, a fire already on its way included (P1 b).
- `.freezeSettled(g)`'s waiters: `.released` for a resume's or the timer's release; the settle's outcome for a failed settle (§2.3, re-parked until the chain ends).
- The record goes, and the slot is cleared for `g`. `freezeEnded[g]` = `(outcome, resuming: true, awaiting: record.awaiting)`, plus 1 when a `debugResume` query releases.
- The deferred bit is taken: `deferred = record.deferredSyncNow`.
- It emits `.freezeReleased(g, deferred)`. `flush` reads `debugFreezeKeepsEventsUnsent` in the release's segment (today's TA:7807) and sends `.freezeResumeStart(g, runSyncNow: deferred || keepsEventsUnsent)`. That step starts `.freezeResume(g)` and makes the chain's first request.

**The resume chain, three requests under `.freezeResume(g)`** (rev 1: "three", the nit):
1. **`.freezeKeeperResume(g, runSyncNow)`:** the worker awaits `keeper.debugResume(generation: g)`.
   - **Its step, with a live record** (frozen again meanwhile): `record.deferredSyncNow ||= runSyncNow`, then the chain ends. That is today's TA:7813–7815.
   - **Otherwise:** the second request.
2. **`.freezeResumeSync(g, runSyncNow)`:** the worker runs today's `debugResumeInTurn` (TA:7823–7849) up to its join check: the optional `syncTurnNow(attachment:reason: .resume)`, then the hold `.resumeAfterSync`, and it returns the result.
   - **Its step:** with a live record, or a back-pressure or failed result, the chain ends. Otherwise, the third request.
3. **`.freezeJoinSync(g)`:** its worker checks `hasJoinsAwaitingSyncIsolated()` and awaits `keeper.requestJoinSyncTurn()`. Its result step ends the chain.

**The chain's end, on every branch:** `turn.end(.freezeResume(g))`, `freezeEnded[g].resuming = false` (this chain's own generation only), the entry removed if `awaiting` is 0, and `.freezeResumed(g)`'s waiters released and answered. That is the resume's caller with `true`, and a failed settle's callers with their outcome. Each branch above ends the chain exactly once, and no branch ends without it.

**The keys stay separate.** A refreeze doesn't end a resume: `.freezeResume(g)` isn't `.freeze`, as today's release goes on across a refreeze. Two releases close together (g, then g+1) run two resumes under two keys, as today's two `debugReleaseFreeze` calls do. Each has its own `freezeEnded` entry, so neither's end or admission touches the other's (rev 1.1).

### 2.5 The timer (P1)

The auto-resume is `.freeze`'s key timer: `turn.timer(at: now + autoResume, for: .freeze, .freezeAutoResume)`.
- **Each admission re-arms it**, with the model's timeout at that admission (Codex M5): a set between admissions changes the next arm only. One timer per key; a new one replaces the old (`Turn.swift:242–245`). The replaced fire never steps: P1 a (a later replacement) and P1 b (a replacement, an end or a supersede while the old fire's wake is held after the clock woke).
- **This answers M8's "one generation can't tell an old timer from a new one".** The core's timer ticket is the identity, so no `autoResumeGeneration` is kept.
- **The fire's step:** with a live record, the release runs, plus an output for `flush` that logs the warning (TA:7873–7876).
- **Without a live record** it does nothing. This case is unreachable: the release ends the key, and the end drops the timer.

### 2.6 The in-step reads: core queries (P3)

`debugDeferSyncIfFrozen()` (in the sync phase, TA:4351) and `debugIsCurrent(_:)` (in the settle phase, TA:7760) run inside the keeper's port calls. P3 read `[isStepping, isReading, isInSegment]` of the adapter's core at both, on every path that reaches them: the settle worker's keeper turn, an ordinary sync phase (the keeper's loop or a requested sync), the repair's `interimAct` and the lag sync's. All are `[false, false, false]`, so a query there isn't refused (TA:4619). Both become core queries, through `lagQuery`'s guard (`refusesNestedCoreEntry`):
- `.freezeIsCurrent(g)`: `.applied(record?.generation == g)`.
- `.freezeDeferSync`: with a live record, it sets `record.deferredSyncNow` and answers `.applied(true)`; otherwise `.applied(false)`. A query may change the model in its answer, as `.lagTimerAfterPass` does (AdapterMachine:394–396).

The record is the one source of truth: no mirror, no second deferred bit.

**Their answers emit nothing** (rev 1.1, Review's nit): no output, request, timer or wait, so the segment that answers them has nothing to flush inside the keeper's turn. A debug assert in the two answers checks that the turn's staged products are unchanged.

**A refused query** would mean a new path reaches the reads with the core stepping or reading. The guard ends the land through the keeper (`refuseNestedQuery`), as for any nested entry; the read answers as an unfrozen adapter would (`false`, no deferral), and row f6 pins the four paths.

**Rejected:** a mirror on the flow behavior (rev 0), because P3 shows it isn't needed and it would be a second source of truth. Mail, because a full mailbox refuses a post (TA:1461), and a lost deferral is a lost sync.

### 2.7 Every entry and its remover

| Entry | Removed by |
|---|---|
| the record, `Key.freeze` | the release step (`turn.end(.freeze)`) |
| the settle request | the key's end (cancelled), or its result |
| the timer | the next admission (replaced), the key's end, or its fire |
| `.freezeSettled(g)` waiters | the success step, or the release step (re-parked on `.freezeResumed(g)` for a failure) |
| `.freezeResumed(g)` waiters | the chain's end (every branch) |
| `freezeEnded[g]` | `g`'s chain end and `g`'s callers' second entries, once `resuming` is false and `awaiting` is 0 |
| the slot's copy for `g` | the release step |
| the durations | never (configuration, set through steps) |
| `Key.freezeResume(g)` and its requests | the resume's last step (each branch ends the key) |

Nothing is removed by a key alone from a callback that can outlive its span: each step acts on the live record and its own generation.

### 2.8 Refusal by absence

- A stale token: no live record matches it, and nothing happens (`debugResume`).
- A late settle result: the core doesn't step it (P1 c).
- A stale timer: it never fires (P1 a, b).
- A projection without a freeze: no record, `notFrozen`.
- An in-step settle of a released span: `.freezeIsCurrent(g)` finds no record of `g`, `.refused(.notCurrent)`.

No generation is compared where an absence answers.

### 2.9 The keeper's half: an older generation can't freeze over a newer one (Codex M1, P5)

Ending `.freeze` cancels the settle worker but doesn't retract a keeper call it already submitted: `debugDrain` ignores the caller's cancellation (`KeeperOwner.swift:584–592`). The keeper's `freezeStep` checks only `generation > debugReleasedGeneration` before it sets `debugActiveGeneration` (KM:1537–1542). P5 reproduces the order on today's code:
1. admit g1;
2. release g1 (its keeper resume not yet applied);
3. admit g2, whose drain sets the keeper's active generation to 2;
4. g1's drain arrives, passes the released check, and sets it to 1;
5. resume 1 thaws the keeper, while the adapter still holds g2.

**The fix**, in `freezeStep`: a generation older than the active one is refused, `.released`, and changes nothing:

```swift
guard generation > debugReleasedGeneration, generation >= (debugActiveGeneration ?? 0) else { … .released … }
```

Then step 4 is refused, and step 5's `resumeStep` finds `debugActiveGeneration == 2 != 1`, so it records the release of 1 and thaws nothing (KM:1605–1609).
- **The other orders:**
  - g1's drain before g2's: g2's drain replaces it, as above.
  - g1's drain after resume 1: the released check refuses it, as today.
- **The keeper's actor path** (`LandKeeper.swift:1406`) has the same check. Only a reevaluation keeper reaches it, and that keeper takes no transport (`LandKeeper.swift:258`), so no adapter freezes it. It gets the same guard only if the differential pair compares the two paths' freeze answers (the code PR checks KeeperCoreDifferentialTests); no row of its own.
- **This bug is today's**, so f11 is red on main before the change.

## 3. What becomes unreachable

- **The window between the timer's wake and its check** (today's `.debugFreezeAutoResumeFired` hold, TA:7867) is gone: the fire is one step. Its two holds are deleted. The rows that used them to wait for a fire use the core's clock instead (the adapter's `init(clock:)`, TA:1194; `HeldTurnClock.move(to:)` for a fire that is due but undelivered). The row that used `.debugFreezeAutoResumeStale` becomes P1 b's case on the adapter.
- **A caller's reference dropped by its own failed wait** (TA:7551–7559) no longer exists: the failure step releases the span.
- **The window between `debugFreeze()`'s two entries is reachable**, so the await step re-checks (§2.2). It isn't removed; it is answered.
- **The publish's ticket check** (`ifCurrent`, TA:7694) becomes the key's generation: a late result doesn't step.

## 4. Rows

The fates of TransportAdapterDebugFreezeTests' 29 rows (at #1556's head) are kept with their meaning, rewritten as needed:
- **The auto-resume rows** (397, 438, and the `Fired` arms of 511, 603, 778, 862, 900) move to the held clock: the timer is armed when the clock logs its sleep; it fires with `advance(to:)`; a "fire on its way" is `move(to:)` plus a later step.
- **The settle hold rows** (511–1034) keep `.settleBeforeCommit` and `.settleBeforePublish`: both stay in the worker.
- **#1556's R9 row** (991) and the detached-attachment row (966) are kept as #1556 left them.

New rows, red first where today's code allows:
- **f0** (Review's must): a caller held between its admission and its await entry (a hold in the entry, `.freezeBetweenEntries`), one arm per outcome. Settled first: it is answered `true` at once, not parked. Failed first: it gets the settle's error after the chain ends, not `.released`. Released and refrozen first: `.released`. Rev 1.1 adds Codex's two orders. (a) Release g1 with its keeper resume held, admit g2, then g1's second entry: it parks until g1's chain ends, not answered at once. (b) Release g1, admit g2, g2's settle fails, g1's chain ends while g2's resume is held: g2's late failure caller is answered only at g2's chain end.
- **f0b** (Codex M2): the last `debugResume` returns only after the chain's end. Rev 1.1, Review: the resume's caller held between its two entries while a refreeze admits g2; its second entry parks until g1's chain ends. And two overlapping chains (g1's and g2's), each caller answered at its own chain's end. With the keeper's resume held (`.freezeKeeperResume` held in its worker), `debugResume` hasn't returned; after the hold, `keeper.isDebugFrozen()` is false when it returns. One arm per branch: a refreeze, back-pressure, a failed sync, and the join turn.
- **f1:** a restart extends the timer: freeze, wait half the timeout, freeze again; the first deadline passes with the span still frozen; the second releases it (P1 a on the adapter).
- **f2:** a resume and a due fire, `move(to:)` then `debugResume`: the span is released once, the keeper's resume runs once, and the later `advance` steps nothing (P1 b). Codex S4: `move(to:)` doesn't wake the sleeper, unlike P1 b's held wake, so f2 gets a second arm with a post-wake hold (`HeldTurnClock` gains `holdAfterWake`, as `TestClock` has), and both arms wait for the chain's end (`debugResume` returning) as the completion event.
- **f3:** two waiters, both parked first (the barrier's waiter count is 2), and a failing settle (a land failure before the keeper turn): both get the failure, once each, the span is released once, and `keeper.debugResume` runs once. Settles §2.3's assumption.
- **f4:** a release and a refreeze while the old settle's worker is held at `.settleBeforePublish`: the old result never publishes over the new span (P1 c). This is today's row 900, kept. Review's should: a second arm held at `.settleBeforeCommit`; the old worker is cancelled before its keeper turn, which refuses it (`.notCurrent`), and nothing publishes.
- **f5:** a refreeze while the release's keeper resume is held: the deferred sync is carried into the new span and runs at its release (TA:7813–7815).
- **f7** (Codex M4): a publish with events kept, a release whose keeper resume is held, and a refreeze: the deferred sync is carried into the new span and runs at its release.
- **f8** (Codex S6): the deferred bit set by an ordinary sync phase while frozen (`.freezeDeferSync`): the release runs the deferred sync; and none set: it doesn't (`keepsEventsUnsent` false).
- **f9** (Codex S7): an attach (or a detach) between the admission and the settle's keeper call: the call presents the attachment current at the call.
- **f10** (Codex M5): the timeout set mid-freeze doesn't re-arm the live timer; the next admission arms with it.
- **f11** (Codex M1, red on today's code): §2.9's order, with holds before the old settle's drain submit and before the keeper resume. The keeper stays frozen for g2 (`debugActiveGeneration == 2`, `isDebugFrozen()`), and g1's drain answers `.released`.
- **f6:** P3's four paths as rows: a sync phase (ordinary, repair, lag) while frozen defers, nothing ends the land, and the resume syncs; a settle phase of a released span is refused `.notCurrent`.

## 5. Replay (M9)

The adapter core isn't replayed (the keeper is). The rows M9 asks for:
- **The settle's port call** (`runSettlePhaseInTurn`, `+LandKeeperTransport.swift:101`): its keeper turn runs only on a live keeper; a reevaluation keeper takes no transport (`LandKeeper.swift:258`).
- **The publish step's reads** of the land's end (`keeper.failure`, `outputGate.failure`, `keeper.isDraining`): set-once flags, read in the adapter's step. Not a keeper input, so nothing is recorded.
- **The in-step queries** (`.freezeIsCurrent`, `.freezeDeferSync`): adapter state, asked from inside the keeper's sync and settle turns, as today's reads are. The keeper's record of those turns doesn't change.
- **§2.9's keeper change:** `freezeStep` is a keeper step; its new refusal changes no recorded input, as a freeze isn't recorded (a reevaluation keeper never freezes).

## 6. Mutants (for the cloud)

- **The settle request made under `.land`** instead of `.freeze`: the release doesn't cancel it, and f4 goes red.
- **The admission doesn't re-arm the timer:** f1 goes red.
- **`.freezeIsCurrent` answers true for any live record**, not only `g`'s: f4's `.settleBeforeCommit` arm goes red.
- **§2.9's guard removed:** f11 goes red.
- **The failure step answers only the first waiter:** f3 goes red.
- **The await step parks without re-checking:** f0's settled-first arm hangs (bounded, red).
- **The last `debugResume` answers before the chain's end:** f0b goes red.
- **The resume's first step ignores a live record:** f5 goes red (the deferred sync runs into the frozen span).

## Probes

- `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P1-timer-orders.swift` (run by `P1-timer-orders.sh`, output in `P1-timer-orders.out`): the core's key timer and request under the orders the freeze needs:
  - a: a later replacement drops the earlier fire;
  - b: a replacement, an end or a supersede while the old fire's wake is held after the clock woke: the old fire never steps;
  - c: a request whose key is ended and started again: the old result (tag 1) goes to `handleLateResult`, and only the new one (tag 2) steps. Rev 1: distinct payloads (Codex S2), a completion marker in a and exact logs in b (S3).
- `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P2-census.sh` (output in `P2-census.out`): §1's census. Rev 1: assignments only, plus the test readers (Codex S1); rerun at main ba1efb32.
- P3–P6 ran on the measurement host for Codex's musts, in the tree of commit c1c33428 (branch `probe/1565-codex-r0`, not for merge; code = main 4f766aa7, plus probe tests and test seams that each `.sh` header describes). Each `.sh` reruns its test from a worktree of that commit; each `.out` holds its lines of the run (debug, Swift 6.4.3, macOS arm64).
  - `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P3-in-step-flags.sh` (`.out`): `[isStepping, isReading, isInSegment]` is `[false, false, false]` at both in-step reads on the settle, ordinary, repair and lag paths. The red lines are the refuted hypothesis (a query there would be refused). §2.6.
  - `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P4-events-survive.sh` (`.out`): an event queued while the publish is held survives a nested freeze, an ordinary sync, the repair and the lag sync, is present at the held release, and is delivered after the resume (passed). §2.3.
  - `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P5-stale-drain.sh` (`.out`): g2's drain sets the keeper's active generation to 2; g1's cancelled settle drains after it and sets 1; resume 1 thaws the keeper (`resume1 nil false`) while the adapter holds g2. Red is the finding: today's bug. §2.9.
  - `Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core/P6-resume-completion.sh` (`.out`): with the adapter's keeper resume held, today's last `debugResume` hasn't returned (the expectation that it had fails). §2.2, Codex M2.
- **CI and P3–P6's commit:** the Plan index workflow checks out with `fetch-depth: 0` (`.github/workflows/plan-index.yml:80`), which fetches every branch, so `probe/1565-codex-r0` is a remote-tracking branch there and c1c33428 is reachable (`scripts/check-plan-probes.sh:254–268`). The branch stays on origin while this plan cites it.
- Probes: none — rev 1.1 changes the ended spans' bookkeeping only (§2.1, §2.2, §2.4). The two orders it fixes come from Codex's executable model of rev 1's transitions, run on the measurement host against a running-set oracle (red at its `state.parks(1) == state.running.contains(1)` and `state.parks(2) == state.running.contains(2)`); rows f0 and f0b hold both orders against the code.
- Cited, not re-run:
  - `AbandonedWorkerCancellationTests` ("A key's end cancels its request's worker");
  - `MailboxTests` 1–3 (for the rejected mail design);
  - `DeadlineTimerTests` 12 (a replaced, ended, superseded or `endAll`-dropped timer releases its input at once).

## Pull requests

- **One code PR, after #1556 merges** (§0). It contains:
  - the record, the keys, the entries, the settle and resume requests, the timer, and the two in-step queries;
  - the removal of `debugFreezeState` (the durations move into the model), `debugFreezeTickets`, the two `Task`s, and the two auto-resume holds;
  - §2.9's keeper change;
  - §4's rows, and §6's mutants listed in its body for the cloud.
- It comes after M2 and M3 in the order of `2026-12-14-action-reply-fence.md` §6, unless Main reorders: M4 shares no file region with them except `AdapterMachine`'s enums.
