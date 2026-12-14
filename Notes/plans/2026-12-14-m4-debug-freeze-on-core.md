# Plan: the debug freeze on the adapter's core (#1312 M4, B2 row A29)

Rev 0, plan only. Base: main at 18fafb19; line references are at that commit unless they name #1556's head (`f47035476`). It expands the outline in `2026-12-14-action-reply-fence.md` §5 "M4" and answers its open questions (Codex r1 M8).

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

`Notes/plans/probes/2026-12-14-m4-debug-freeze/P2-census.sh` lists every entry, every field and its writers, and the paths that don't exist. What it finds:

**Entries.** Three production callers, all from the admin routes through `NIOLandServer` (`NIOLandServer.swift:347, 352, 357`): `debugFreeze()`, `debugProjection(playerID:)` and `debugResume(freezeToken:)`.
- `isDebugFrozen()`, `setDebugFreezeAutoResumeTimeout(_:)` and `setDebugFreezeSettleDeadline(_:)` have no production caller. They are public, and tests call them (6, 4 and 4 files).
- The `isDebugFrozen` that `LandKeeper.swift:1467` calls is the keeper's own, not the adapter's.

**In-step reads.** Two functions are called from inside the keeper's port calls, on the shared executor:
- `debugDeferSyncIfFrozen()` (TA:4351, in `runSyncPhaseInTurnResult`, reached from `runSyncPhaseInTurn`, `+LandKeeperTransport.swift:88`). It reads the count and writes `deferredSyncNow`.
- `debugIsCurrent(_:)` (TA:7760, in `runSettlePhase`, reached from `runSettlePhaseInTurn`, `:101`). It reads the generation and the count.

Both can run while the adapter's own core is in a segment. The repair and the lag sync call `syncTurnNow` from a flow worker's `interimAct` (`TransportAdapter+Flows.swift:261, 278`), which runs "in the fence's segment" (`Flow.swift:276`). A core query from there is refused, and the refusal ends the land (TA:4619, `case .query: stops = core.isStepping || core.isReading`). So **neither read can become a core query** (§2.6).

