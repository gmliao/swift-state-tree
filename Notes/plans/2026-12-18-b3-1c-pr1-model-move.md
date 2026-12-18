# B3-1c PR 1: the adapter's decision state into its model (#546)

Status: open · rev 0 · plan only. Base: main `7f465b162`; spec v6.14 (`origin/plan/b31c-v6` @ `c5748d0a8`, §1 and DI-1–DI-3); 0a (#1694, head `9f129c01c`); 0b (the adapter's `Owed`/`runOwed`, implemented on the mac-mini, local head `7e3fc845a`, its plan `origin/plan/0b-adapter-commands` @ `17d0d2c5a`). Line references are at `7f465b162` unless marked. `TA` = `TransportAdapter.swift`, `OUT` = `TransportAdapter+Outbound.swift`, `F` = `TransportAdapter+Flows.swift`, `MC` = `MembershipCoordinator.swift`, `AM` = `AdapterMachine.swift`.

The spec fixes what moves and the conditions on it (§1, four conditions, rows O1–O6, M1′, M2′, "both readers"). It leaves four things open, which this plan settles for Review:
- **the model's layout:** one sub-struct, its fields and types, and which non-plain parts stay in host tables (§1);
- **how actor code reaches the model:** one query family for writes, `core.read` for reads, by caller context (§2);
- **the cut:** two pull requests, 1a (membership) and 1b (the join records, the session ends and the outbound split), each with its own release A/B (§6);
- **the order key:** `Comparable` on `SessionID`, `PlayerID` and `ClientID`, and a `SortedSet` beside `SortedMap` (§3, Q1).

## 0. Facts (P1, P2)

- **The census** (P1, grep-based at `7f465b162`): every write and iteration site of the moved fields, by context (an interim act, an in-step port call, `flush`, a `perform` worker, host code). The counts per field and context are in §4; the full table with path:line is the probe file.
- **No ID type is `Comparable`** (P2 (a)). `SortedMap` needs a `Comparable` key (P2 (b)), has no production user yet, and there is no `SortedSet`. Today's deterministic orders all sort by `rawValue` (P2 (c): nine sites, including the coordinator's `sessionIDs(for:)` and `sessionID(for:)`).
- **An interim act runs between steps.** `flowActIsolated` reads the core, then calls the body (P2 (f)); no entry is open. So an act's model write is a top-level answered query, as the spec's condition 2 says.
- **Plain data** (P1 §5, P2 (e)): `GenerationTable`, `SessionTicket`, `SessionLifeKey`, `JoinAttemptIdentity`, `SessionID`, `PlayerID`, `ClientID` are plain. Not plain: `KeeperJoinHandle`, `JoinAttemptEnd` (a class compared by identity), the `joinResponse` closures, `Task`s, `any Error`, `ContinuousClock.Instant` (no conformance; the turn core's `TurnInstant` has one), `AuthenticatedInfo`, `PlayerSession`, `EncodedFrame`. `EndedSessionSet` keeps a tuple array. `SenderTicket` (a `package enum`) has no `@PlainData` marker: **assumption** that its cases are plain, settled by the code PR's compile.

## 1. The layout

One new sub-struct on the model, `AdapterMachine.sessions: AdapterSessions` (`@PlainData`), in a new file `AdapterMachine+Sessions.swift`. Its mutating functions are the model functions the spec names; nothing else writes it.

### 1.1 Membership (PR 1a): the coordinator's state, as the one copy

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

### 1.2 Join records and session ends (PR 1b)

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

- **The start key carries identity** (spec: "the start key always means the `UInt64`"). `JoinAttemptEnd` is compared by identity today (`===`). In the model the start key stands for it: one start, one `JoinAttemptEnd`. **Assumption:** every `JoinAttemptEnd` that `routerAnswerOwed` or `inTurn` holds belongs to one start record. P1 doesn't settle it for ends the router creates before `performJoin` (LandRouter's join budget); the code PR's first commit greps every construction of `JoinAttemptEnd` and every write of the two fields, and a red row is owed for any end without a start.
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
| `disconnectDetach` (F:47, at F:257) | the unbind (`invalidateMembership`, `unregisterSession`), `connectionGenerations`, `endedSessions`, `memberJoinAttempts`, `routerAnswerOwed`, `joiningSessions` (`failInTurnJoin`), `sessionTickets`, `inboundClosedSessions`, `joinAttempts`' `left` mark | `.sessions(.detach(session, client, generation))` (1a: the unbind only; 1b: the rest joins it). Its answer is today's `LeavePlan` facts, including the player's version before the invalidate (spec K2) |
| `disconnectClear` (F:52, at F:264) | `releasePlayerSlot` when the last session left | `.sessions(.releaseSlotIfLast(player))` (1a) |
| `joinStartAct` (F:63, at F:313) | `pendingJoinStarts`' plain part, `joinAttempts`, `memberJoinAttempts` | `.sessions(.recordJoinStart(…))` (1b) |
| `flipTimeoutAct` (F:57, at F:226) | `joiningSessions` (`failInTurnJoin`) | `.sessions(.failJoin(session, ticket, .timeout))` (1b) |
| `syncTurnTicket`, `syncTurnNow` (F:36, F:41) | none (reads) | — |

