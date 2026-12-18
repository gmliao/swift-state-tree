# B3-1c PR 1: the adapter's decision state into its model (#546)

Status: open · rev 0.3 · plan only. Base: main `7f465b162`; spec v6.14 (`origin/plan/b31c-v6` @ `c5748d0a8`, §1 and DI-1–DI-3); 0a (#1694, head `9f129c01c`); 0b (the adapter's `Owed`/`runOwed`, implemented on the mac-mini, local head `7e3fc845a`, its plan `origin/plan/0b-adapter-commands` @ `17d0d2c5a`). Line references are at `7f465b162` unless marked. `TA` = `TransportAdapter.swift`, `OUT` = `TransportAdapter+Outbound.swift`, `F` = `TransportAdapter+Flows.swift`, `MC` = `MembershipCoordinator.swift`, `AM` = `AdapterMachine.swift`.

**Rev 0.2 (Review's NOT YET on rev 0, review 6403926475):** one PR, cut by sites, not by fields (§6, Q2); every new query sits first in its segment, its mailbox take before the site's first write, with the site's guards in its step, and a table names each site's position (§2.4, MF1, MF2); the detach moves wholly in one query, and row D-mail pins mail stepped at its take (MF1); the start key as `JoinAttemptEnd`'s stand-in is a fact (§1.2, P3 (c)(d), Q3).

The spec fixes what moves and the conditions on it (§1, four conditions, rows O1–O6, M1′, M2′, "both readers"). It leaves four things open, which this plan settles for Review:
- **the model's layout:** one sub-struct, its fields and types, and which non-plain parts stay in host tables (§1);
- **how actor code reaches the model:** one query family for writes, `core.read` for reads, by caller context (§2);
- **the cut:** one pull request, its commits ordered (§6; rev 0's 1a/1b cut is withdrawn, Q2);
- **the order key:** `Comparable` on `SessionID`, `PlayerID` and `ClientID`, and a `SortedSet` beside `SortedMap` (§3, Q1).

## 0. Facts (P1, P2)

- **The census** (P1, grep-based at `7f465b162`): every write and iteration site of the moved fields, by context (an interim act, an in-step port call, `flush`, a `perform` worker, host code). The counts per field and context are in §4; the full table with path:line is the probe file.
- **No ID type is `Comparable`** (P2 (a)). `SortedMap` needs a `Comparable` key (P2 (b)), has no production user yet, and there is no `SortedSet`. Today's deterministic orders all sort by `rawValue` (P2 (c): nine sites, including the coordinator's `sessionIDs(for:)` and `sessionID(for:)`).
- **An interim act runs between steps.** `flowActIsolated` reads the core, then calls the body (P2 (f)); no entry is open. So an act's model write is a top-level answered query, as the spec's condition 2 says.
- **Plain data** (P1 §5, P2 (e)): `GenerationTable`, `SessionTicket`, `SessionLifeKey`, `JoinAttemptIdentity`, `SessionID`, `PlayerID`, `ClientID` are plain. Not plain: `KeeperJoinHandle`, `JoinAttemptEnd` (a class compared by identity), the `joinResponse` closures, `Task`s, `any Error`, `ContinuousClock.Instant` (no conformance; the turn core's `TurnInstant` has one), `AuthenticatedInfo`, `PlayerSession`, `EncodedFrame`. `EndedSessionSet` keeps a tuple array. `SenderTicket` (a `package enum`) had no `@PlainData` marker. **Rev 0.3: settled by the code PR's compile** (commit `aacb4f3a6` on the local branch): the model's `admittedTickets` doesn't compile without it, so the code PR adds `@PlainData` to `SenderTicket` (package, no public change; its cases are `entry(Epoch)` and `unfenced`, both plain).

## 1. The layout

One new sub-struct on the model, `AdapterMachine.sessions: AdapterSessions` (`@PlainData`), in a new file `AdapterMachine+Sessions.swift`. Its mutating functions are the model functions the spec names; nothing else writes it.

### 1.1 Membership: the coordinator's state, as the one copy

| Coordinator field (MC:39–57) | Model field | Type | Why that type |
|---|---|---|---|
| `sessionToPlayer` | `players` | `SortedMap<SessionID, PlayerID>` | iterated: `allJoinedEntries()` (reconcile, "in membership order"), `joinedSessions`, `sessionIDs(for:)` |
| (new) reverse index | `sessionsByPlayer` | `SortedMap<PlayerID, SortedSet<SessionID>>` | `sessionIDs(for:)` is the hottest reader (21,653 calls in the census run, scratch prototype `3b4b231cd`); today an O(n) filter plus a sort |
| `sessionToClient` | `clients` | `SortedMap<SessionID, ClientID>` | iterated: `connectedSessions`, `sessionID(for clientID:)` (a filter plus a sort today) |
| `admittedTickets` | `admittedTickets` | `[SessionID: SenderTicket]` | key-only |
| `membershipVersionByPlayer`, `…BySession` | same names | `Dictionary` | key-only |
| `slotToPlayer`, `playerToSlot` | same names | `Dictionary` | key-only: `allocatePlayerSlot` probes by key (`while slotToPlayer[slot] != nil`) |
| `membershipEpoch` | `membershipChangeCount` | `UInt64` | renamed so no reader confuses it with `AM.membershipEpoch` (AM:340, the teardown epoch; spec §1) |
| `sessionToAuthInfo` | **stays on the host** | `[SessionID: AuthenticatedInfo]` on the adapter | its one reader is `preparePlayerSession` (host code for LandRouter:1134, before the join's flow), no validate or apply reads it (the 12-17 census, C4). Condition 4's first case: no `PlainData` conformance on `AuthenticatedInfo`. Its writers (`connectClient`, `registerClient`, `registerPlayer`) and its removals stay where they are, beside the query that writes the rest |

`MembershipCoordinator` is deleted. `EventSendingPipeline` takes a read view (a borrowed `AdapterSessions`) instead of the coordinator, from the adapter's `core.read` (§2.2).

### 1.2 Join records and session ends

| Today (TA) | Model field | Model type | Host table (non-plain), key |
|---|---|---|---|
| `connectionGenerations` :227 | `connectionGenerations` | `[SessionID: UInt64]` (key-only) | — |
| `endedSessions` :230 (`EndedSessionSet`, OUT:364) | `ended` | `EndedSessions`: the set, a capacity, and the insertion log as `[EndedSessionEntry]` (a named struct for today's tuple) | — |
| `sessionTickets` :615 | `tickets` | `GenerationTable<SessionLifeKey>` (already plain) | — |
| `inboundClosedSessions` :645 | `inboundClosed` | `Set<SessionID>` (never iterated, P1) | — |
| `memberJoinAttempts` :246 | `memberJoinAttempts` | `[SessionID: UInt64]` | — |
| `joinAttempts` :829 | `joinAttempts` | `[SessionID: JoinAttemptProjection]`: `state` (with `Epoch`), `left`, `closed`, `transportAsked`, `mappedGeneration`, `mappingOwner`, `boundInStep`, `clearedEndedMark`, the replaced generation, `attempt`, `connectionGeneration`, `requestedPlayer`, and the start key. Iterated only by two `contains` (TA:2575, 3835): order-free, stays a `Dictionary` with today's `// unordered: count-contains` | `joinAttemptHosts[startKey]`: `handle`, `authInfo`, `joinResponse`, `joinDeadline`, `attemptEnd` |
| `joiningSessions` :803 | `joining` | `SortedMap<SessionID, JoiningDecision>`: `playerID`, slot, `ticket`, `inTurn` (its plain part). Iterated with order-sensitive results (TA:5747's loop can throw, so which session's encode error ends the plan depends on the order; TA:2270's `first(where:)`), so sorted | `joiningHosts[SessionID]`, checked against the ticket: `heldEvents`, `heldBytes`, `deferredInbound`, `deferredInboundBytes` (spec Q2), and `inTurn.attemptEnd` |
| `pendingJoinStarts` :3090, `nextJoinStartKey` :3093 | `joinStarts`, `nextJoinStartKey` | `[UInt64: JoinStartProjection]`: session, client, connection generation, attempt, `refusedByCheck` (count-only reader) | `joinStartHosts[startKey]`: `playerSession`, `authInfo`, `joinResponse`, `joinDeadline`, `attemptEnd`, `completion`, `refusal` |
| `routerAnswerOwed` :2020 | `routerAnswerOwed` | `[SessionID: UInt64]`: the owing attempt's start key | the `JoinAttemptEnd` object, in `joinAttemptHosts[startKey]` |

- **The start key carries identity** (spec: "the start key always means the `UInt64`"). `JoinAttemptEnd` is compared by identity today (`===`). In the model the start key stands for it. **A fact (P3 (c), (d); Review's Q3):** there is one construction, the router's per-attempt record (`var end = JoinAttemptEnd()`, LandRouter.swift:190); `admitJoin` refuses an already-ended one before any start exists (TA:3043–3045, `staleJoinAttemptsRefused`) and otherwise records the start's key on it (`attemptEnd.recordMembershipItemKey(key)`, TA:3047). So every end that reaches a start has exactly one start key. The code PR checks that `routerAnswerOwed`'s and `inTurn`'s writers store only an end that went through TA:3047; row S1 pins it.
- **`joinDeadline` stays on the host** (a `ContinuousClock.Instant`). It is read by the flip's wait for the rest of the budget, which is host code. A model reader would need a `TurnInstant`; none exists in PR 1.
- **What doesn't move** (spec §1): per-player sync state, `pendingFlipTimeouts` (PR 2 deletes it), the auth cache.

## 2. How actor code reaches the model

### 2.1 Writes: one query family, one query per site

`AdapterMachine.Query.sessions(SessionsWrite)`, answered by `Answer.sessions(SessionsAnswer)`. `SessionsWrite` is an enum with one case per **site's whole write**, not per field. A site that writes four fields today makes one query whose step makes the four writes, so the writes stay in one step, as they are in one actor segment today.

How each context makes that query (P1's contexts):

| Context | Form | Owes (0b) |
|---|---|---|
| HOST: adapter code called by another actor, or a `perform` worker after its hop (DI-1) | a top-level `query` | handed off at its end |
| ACT: inside an interim act's body | a top-level `query` from the act's segment (§0: no entry is open); the act's later reads see it | the same |
| FLUSH: from `flush` | an in-segment `query` (no entry) | join the enclosing entry's hand-off |
| INSTEP: from the keeper's step through `assumeIsolated` (admission, retirement, `noteJoinInputsConsumed`, the sync phase) | a nested `checkedQuery` (0a H4: hands off at its own end) | before the keeper's step returns |
| MACHINE | the model function directly | — |

- **A refused nested `checkedQuery`.** `acceptsEntry` refuses a nested entry into a core whose mailbox is replayed or recorded. No production adapter core is (spec DI-3's assumption). The code PR checks it with a debug assertion on every INSTEP site and the census row O3; a refusal in release fails the land through `closeAndNoteOutsideTurn`, as a lost decision.
- **Today's in-step writes are synchronous actor writes**, so moving them into a nested `checkedQuery` keeps their order. The nested entry's own outputs, if any, follow 0a H5's deferred class; the `sessions` steps make none.
- **Cost:** a write site becomes an entry. An estimate, not counted: a few per join (connect, admission, bind, flip, end) and per disconnect; none per frame (the outbound filter is a read). The release A/B (§6) measures it.

### 2.2 Reads: `core.read`, by context (condition 1)

- **Between steps, in `flush`, in an act, in a `perform` worker after its hop:** `core.read { $0.sessions… }`. The 12-17 census measured 0 of 104,972 coordinator calls inside an adapter step, so no reader needs a machine function in PR 1.
- **Inside an adapter step:** the model function on `self`. None today.
- **Off the actor:** none (the coordinator is `private let`, TA:605).
- **`EventSendingPipeline`** (11 uses) gets the view from one `core.read` per call of its two entries (TA:4299, 4489), not one per lookup.
- **The outbound filter** (`enqueueFrames`, OUT:56) reads `ended` with one `core.read` per batch, the A/B's named point (spec §1, Performance).

### 2.3 "Both readers" (the exit criterion)

The host keeps no writable mirror. The six acts read through `core.read` in their segment, and the model's own readers read `self`. Row B1 (§5) reads one field per moved table from both sides at the same decision point.

### 2.4 Where each query takes the mailbox (MF1, MF2)

A top-level query begins an entry, and `beginEntry` takes the adapter's mailbox before the step (P3 (a), TurnActor.swift:208–225). A nested entry doesn't take it (P3 (a): `if binding.nested && entry != .explicitReceive { return }`), and an in-segment query is no entry (P3 (b)). So only HOST and ACT sites' queries add a take; INSTEP (nested `checkedQuery`) and FLUSH (in-segment) sites add none.

The pending mail includes `.entriesListed`, `.entryRemoved` (TA:1433–1434) and `.joinAnswered` (TA:3295); their steps' outputs are flushed in the same entry, and `flush` reads actor state. The rule for every HOST and ACT site:
- **First in its segment.** The site's query is its first statement that reads or writes moved state. Its take therefore runs before any of the site's writes, so mail stepped there sees the session as it was before the site, the state any earlier entry (the flow's own begin, P3 (f)) already exposed to the same mail.
- **The guards in the step.** Whatever the site checks before writing today (generation, ticket, record state) moves into the query's step, after the take, so a decision never rests on a read made before mail was stepped.
- **The whole write in one step.** Every moved field the site writes today is written by that one step. After the query, the segment runs host code only, reading the query's answer and host tables keyed by the start key or checked against the ticket the answer carries.

| Site (context; P1) | Today's segment | Query, position | Mail at its take: why it sees no half-written session |
|---|---|---|---|
| `disconnectDetach` (ACT D, F:257; TA:1605–1660) | guards (generation), `endSessionOwnState` (ended marks, the join's fail), the unbind, then `.lagEnd`/`.actionsEnd` core queries | `.detach(session, client, generation)` first; the guards, the ended marks, the unbind and the lag/actions ends in its step | the take precedes every write: mail sees the session exactly as the disconnect flow's begin entry (P3 (f), `sendAndWait(.disconnect)`) left it, which mail can already see at that begin today. Row D-mail |
| `disconnectClear` (ACT C, F:264) | `releasePlayerSlotIfUnused` reads `sessionIDs(for:)` and `joinAttempts`, then releases | `.releaseSlotIfLast(player, ending:)` first; the reads and the release in its step | a mail step that binds or retires a session of the player runs before the read, so the step's "last session" is current |
| `joinStartAct` (ACT JS, F:313; TA:3110–3277) | the start checks, the record, `memberJoinAttempts`, `pendingJoinStarts` | `.recordJoinStart(startKey, …)` first; the checks that refuse a start in its step | `.joinAnswered` for an earlier start of the session is stepped before the checks, which read its outcome |
| `flipTimeoutAct` (ACT FT, F:226) | `timeOutJoin` → `failInTurnJoin` | `.failJoin(session, ticket, .timeout)` first; the ticket check in its step | a flip or end stepped at the take moves the ticket, and the step finds it stale |
| `connectClient` (HOST, TA:1526) | the client and the auth | `.connect(session, client)` first; the auth write (host) after it | the connect writes only its own session's client; no notice names an unconnected session |
| a server end of a session (HOST and FLUSH, TA:2466–2493; also INSTEP) | the router answer's take, the join's fail, the unbind, tickets, the lag/actions ends, the generation | HOST: `.endServerClosed(session, reason)` first, everything in its step; FLUSH and INSTEP: the same case, in-segment or nested (no take) | as the detach: the take precedes every write (#1069 r1's order holds by construction, spec K1) |
| `releasePlayerSlotIfUnused` from host code (TA:2576) | two reads, then the release | `.releaseSlotIfLast` (as above) | as above |
| the outbound split (HOST: OUT:104, 107, 149, 161; TA:2181; LandRouter ×3 `takeRouterAnswer`) | the checks, the take, the marks | spec's `.finalClose` / `.writersDropped` / `.takeRouterAnswer`, first in the segment | the checks run in the step after the take (the spec's construction, DI-3) |
| `closeSessionsForLandFailure` (HOST, TA:5258–5270) | after `holds.at(.landFailureClose)`: the close set and five writes per session | `.landFailedEnds` first after the hold (M3 rev 2.1's `.landFailed` step, without its command; M3 step 2 adds it) | the set is read in the step, after the take, as M3 §4.1 |
| the ingress (HOST, `_onMessageImpl` TA:3884 `deferInbound`, TA:3899 the overflow close) | reads `inboundClosed`, `joiningSessions`, the queue view; writes only on the defer and overflow branches | reads stay `core.read` (no take, per frame); the write branches make `.deferInbound(session, bytes)` / `.closeInbound(session)`, whose step re-checks the branch's reads | the only site with reads before its query: the step re-checks them after the take, and a changed branch answers so (row I-mail) |
| the join's flip delivery (HOST, TA:3667, a Task's `afterDelivery`) | `joiningSessions` write | `.joiningDelivered(session, ticket)` first; the ticket check in its step | a stale ticket after the take changes nothing |
| `admitJoin` (HOST, TA:3024, 3026; TA:3031 after an await) | the start's record before the await; its removal after | `.admitStart(key, …)` first; the removal after the await is a second query `.dropStart(key)`, keyed and idempotent | each query's step reads the record by its key; mail between them can only end the start, which `.dropStart` then finds gone |
| `memberJoinAttempts` through a Task (HOST, TA:2516) | one write | `.noteMemberAttempt(session, attempt)` first | a one-field write, checked in its step |
| teardown (HOST, TA:1905 `sessionTickets.endAll`) | ends every ticket | `.endAllTickets` first in the teardown's segment | nothing after it reads a ticket as live |
| `failInTurnJoin` from host code | part of its caller's segment | in its caller's query, never its own | — |

## 3. Order (condition 3) and the key type

- **Q1: the key.** `SortedMap` needs `Comparable`. Two choices:
  - **(a), recommended:** `Comparable` on `SessionID`, `PlayerID` and `ClientID`, by `rawValue`. It is the order every deterministic site already uses (P2 (c)). It is an additive public conformance, which Main approves under the public-API rule.
  - **(b):** package wrapper keys (`SessionKey`), converted at every model boundary. No public change, but a conversion at every site.
- **`SortedSet`** is added beside `SortedMap` (SwiftStateTurns, `package`, `@PlainData`, `@inlinable`; Q1), for `sessionsByPlayer`'s values. A `SortedMap<SessionID, Bool>` would work and was rejected: its values carry nothing.
- **Iterated fields** (P1 §4): `players`, `clients`, `joining` become sorted; `joinAttempts` stays a `Dictionary` (two `contains`); the rest are key-only. The new file comes under `scripts/check-unordered-iteration.py`'s scope and `check-order-proxies.py`.
- **Order changes a reader can see:** `allJoinedEntries()` and `sessionIDs(for:)` already sort by `rawValue`, so their order is unchanged. `joining`'s iterations at TA:5747 and TA:2270 become key-ordered where they were hash-ordered; with a unique `joinSequence` (UNKNOWN in P1) TA:2270 is order-free, and TA:5747 changes only which of two failing encodes is reported first. Both are noted, not pinned.

## 4. The write sites (P1), and the act table (condition 2)

Writes per field and context (P1 §3; counts of sites, a helper counted once):

| Field | ACT | INSTEP | FLUSH | PERFORM | HOST |
|---|---|---|---|---|---|
| membership (8 mutators, 12 call sites) | D: TA:1651, 1653; C: 2576 | 1491, 1961, 2666; 2486/2487 | 2486/2487, 2727, 3796/3797, 2576 | — | 1526 (`connectClient`), 2486/2487, 2576 |
| `joinAttempts` | D: 1631; JS: 3240 | 2643, 2669, 2675/2676, 5925 | 3372, `markJoinAttemptClosed` | via `writeElement` | OUT:149, TA:5268 |
| `memberJoinAttempts` | D: 1570; JS: 3199 | 2516 | 9 removes in the `decide*`/`bindJoin` helpers | — | 2516 |
| `joiningSessions` | D, FT (via `failInTurnJoin`) | 1994, 2273, 2677, 5916, 5922, 5680/5685 | 2713, 3547, the discards | — | 3884 (`deferInbound`), 3667, `failInTurnJoin` |
| `pendingJoinStarts` | JS: 3110, 3178, 3186, 3277 | — | — | — | `admitJoin` 3024, 3026, 3031 |
| `routerAnswerOwed` | D: 1572 | 2043, 5915 | 1572, 2718, 5305 | OUT:104 | OUT:104, TA:5267, LandRouter ×3 (`takeRouterAnswer`) |
| `endedSessions` | D: 1569 | 2668, 2515, 5309 | 2703, 5309, 1569 | OUT:107 | OUT:161, TA:2181, 5269 |
| `connectionGenerations` | D: 1568 | 2671, 2673, 2493 | 2701, 1568, 2493 | — | 2493 |
| `sessionTickets` | D: 1580 | 1972, 2488 | 2726, 1580 | — | 1905 (`endAll`) |
| `inboundClosedSessions` | D: 1579 | 5310 | 5310, 1579 | — | 3899, 5270 |

(D = `disconnectDetach`, C = `disconnectClear`, JS = `joinStartAct`, FT = `flipTimeoutAct`.)

**Condition 2, the six acts** (spec §1; P1 §0):

| Act (F) | Writes to moved fields | Its query (one per act body) |
|---|---|---|
| `disconnectDetach` (F:47, at F:257) | the unbind (`invalidateMembership`, `unregisterSession`), `connectionGenerations`, `endedSessions`, `memberJoinAttempts`, `routerAnswerOwed`, `joiningSessions` (`failInTurnJoin`), `sessionTickets`, `inboundClosedSessions`, `joinAttempts`' `left` mark | `.sessions(.detach(session, client, generation))`, the whole site (§2.4). Its answer is today's `LeavePlan` facts, including the player's version before the invalidate (spec K2) |
| `disconnectClear` (F:52, at F:264) | `releasePlayerSlot` when the last session left | `.sessions(.releaseSlotIfLast(player, ending:))` |
| `joinStartAct` (F:63, at F:313) | `pendingJoinStarts`' plain part, `joinAttempts`, `memberJoinAttempts` | `.sessions(.recordJoinStart(…))` |
| `flipTimeoutAct` (F:57, at F:226) | `joiningSessions` (`failInTurnJoin`) | `.sessions(.failJoin(session, ticket, .timeout))` |
| `syncTurnTicket`, `syncTurnNow` (F:36, F:41) | none (reads) | — |

The rest of each act (the keeper calls, handles, held and deferred discards, logs, counters) stays host code in the act. ActFreezeLint stays `== 6`; LinkWorkerAwaitLint's list doesn't change.

**The outbound split** (spec §1, DI-3): `finalClose(…) -> FinalCloseDecision` and `writersDropped(sessions)` as model functions, reached by the census classes in the spec's table, the drop handler's one `checkedQuery(.writersDropped)` picking its arm at run time, and its nil fallback by a task's answered entry. Their owed kind is a writer element, added to 0b's `Owed` enum with its C8 declaration.

## 5. Rows

From the spec, unchanged: O1–O6, M1′, M2′, O3's census (a row per site, or a lint), the hash-order lint scope. New:

| Row | Check | Mutant |
|---|---|---|
| B1 | At one decision point per moved table, an act's `core.read` and the model's own reader see the same value | keep a host mirror written on one side only |
| A1 | The auth cache: a connect replaces it (#1159's rows stay), a session's end removes it, and no step reads it (a grep row over `AdapterMachine*.swift` for `AuthenticatedInfo`) | remove the cleanup: a reused ID keeps the earlier connection's auth |
| R1 | `sessionIDs(for:)` from the reverse index equals the filter-and-sort it replaces, over a randomized join/leave/takeover sequence (seeded) | drop the reverse index's update on `unregister` |
| S1 | The start key: an old attempt's `JoinAttemptEnd`, after a same-ID restart, doesn't match the new start's projection (today's `===` checks, by key) | compare by session instead of start key |
| D-mail | A removal notice (`.entryRemoved` for the session's entry) posted before the disconnect, stepped at the detach query's take: the outcome equals today's for the same notice stepped at the disconnect flow's begin (measured on main in the code PR's first commit, red-first where it differs), and no second 4018 on the disconnecting session | the detach as two queries, the unbind after the ended marks (rev 0's 1a shape): the notice retires the half-ended session (a 4018 the disconnect already owns) |
| I-mail | An inbound frame whose defer branch was chosen by `core.read`, with a flip of its session stepped at the `.deferInbound` take: the step re-checks and doesn't defer for a flipped session | skip the step's re-check: the frame is deferred behind a flip that already happened |
| N1 | Every INSTEP write runs in a nested `checkedQuery` that is accepted (debug assertion; the census lists each site) | write through a plain `send` (0a H3 refuses: `owedRefused`) |

## Pull requests

**Rev 0.2: one PR** (§6 of rev 0 cut 1a/1b; withdrawn).

Rev 0's 1a/1b cut moved membership's writes before the other fields' at sites that write both in one segment. Every membership write site but `connectClient` also writes join or session-end fields (§4's table: the detach, the server end, the admission, the join's end undo, the slot release), so a cut by sites leaves membership's half with `connectClient` and the readers. That is no PR of its own (Review's Q2: cut by sites, not by fields; otherwise one PR). So PR 1 is one PR, as the spec has it, in ordered commits:
1. `Comparable` on the ID types and `SortedSet` (done locally: `1de0e53bf`, `SortedSetTests` and `IdentifierOrderTests` green);
2. `AdapterSessions` with its model functions and their unit rows (R1), no caller yet;
3. the host tables and the projections' types;
4. every site of §2.4 moved, by site, the coordinator deleted, `EventSendingPipeline` on the view;
5. the outbound split on 0b's `Owed` (O1–O6);
6. the rows (B1, A1, S1, N1, D-mail, I-mail, M1′, M2′, O3).

Exit: the rows above; ActFreezeLint 6; the touched suites; one release A/B against its pre-move parent (#621): `Benchmarks/KeeperStepBench/run.sh`, release, `-enforce-exclusivity=checked`, all three workloads, on the measurement host, paired; `scripts/check-turns-inlinable.sh` on its head. Order: after 0a and 0b; PR 2 after it. Code stacks on 0b's branch; nothing is pushed until 0a merges (Main).

## 7. Open questions

- **Q1 (answered by Main, 2026-12-18):** (a), public `Comparable` on `SessionID`, `PlayerID` and `ClientID` by `rawValue`, approved under the maintainer's standing authorization for additive public API (2026-11-09). `SortedSet` is `package` in SwiftStateTurns unless something outside the package needs it. The code PR lists each new public symbol under "Public API" in its body.
- **Q2 (answered by Review on rev 0):** cut by sites, not fields; otherwise one PR. Rev 0.2: one PR (§6).
- **Q3 (answered by Review on rev 0):** yes; a fact now (§1.2, P3 (c), (d)).

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr1-model-move/P1-write-census.md` (`.out`): the write and iteration census of the moved fields, by context, at main `7f465b162`. Read-only (`git grep`), grep-based caller chains, no LSP (the build slot was held); UNKNOWNs marked there.
- `Notes/plans/probes/2026-12-18-b3-1c-pr1-model-move/P2-source-facts.sh` (`.out`), git grep at main `7f465b162`, no build: (a) no ID type is `Comparable`; (b) `SortedMap`'s key bound, no production user, no `SortedSet`; (c) today's `rawValue` orders; (d) the coordinator's maps; (e) the plain-data status of the types; (f) an interim act runs with no entry open; (g) the model's per-session tables.

- `Notes/plans/probes/2026-12-18-b3-1c-pr1-model-move/P3-mail-takes-and-start-key.sh` (`.out`), rev 0.2, git grep at main `7f465b162`, no build: (a) `beginEntry` takes the mailbox except in a nested entry; (b) an in-segment query is no entry; (c) the one `JoinAttemptEnd` construction; (d) `admitJoin`'s refusal and key record; (e) the detach's order today; (f) the disconnect's begin is an entry.

Probes: none — rev 0.3 restores the `## Pull requests` heading and records the `SenderTicket` compile result (a build of the code PR's commit, not a plan probe).

Probes: P3 — rev 0.2 (Review's NOT YET on rev 0): source facts for §2.4 and §1.2, git grep at main `7f465b162`. Assumptions left for the code PR: D-mail's today-outcome (measured first) and each §2.4 argument's row where one is named.

Probes: none — rev 0.1 records Main's answer to Q1; no new fact.

Probes: P1, P2 — rev 0, source probes at main `7f465b162` (P1 a grep census written by a subagent and spot-checked at TA:2252–2275 and TA:5744–5758; P2 a git grep script). Assumptions left for the code PR: `SenderTicket`'s plainness (compile), every `JoinAttemptEnd` belongs to one start (§1.2), no production adapter core refuses a nested entry (N1), the per-entry cost (A/B).