**Fields and writers** (P2's list, TA lines):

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

**Holds.** The freeze awaits five holds: `.settleBeforeCommit` (7668) and `.settleBeforePublish` (7691) in the settle; `.resumeAfterSync` (7828) in the resume; `.debugFreezeAutoResumeFired` and `.debugFreezeAutoResumeStale` (7867, 7870) between the timer's sleep and its check.

**Paths that don't exist** (no rows for them, §4):
- **The adapter core's end.** No adapter step ends `.land`, and nothing calls `endAll` (P2: "(none)"). A freeze outliving the core is unreachable; M4 adds no row for it.
- **A reevaluation keeper's settle.** A reevaluation keeper takes no transport (`LandKeeper.swift:258`), so its settle turn never runs.
- **The setters during a freeze.** They take effect "at the next freeze" (TA:7617, 7622, the setters' doc). No production caller sets them.

## 2. Design

### 2.1 The record and the keys

`AdapterMachine` gets one optional record, plain data:

```swift
package struct AdapterFreeze: Sendable {      // @PlainData
    var generation: UInt64                     // this span's, as today's `generation`
    var token: String                          // the caller's UUID, made outside the step
    var count: Int
    var settled: FreezeSettledFacts?           // tickId, membershipEpoch: what the response needs
    var deferredSyncNow: Bool
}
var freeze: AdapterFreeze? = nil
var freezeGeneration: UInt64 = 0               // bumped by each span's first freeze; never reset
```

- **Keys:** `Key.freeze` is live while a record exists. Its request is the settle, and its timer is the auto-resume. `Key.freezeResume(UInt64)`, one per released generation, carries the resume's requests (§2.4).
- **A barrier key** `BarrierKey.freezeSettled(UInt64)`: the callers waiting for a span's settle.
- **The settled copy** (`any StateNodeProtocol`) can't be stored in a `@PlainData` model (`PlainData.swift:6–8`: no existential unless its protocol refines `PlainData`). It lives on the flow behavior (`AdapterFlowBehavior`, a class the adapter owns), in a slot keyed by generation (`FreezeSettledSlot`, a `Mutex`). Only the settle's result step writes it, and only the release step clears it. `debugProjection` reads it with the record's generation.

### 2.2 The entries

- **`debugFreeze()`:**
  1. The entry makes the token (`UUID().uuidString`, outside any step), reads the two configured durations and the adapter's attachment, and asks the core `query(.freezeAdmit(token:autoResume:settleDeadline:attachment:))`.
  2. The step:
     - With no record: it bumps `freezeGeneration`, makes the record, starts `.freeze`, makes the settle request under it (§2.3) and sets the mirror (§2.6).
     - Every admission: `count += 1`, and the timer is re-armed at `now + autoResume` (§2.5).
     - It answers `.freezeAdmitted(generation, token, count, reused, settled: Bool)`.
  3. A settled span answers the caller at once; otherwise the caller waits with `sendAndWait(.awaitFreezeSettled(generation), cancellation: .ignoresCancel)` (today's `settleTask.value` ignores the caller's cancellation too).
  4. After the wait, it reads the record: a released or newer span throws `.released`, as TA:7562 does. Otherwise it builds the response.
- **`debugResume(freezeToken:)`:** `query(.freezeResume(token:))`. A token that doesn't match the live record's is a no-op. The last reference released runs the release (§2.4) in the same step.
- **`debugProjection(playerID:)`:** a `core.read` of the record and the slot. It stays a synchronous read: its only callers are admin routes, outside any segment.
- **`isDebugFrozen()`:** a `core.read`.
- **The setters** stay actor fields, as configuration read by the next `debugFreeze()` entry and carried in its query. No freeze state moves onto them.

### 2.3 The settle, a request under `.freeze`

The worker (`perform(.freezeSettle(...))`) runs today's `debugSettle` body (TA:7644–7705) up to its publish:
- `keeper.debugDrain(generation:timeout:)`;
- the writer wait;
- the hold `.settleBeforeCommit`;
- `keeper.settleTurnErased(attachment:fence:)`, looping on `.refused(.writerBusy)`;
- the hold `.settleBeforePublish`.

It returns `.freezeSettleResult(generation, Result<Settled, any Error>)`. The ticket checks after each await (TA:7650, 7665, 7687) go away:
- **A release ends `.freeze`.** The core cancels the worker (`AbandonedWorkerCancellationTests`: "A key's end cancels its request's worker"), so a writer wait or a retry ends at once, as today's `settleTask?.cancel()` does.
- **A late result doesn't step.** The worker's result, if it comes, is late (P1 c): it never reaches the handler of the next span's request, even though that span uses the same key.

This is refusal by absence: what was the ticket is now the key's generation.

**The result step:**
- **Success, with the record live:** the step reads the land's end facts first. These are the publish's three nonisolated reads (TA:7697–7698: `keeper.failure ?? outputGate.failure`, `keeper.isDraining`), through a behavior closure, so they are still read in the publish's segment.
  - A failed or closing land is answered as a failure (below).
  - Otherwise the step writes the slot and `settled`, and releases `.freezeSettled(g)`'s waiters with `true`.
- **Failure:** the step runs the release with the error (§2.4). Every waiter is answered with that error. Today each failing caller drops its own reference and the last one releases (TA:7551–7559). Every reference held when the settle fails belongs to a caller still waiting on it: a reference added after a success doesn't wait, and a resume that dropped the last reference released the span already. So today's outcome is also "the failure releases the span, and every waiter gets the error". **Assumption**, settled by row f3.
- **The publish's `debugFreezeKeepsEventsUnsent`** (TA:7699) is dropped. The release reads it anyway (TA:7807; §2.4 reads it in the resume worker), and it reads it later than the publish, so it sees at least the events the publish saw. **Assumption**, settled by the existing row "An auto-resume between the settle's turn and its publish still delivers the events the freeze kept" (TransportAdapterDebugFreezeTests:778).

### 2.4 The release and the resume

**The release step** (the last resume, the timer, or a failed settle):
- `turn.end(.freeze)`: the settle request is cancelled and the timer dropped, a fire already on its way included (P1 b).
- Every `.freezeSettled(g)` waiter is answered: `.released`, or the settle's error.
- The record goes, and the slot is cleared for `g`.
- The mirror's generation is cleared, and its `syncDeferred` taken (§2.6).
- It starts `.freezeResume(g)` and makes the resume request under it, carrying `deferred = record.deferredSyncNow || taken`.

**The resume, two requests under `.freezeResume(g)`:**
1. **`.freezeKeeperResume(g, deferred)`:** the worker awaits `keeper.debugResume(generation: g)`, then reads `debugFreezeKeepsEventsUnsent` on the adapter (a read, not an act), and returns `runSyncNow = deferred || keepsEventsUnsent`.
   - **Its step, with a live record** (frozen again meanwhile): `record.deferredSyncNow ||= runSyncNow`, then `turn.end(.freezeResume(g))`. That is today's TA:7813–7815.
   - **Otherwise:** the second request.
2. **`.freezeResumeSync(g, runSyncNow)`:** the worker runs today's `debugResumeInTurn` (TA:7823–7849):
   - the optional `syncTurnNow(attachment:reason: .resume)`;
   - the hold `.resumeAfterSync`;
   - then it returns the result.
   - **Its step:** with a live record, or a back-pressure or failed result, it ends the key. Otherwise it makes the third request, `.freezeJoinSync`: its worker checks `hasJoinsAwaitingSyncIsolated()` and awaits `keeper.requestJoinSyncTurn()`. Its result step ends the key.

**The keys stay separate.** A refreeze doesn't end a resume: `.freezeResume(g)` isn't `.freeze`, as today's release goes on across a refreeze. Two releases close together (g, then g+1) run two resumes under two keys, as today's two `debugReleaseFreeze` calls do.

### 2.5 The timer (P1)

The auto-resume is `.freeze`'s key timer: `turn.timer(at: now + autoResume, for: .freeze, .freezeAutoResume)`.
- **Each admission re-arms it.** One timer per key; a new one replaces the old (`Turn.swift:242–245`). The replaced fire never steps: P1 a (a later replacement) and P1 b (a replacement, an end or a supersede while the old fire's wake is held after the clock woke).
- **This answers M8's "one generation can't tell an old timer from a new one".** The core's timer ticket is the identity, so no `autoResumeGeneration` is kept.
- **The fire's step:** with a live record, the release runs, plus an output for `flush` that logs the warning (TA:7873–7876).
- **Without a live record** it does nothing. This case is unreachable: the release ends the key, and the end drops the timer.

### 2.6 The in-step reads: a mirror, not a query

`debugDeferSyncIfFrozen()` and `debugIsCurrent(_:)` run inside the keeper's port calls, possibly inside the adapter core's segment (§1), so they can't ask the core. They read a mirror on the flow behavior instead: `FreezeMirror`, a `Mutex<(generation: UInt64?, syncDeferred: Bool)>`.
- **Writers:**
  - The admission step sets `generation` when it makes the record.
  - The release step clears `generation` and takes `syncDeferred`.
  - The in-step defer sets `syncDeferred` when `generation != nil`, from inside the keeper's synchronous turn, on the shared executor. Today's write of `deferredSyncNow` (TA:7630) is the same write, also from inside that turn.
- **Readers:**
  - `debugIsCurrent(g)` is `generation == g`.
  - `debugDeferSyncIfFrozen()` sets `syncDeferred` when frozen.

Every writer and reader runs on the shared executor, one at a time, so a read sees the last step's value. The keeper's drain flag works the same way (`KeeperTurnSide.swift:224`, `sharedDrainFlag`).

**Rejected: mail.** Posting the deferral to the core's mailbox would keep the write in a step. But a full mailbox refuses a post (TA:1461 logs one), and a lost deferral is a lost sync. Credited mail (`2026-12-13-d0-credited-mail.md`) isn't merged.

### 2.7 Every entry and its remover

| Entry | Removed by |
|---|---|
| the record, `Key.freeze` | the release step (`turn.end(.freeze)`) |
| the settle request | the key's end (cancelled), or its result |
| the timer | the next admission (replaced), the key's end, or its fire |
| `.freezeSettled(g)` waiters | the success step, or the release step |
| the slot's copy for `g` | the release step |
| the mirror's generation and `syncDeferred` | the release step |
| `Key.freezeResume(g)` and its requests | the resume's last step (each branch ends the key) |

Nothing is removed by a key alone from a callback that can outlive its span: each step acts on the live record and its own generation.

### 2.8 Refusal by absence

- A stale token: no live record matches it, and nothing happens (`debugResume`).
- A late settle result: the core doesn't step it (P1 c).
- A stale timer: it never fires (P1 a, b).
- A projection without a freeze: no record, `notFrozen`.
- An in-step settle of a released span: the mirror's generation is nil or newer, `.refused(.notCurrent)`.

No generation is compared where an absence answers.

## 3. What becomes unreachable

- **The window between the timer's wake and its check** (today's `.debugFreezeAutoResumeFired` hold, TA:7867) is gone: the fire is one step. Its two holds are deleted. The rows that used them to wait for a fire use the core's clock instead (the adapter's `init(clock:)`, TA:1194; `HeldTurnClock.move(to:)` for a fire that is due but undelivered). The row that used `.debugFreezeAutoResumeStale` becomes P1 b's case on the adapter.
- **A caller's reference dropped by its own failed wait** (TA:7551–7559) no longer exists: the failure step releases the span.
- **The publish's ticket check** (`ifCurrent`, TA:7694) becomes the key's generation: a late result doesn't step.

## 4. Rows

The fates of TransportAdapterDebugFreezeTests' 29 rows (at #1556's head) are kept with their meaning, rewritten as needed:
- **The auto-resume rows** (397, 438, and the `Fired` arms of 511, 603, 778, 862, 900) move to the held clock: the timer is armed when the clock logs its sleep; it fires with `advance(to:)`; a "fire on its way" is `move(to:)` plus a later step.
- **The settle hold rows** (511–1034) keep `.settleBeforeCommit` and `.settleBeforePublish`: both stay in the worker.
- **#1556's R9 row** (991) and the detached-attachment row (966) are kept as #1556 left them.