The rest of each act (the keeper calls, handles, held and deferred discards, logs, counters) stays host code in the act. ActFreezeLint stays `== 6`; LinkWorkerAwaitLint's list doesn't change.

**The outbound split** (spec §1, DI-3) is 1b's: `finalClose(…) -> FinalCloseDecision` and `writersDropped(sessions)` as model functions, reached by the census classes in the spec's table, the drop handler's one `checkedQuery(.writersDropped)` picking its arm at run time, and its nil fallback by a task's answered entry. Their owed kind is a writer element, added to 0b's `Owed` enum with its C8 declaration.

## 5. Rows

From the spec, unchanged: O1–O6 (1b), M1′ (1a), M2′ (1a for the unbind, 1b extends it), O3's census (a row per site, or a lint), the hash-order lint scope. New:

| Row | PR | Check | Mutant |
|---|---|---|---|
| B1 | 1a, 1b | At one decision point per moved table, an act's `core.read` and the model's own reader see the same value | keep a host mirror written on one side only |
| A1 | 1a | The auth cache: a connect replaces it (#1159's rows stay), a session's end removes it, and no step reads it (a grep row over `AdapterMachine*.swift` for `AuthenticatedInfo`) | remove the cleanup: a reused ID keeps the earlier connection's auth |
| R1 | 1a | `sessionIDs(for:)` from the reverse index equals the filter-and-sort it replaces, over a randomized join/leave/takeover sequence (seeded) | drop the reverse index's update on `unregister` |
| S1 | 1b | The start key: an old attempt's `JoinAttemptEnd`, after a same-ID restart, doesn't match the new start's projection (today's `===` checks, by key) | compare by session instead of start key |
| N1 | 1a, 1b | Every INSTEP write runs in a nested `checkedQuery` that is accepted (debug assertion; the census lists each site) | write through a plain `send` (0a H3 refuses: `owedRefused`) |

## 6. Pull requests

| PR | Change | Exit |
|---|---|---|
| 1a | `AdapterSessions`' membership part; `MembershipCoordinator` deleted; `Comparable` (Q1) and `SortedSet`; every membership write site a `sessions` query by context, every reader a `core.read`; `EventSendingPipeline` on the view | M1′, M2′ (the unbind), B1, A1, R1, N1; ActFreezeLint 6; the touched suites; a release A/B against its parent |
| 1b | the join records and session ends (§1.2) with their host tables; the outbound split (O1–O6) on 0b's `Owed` | O1–O6, B1, S1, N1, M2′ extended; ActFreezeLint 6; a release A/B against 1a |

- **Why two.** 1a touches membership's 12 write sites among the coordinator's 84 uses; 1b touches about 180 uses of nine fields plus the outbound split (counts: `git grep` at `7f465b162`, doc comments excluded). Each is reviewable alone, and each A/B attributes its own cost (#621). The spec's "`connectionGenerations`, `sessionTickets` and `endedSessions` move together" holds: all three are 1b.
- **Order:** both after 0a and 0b; 1a, then 1b; PR 2 after 1b. Code stacks on 0b's branch; nothing is pushed until 0a merges (Main).
- **A/B:** `Benchmarks/KeeperStepBench/run.sh`, release, `-enforce-exclusivity=checked`, all three workloads (join-churn, dirty-output, clean-answer), on the measurement host, paired; `scripts/check-turns-inlinable.sh` on each head.

## 7. Open questions

- **Q1 (answered by Main, 2026-12-18):** (a), public `Comparable` on `SessionID`, `PlayerID` and `ClientID` by `rawValue`, approved under the maintainer's standing authorization for additive public API (2026-11-09). `SortedSet` is `package` in SwiftStateTurns unless something outside the package needs it. The code PR lists each new public symbol under "Public API" in its body.
- **Q2 (Review):** the cut into 1a and 1b with two A/Bs, or one PR as the spec has it?
- **Q3 (Review):** the start key as `JoinAttemptEnd`'s stand-in in the model (§1.2), with the assumption the code PR's first commit checks.

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr1-model-move/P1-write-census.md` (`.out`): the write and iteration census of the moved fields, by context, at main `7f465b162`. Read-only (`git grep`), grep-based caller chains, no LSP (the build slot was held); UNKNOWNs marked there.
- `Notes/plans/probes/2026-12-18-b3-1c-pr1-model-move/P2-source-facts.sh` (`.out`), git grep at main `7f465b162`, no build: (a) no ID type is `Comparable`; (b) `SortedMap`'s key bound, no production user, no `SortedSet`; (c) today's `rawValue` orders; (d) the coordinator's maps; (e) the plain-data status of the types; (f) an interim act runs with no entry open; (g) the model's per-session tables.

Probes: none — rev 0.1 records Main's answer to Q1; no new fact.

Probes: P1, P2 — rev 0, source probes at main `7f465b162` (P1 a grep census written by a subagent and spot-checked at TA:2252–2275 and TA:5744–5758; P2 a git grep script). Assumptions left for the code PR: `SenderTicket`'s plainness (compile), every `JoinAttemptEnd` belongs to one start (§1.2), no production adapter core refuses a nested entry (N1), the per-entry cost (A/B).