New rows, red first where today's code allows:
- **f1:** a restart extends the timer: freeze, wait half the timeout, freeze again; the first deadline passes with the span still frozen; the second releases it (P1 a on the adapter).
- **f2:** a resume and a due fire, `move(to:)` then `debugResume`: the span is released once, the keeper's resume runs once, and the later `advance` steps nothing (P1 b).
- **f3:** two waiters and a failing settle (a land failure before the keeper turn): both get the failure, the span is released once, and `keeper.debugResume` runs once. Settles §2.3's assumption.
- **f4:** a release and a refreeze while the old settle's worker is held at `.settleBeforePublish`: the old result never publishes over the new span (P1 c). This is today's row 900, kept.
- **f5:** a refreeze while the release's keeper resume is held: the deferred sync is carried into the new span and runs at its release (TA:7813–7815).
- **f6:** a lag sync's in-step phase while frozen (the `interimAct` path, §1): it defers, nothing ends the land, and the resume syncs. A core query here would end the land; the mirror doesn't.

## 5. Replay (M9)

The adapter core isn't replayed (the keeper is). The rows M9 asks for:
- **The settle's port call** (`runSettlePhaseInTurn`, `+LandKeeperTransport.swift:101`): its keeper turn runs only on a live keeper; a reevaluation keeper takes no transport (`LandKeeper.swift:258`).
- **The publish step's reads** of the land's end (`keeper.failure`, `outputGate.failure`, `keeper.isDraining`): set-once flags, read in the adapter's step. Not a keeper input, so nothing is recorded.
- **The mirror's write from the in-step defer:** adapter state, written inside the keeper's sync turn as today. The keeper's record of that turn doesn't change.

## 6. Mutants (for the cloud)

- **The settle request made under `.land`** instead of `.freeze`: the release doesn't cancel it, and f4 goes red.
- **The admission doesn't re-arm the timer:** f1 goes red.
- **The release leaves the mirror's generation set:** the next settle phase of an ordinary sync defers forever (row 834 goes red).
- **The failure step answers only the first waiter:** f3 goes red.
- **The resume's first step ignores a live record:** f5 goes red (the deferred sync runs into the frozen span).

## Probes

- `Notes/plans/probes/2026-12-14-m4-debug-freeze/P1-timer-orders.swift` (run by `P1-timer-orders.sh`, output in `P1-timer-orders.out`): the core's key timer and request under the orders the freeze needs:
  - a: a later replacement drops the earlier fire;
  - b: a replacement, an end or a supersede while the old fire's wake is held after the clock woke: the old fire never steps;
  - c: a request whose key is ended and started again: the old result is late, and only the new one steps.
- `Notes/plans/probes/2026-12-14-m4-debug-freeze/P2-census.sh` (output in `P2-census.out`): §1's census, at main 18fafb19.
- Cited, not re-run:
  - `AbandonedWorkerCancellationTests` ("A key's end cancels its request's worker");
  - `MailboxTests` 1–3 (for the rejected mail design);
  - `DeadlineTimerTests` 12 (a replaced, ended, superseded or `endAll`-dropped timer releases its input at once).

## Pull requests

- **One code PR, after #1556 merges** (§0). It contains:
  - the record, the keys, the entries, the settle and resume requests, the timer and the mirror;
  - the removal of `debugFreezeState`'s actor fields (the setters' two durations stay), `debugFreezeTickets`, the two `Task`s, and the two auto-resume holds;
  - §4's rows, and §6's mutants listed in its body for the cloud.
- It comes after M2 and M3 in the order of `2026-12-14-action-reply-fence.md` §6, unless Main reorders: M4 shares no file region with them except `AdapterMachine`'s enums.
