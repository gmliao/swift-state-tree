# Delete the transport's player route and its mapping machinery (#1710, #546)

Status: open · rev 0.1 (Review's rulings on Q1–Q4 folded in; see Rev 0.1) · spec only; no code until B3-1c PR 3 merges · census at `wip/b31c-pr3` `db669e1ac`; rerun at PR 3's merge commit before the code (§6).

## 1. Decision and scope

- **The maintainer's decision (#1710):** delete the transport-level player/broadcast route, plus `WebSocketTransport`'s `playerSessions` map and all the mapping machinery. This ships as its own pull request, right after PR 3 merges. 0b merges as it is. The land DSL's `EventTarget` stays.
- **Two `EventTarget` types:**
  - The land DSL's `SwiftStateTree.EventTarget` (`Land/Types.swift:93`: `.all`, `.player`, `.client`, `.players`, …) is **untouched**.
  - The transport's `SwiftStateTreeTransport.EventTarget` (`Transport.swift:220`) **loses `.player`, `.broadcast` and `.broadcastExcept`** (rev 0.1, Q1). It becomes a session-only enum.
- **Why:**
  - #1715's P3 showed that the public `send(_:to:)` with `.player` or `.broadcast` reaches another land's session on a shared transport, which breaks #84's per-land rule.
  - No production code calls it (§2.1, census A3).
  - Since PR 3, the map has no other reader: the join reads liveness and the generation from the ledger (`isLiveConnection`, `joinGenerationSnapshot`).
  - The map's only reader is that public send. Everything that feeds it is now machinery for an API nobody uses: the mapping element, option B's marker, the holds and the counters.
- **What it removes from the design space:**
  - MF6 (a pending mapping routable before the decision);
  - the takeover window #1710 (public `.player` frames between map(s1) and close(s1));
  - option B's FIFO placement of the marker;
  - the r18/r7 registration rules.
- **Not in scope:**
  - The land DSL's `SwiftStateTree.EventTarget` (`Land/Types.swift:93`).
  - The adapter's own expansion (it moves to a package `OutboundTarget`, D1, and keeps its behavior) of player and broadcast targets through its membership (`TransportAdapter+Outbound.swift` `sessionIDs(for:)`, `EventSendingPipeline`). That is the land's route and it stays.
  - The ledger (`liveConnections`, `isLiveConnection`, `joinGenerationSnapshot`, `connectionGeneration(for:)`), and the frame generation stamp.

## 2. Census (P1, at `5cb39bdcc`)

Rev 0.2. P1 at the PR 3 merge changes only line numbers in production. The marker still has exactly the two control outcomes in D3.

### 2.1 Requirements and their callers

| Deleted requirement or symbol | Definition | Production callers | Notes |
|---|---|---|---|
| `Transport.send(_:to:)` / `sendBatch(_:)` with `.player`, `.broadcast`, `.broadcastExcept` | `Transport.swift:42/48`; WST `send` :481, arms :493/:502/:507; `dispatchBatch` :520, arms :530/:538/:542 | **none** (A3: the only production `send` is `Tools/AutobahnEcho/main.swift:35`, `.session`) | The requirements stay, with the session-only enum: `Transport`'s default `sendSessionFrames` (`Transport.swift:160`) forwards `.session` frames through `sendBatch`. The three cases leave the enum (D1), so WST's arms and every match on them go at compile time (A6) |
| `WebSocketTransport.playerSessions` | WST:248 | readers: WST:494, :531 (the two arms above); writers: :391 (`stop`), :639–643 (disconnect removal), :687 (`registerSession`) | test hook `playerSessionsForTesting` WST:708, also read by `admittedNotRegisteredForTesting` TA:5125 |
| `WebSocketTransport.registerSession(_:for:)` (**public**) and `registerSession(_:for:connectionGeneration:)` (package) | WST:672, :680 | the writer's consumer OW:219 (package form); **no** Sources, Examples or Tools caller of the public form | `CountingTransport.registerSession` (Benchmarks :36) is that type's own method, uncalled (§2.3) |
| counters `mappingAttempts`, `lateMappingCommits`; `mappingRecordCountForTesting` | WST:255, :257, :693 | none in production; tests only (§3) | |
| `lastMissingPlayerLogAt`, `logDropMissingPlayer` | WST:259, :1067–1078; reset at :688 | the `.player` arms only | |
| `mapSession` / `commitMapping` / owner-keyed `unregisterSession` | gone at `db669e1ac` (PR 3 D5 deletes the hold API) | — | If PR 3's merge commit still has any of them, they go here too |
| 0b's owed `.registerMapping(SessionID, PlayerID, generation:)` and `.registerMappingForHarness` | `AdapterMachine.swift:19`, :31; harness step :470–471 | `runOwed` arm TA:310–311; option B's marker TA:3739–3740 | 0b merges as it is; this PR removes both cases and the arm |
| `OutboundElement.mapping`, `enqueueMapping`, the consumer arm, `mappingHolds:` | OW:69, :320–321, :216–221, :200; passed at TA:1555 | TA:311, TA:3740 | The consumer arm holds `.registrationBound` (OW:217): see §4 D2 |
| `AdapterHarnessMappingSink` / `recordMapping` / `AdapterTestPort.decideMapping` | `AdapterTestPort.swift:50–51`, :61–65 | OW:220–221; tests (§3) | |
| option B's marker | TA:3733–3741 (`runJoinAnswerOwed` enqueues the mapping for a bound decision) | its result feeds TA:3521–3522 (`droppedAfterFinish` → `landClosed`) | The landClosed answer stays, from another source: §4 D3 |
| `TransportAdapterHoldPoint.registrationBound` | TA:96 | OW:217 | §4 D2 |

### 2.2 Kept, renamed or re-pointed (not deleted)

| Symbol | Where | Why it stays | Change |
|---|---|---|---|
| `mappingRequested: UInt64??` | `AdapterMachine+Sessions.swift:99`, `+Membership.swift:84`; written at `+Sessions.swift:358` | It holds the start's ledger generation: the outer nil means not asked, the inner nil a ledgerless direct join. `connectionGenerations` (TA:2950, :2975) and `ledgerEnded` (TA:3481, :3598, :1961) read it through `mappedGeneration` | Rename to `startGeneration` (and `mappedGeneration` → `startConnectionGeneration`) in the same PR: the name no longer describes a mapping (Q4) |
| `StartReads.mappingGeneration` | `TransportAdapter+Flows.swift:122`, :301–303 | the same value at the ledger read | Rename with the above |
| `InTurnJoinDecision.transportRegistered`, `.markJoinRegistered` | `+Sessions.swift:173`, :237, :441–443; TA:3643 | It means "the bind ran", the flip's readiness | Keep the semantics; renaming is optional (Q4) |
| `admittedNotRegisteredForTesting` | TA:5122–5128 | It is used by rows that stay (§3, group K) | Drop the `playerSessionsForTesting` read; answer from the model alone |
| `JoinTimeout` lifecycle `.mapping` | `JoinTimeout.swift:146` | It is the pre-keeper stage, now the ledger read | Rename to `.ledgerRead` (Q4) |

### 2.3 Conformers to update

| Conformer | Today | Change |
|---|---|---|
| `WebSocketTransport` | routes `.player` through `playerSessions`, and `.broadcast`/`.broadcastExcept` over every `sessionQueues` entry (which crosses lands) | The three arms in `send` (:493/:502/:507), `dispatchBatch` (:530/:538/:542) and `logOutgoing` (:1021–1025) are deleted with the cases |
| `SwiftStateTreeBenchmarks/CountingTransport` | counts any target; its own `playerSessions` (:13) and `registerSession` (:36–37), commented "required by TransportAdapter" | Delete the dictionary and the method: nothing calls them, and the comment is false |
| `Examples/GameDemo/.../EncodingBenchmark/CountingTransport` + `ViewCapture.target(_:)` | counts and captures any target; `ViewCapture` switches on all four cases (:40–43) | `ViewCapture` keeps the `.session` arm only (:42–43 go) |
| `KeeperStepBench/StepWorkload` | `send` is a no-op | none |
| about 60 test transports (Tests, Demo, GameDemo) | count, record `"\(target)"`, or nothing; they only ever get `.session`, through the default `sendSessionFrames` | Most need no change. A6 lists the ones that match the deleted cases, which drop those arms: `AtomicPatternIndexAdapterTests:70`, `EventFramePackBytesTests:57`, `TransportAdapterDebugFreezeTests:141–142`, `TransportAdapterMergedBroadcastTests:125–126`. `SupersedeCloseOrderTests`' `OrderedCloseRecordingTransport` drops its `AdapterHarnessMappingSink` conformance (§3) |
| the adapter (not a conformer) | `EventSendingPipeline.swift:103–146` builds a transport `EventTarget`; `TransportAdapter+Outbound.swift` `sessionIDs(for:)` (:224–226) expands it; TA:4592, :4617, :4658 consume it | All move to the package `OutboundTarget` (D1). `TransportAdapterJoiningAdmissionTests:238–244` calls `sessionIDs(for:)` with the new type |

## 3. Test rows

The rows come from P1 part B, 69 lines over 17 files. Each row has one disposition:
- **R, retired:** the row guards the map itself, so its property can't occur any more. Its lineage says what it guarded.
- **K, kept:** the row guards a binding, keeper or ledger property, and the map was only one of its observations. The mapping assertion goes and the rest stays.
- **S, re-seated:** the row holds `.registrationBound` to sit "after the bound decision". The hold moves to D2's new seam, and what the row asserts about the map goes.
- **W, rewritten:** the row's fixture or text names a deleted symbol to test something else (a lint, a credit). It gets another name.
- **U, unchanged.**

### 3.1 Retired (R)

| Row (at `db669e1ac`) | What it guarded | Why it can't happen any more |
|---|---|---|
| `BindFenceTests:274` "a pending mapping isn't routable: a player-targeted send during the hold reaches nothing" | MF6 / #1274 (B3-4 D2): a pending hold must not route | No route and no hold |
| `BindFenceTests:302` "a refused bind's pending mapping is never routable, through send or sendBatch" | as above, for both entry points | as above |
| `BindFenceTests:442` "r7b: public registration immediately activates the mapping" | the public `registerSession` contract | The API is removed |
| `BindFenceTests:452` "r7c: a late mapping cannot attach to a replacement connection" | the mapping's generation fence (#549, B3-4 row e) | No mapping. The frame stamp and the ledger keep fencing frames and binds |
| `BindFenceTests:461` "stop drops every active mapping" | `stop`'s cleanup of the map | No map |
| `JoinEndChainTests:338` "A bind refused after the transport mapped the player leaves no mapping of the session" | A refused bind's mapping kept routing player sends to a dropped session | No transport routing by player |
| `JoinEndChainTests:496` "r18: only the bound end registers a mapping" (×3 args) | option B: only a bound decision queues the marker | No marker |
| `JoinEndChainTests:545` "r18: a denied join never registers or receives a player send" | r18/F1 and #1710: a public send during `CanJoin` must not reach a denied joiner | The public player route is gone |
| `JoinEndChainTests:1192` "A public WebSocket player send can reach the old socket before its takeover close" | #1710's bypass, pinned to turn red once ordered | The bypass is deleted, which resolves #1710 |
| `SupersedeCloseOrderTests:734` "FIFO: public player routing changes only at marker consumption" (×2) | option B: the routing change happens at the marker's FIFO position | No marker, no routing |
| `SupersedeCloseOrderTests:1006` "A ledgerless transport observes the nil-generation mapping only at FIFO consumption" | the harness sink's view of the marker | No marker, no sink |
| `BindFenceTests:378` r2b direct, **second arm** (`.registrationBound`; rev 0.1, Q2) | the marker registered only the decision's connection, never a replacement socket | With no transport map there is no registration to fence |
| `WebSocketTransportRegisterSessionTests` (whole suite: :32, :42, :56, :65, :90, :97, :104) | `registerSession`'s contract: connected only (#549), the generation (B3-4 row e), the disconnect race | The API is removed. The connected/generation facts the suite also shows are the ledger's, which `isLiveConnection` rows pin |

**Split row:** `JoinFlipBeforeCommitTests:74` "A tick land's joiner has its join frames before its mapping commits; a transport player send reaches it only after".
- **Retired half:** "a transport player send reaches it only after".
- **Kept half (K/S):** the joiner's frames come from its commit tick's own pass, r32 (#1328 acceptance 1, mutant M-R16.4); the hold re-seats.

### 3.2 Kept (K): the mapping assertion goes

- **For Review: rows the census missed.** `JoinAnswerWindowLeakTests:78` now parks the deliberate hold because D2 moved it from the writer to `.joinFollowUp`.
- **For Review: rows the census missed.** `TransportAdapterMembershipTests:297` accepts only sessionB. `JoinFlipBeforeCommitTests` checks the first action reply on the bound connection instead of the two-element marker backlog. Its F1 row still holds arrival 1 without parking and expects the busy owner to be join answer work.
- **For Review: rows the census missed.** `SupersedeCloseOrderTests:979` retains the direct ledgerless join and checks the returned session and player. The sink observations go.

- `AdapterLateRegistrationTests:102–138` moves from R to K because #1711 F2 also guards the undo mailbox takes, flipped success, ledger refusal and empty membership. Remove the s2 registration and map observations including `mappingAttempts == 1` at :136.

- `BindFenceTests:378` r2b direct, **first arm** (`beforeDecision`, `.joinAnswerStep`): it keeps the bind's own fence (`endedConnectionBindsRefused == 1`, the empty membership) and drops its `playerSessionsForTesting`/`mappingAttempts` lines (rev 0.1, Q2).
- `BindFenceTests:146` r2; :210 r1s; :262 r1t control (`lateMappingCommits == 0`); :346 r3 (`mappingRecordCountForTesting() == 0`); :369 r2b on the join's end; :404 r2c.
- `JoinEndChainTests:173` E1; :208 E2; :428 r19; :450 r19b; :576 r18 refused concurrent start (`mappingAttempts == 0`); :647 X2 (×2); :706 x2; :740 x2c; :765 d1; :816 d1b; :878 x3; :1075 Cell 6; :1247 J9/J12/J13 (×3); :1382 J15 (rewritten with D3, which keeps its `landClosed` answer).
- `JoinFlipBeforeCommitTests:203` (×2).
- `RoutedJoinSupersededTests:1865`.
- `TakeoverRetiresOldSessionTests:662` (×2), :761, :1078.
- `DifferentialHarnessHooksTests:383`.
- `DiffLeaveTurnTests:85` (NIO) and `TransportAdapterJoinFlipTests:825` use `admittedNotRegisteredForTesting`: unchanged rows, through the hook's model-only answer (§2.2).

Each of these states its property in its name without the map: the join binds nothing, leaves the entry once, starts no keeper join, or answers `landClosed`. The PR re-reads each row and quotes the assertion it drops.

### 3.3 Re-seated (S): `.registrationBound` holds

| Row | Property kept | Map-only part dropped |
|---|---|---|
| `BindFenceTests:226` r1t | #1460: the binding's owner is the disconnect `stop` delivers, and it leaves the keeper's entry once | "the commit is counted late" (`lateMappingCommits`) |
| `JoinAnswerWindowLeakTests:78` (fixture) and `JoinEndChainTests:1125` Review-2 | Review-2 on 2c: a disconnect between the answer and the owed work leaves the keeper's player once | "no mapping is committed for the removed connection" |
| `JoinEndChainTests:1152` "Adapter player sends after takeover reach only the replacement" | The adapter's own player sends after a takeover go only to the replacement | Option B's FIFO placement of the old registration |
| `JoinFlipBeforeCommitTests:40` fixture, :74 (kept half), :325, :390 | :325, the first action in the window after the answer is handled as the bound player's (routed by session); :390, #1640 F1: owed work held by a hold that doesn't park stays busy for the settle | "before its marker's delivery" |
| `TakeoverRetiresOldSessionTests:931`, :944 (×2) | A teardown or ceiling close against a join's answer: before the decision nothing binds; after a bound decision the flip answers `landClosed` | "the commit registers the mapping" |

### 3.4 Rewritten (W) and unchanged (U)

- `scripts/fortesting-baseline.txt`: mechanical update for the two removed WebSocketTransport test hooks.

- **W, ModelMoveRowsTests.swift:134** — mechanical rename of `mappingGeneration` to `startGeneration`.
- **W, JoinAttemptLifecycleTests.swift** — mechanical rename of `.mapping` to `.ledgerRead`.

- **W, `SupersedeCloseOrderTests:926`** "Refusal uses the keeper note credit even with a full ordinary mailbox": `refusedOwed([.registerMapping(…)])` (DEBUG) and `decideMapping` (release) use the mapping as an arbitrary owed command. They take another `AdapterMachine.Owed` case (`.supersedeClose`), or a harness step that owes one.
- **W, `SupersedeCloseOrderTests:107`:** `OrderedCloseRecordingTransport` drops `AdapterHarnessMappingSink`.
- **W, `LinkWorkerAwaitLintTests`:** the scanner's seed `launching` set (:428) drops `"enqueueMapping"`. The fixtures :770 / :912 / :975 / :986–988 swap the `.registerMapping` arm and the `enqueueMapping` text for another command (`.supersedeClose` / `enqueueClose`). They test the lint, not the mapping. If the lint's real-source pins count the `.registerMapping` arm, they go down by one.
- **U, `MachinePortLintTests:490`:** `"transport.send(Data(), to: .broadcast)"` is a string fixture for the port lint, never compiled; the lint matches the call, not the target.
- **W, `Examples/GameDemo/Tests/CountingTransportAnswerWaitTests`** :20, :62, :75–76: `.broadcast` to the benchmark's own `CountingTransport` becomes `.session(…)`. The rows test the answer wait, not the target.
- **W, `TransportAdapterJoiningAdmissionTests:238–244`:** `sessionIDs(for:)` takes the package `OutboundTarget`; the rows stay.

## 4. Design

- **D1. A session-only transport `EventTarget`; the adapter's own target type** (rev 0.1, Q1).
  - `SwiftStateTreeTransport.EventTarget` keeps `.session(SessionID)` only. `Transport.send(_:to:)` and `sendBatch(_:)` stay as requirements with that enum.
  - The adapter's internal target becomes a package `OutboundTarget` (`.session`, `.player`, `.broadcast`, `.broadcastExcept`), so the land's route keeps its behavior. It covers the three files A6 lists:
    - `EventSendingPipeline` (`SendDecision.immediate`'s target, the conversion at :103–146);
    - `TransportAdapter+Outbound.swift` (`sessionIDs(for:)`);
    - `TransportAdapter.swift` (:4592–4658).
  - `ViewCapture` and the test transports that matched the deleted cases (A6) drop those arms.
  - `Transport.send`'s documentation and `EventTarget`'s case docs (`Transport.swift:220–236`) say a transport delivers sessions, and a land's player and broadcast targets go through its adapter.
  - No runtime drop and no counter: the compiler is the guard.
- **D2. The seam after a bound decision.** `.registrationBound` sat in the writer's consumer, at the marker. Its users (§3.3) need "after the bound decision, before the owed follow-up runs". The seam is the start of `runJoinAnswerOwed`'s task (TA:3694–3720), named `.joinFollowUpStarted` (its HostWork category is `.joinFollowUp`, TA:3705). It is a hold point, so a row parks there as it parked at `.registrationBound`. #1640 F1's busy-while-held property (`:390`) still holds, because the task's HostWork is open across the hold.
- **D3. `landClosed` without the marker.** Today a bound decision's answer is `landClosed` when the marker's enqueue returns `.droppedAfterFinish` (TA:3521–3522; PR 3 D11: `finish`'s only caller is `onLandDestroyed`). Without the marker, the same branch reads the writer's finished flag (`OutboundWriter.isFinished`, OW:360, which says whether `finish(timeout:)` was called) in the same segment. J15 (`JoinEndChainTests:1382`) keeps its answer and loses only `mappingAttempts == 0`.
  - **What the marker's enqueue could return at `db669e1ac`** (A5, rev 0.1, Q3). The marker goes through `enqueueControl` (OW:330–345), which has two results:
    - `.accepted`: the decision's answer stands;
    - `.droppedAfterFinish` when `continuation` is nil: the answer becomes `landClosed`.
  - `.droppedOverCeiling` comes only from the frame path `enqueueLocked` (OW:297): a control element carries no bytes, so the ceiling never drops the marker, and no ceiling answer path needs a replacement.
  - `isFinished` (OW:360–364) reads the same `continuation == nil` under the same lock, so D3's read and the old refusal agree exactly.
  - The WST-side refusals (`registerSession` answering nil for an ended or replaced connection, `lateMappingCommits`) vanish with the map. They answered nothing to the join's caller: the marker's consumer discarded `registerSession`'s result (OW:219, `_ =`).
  - **Order with PR 4:** PR 4's rev 0.4 sends `.landEnded` from `TransportAdapter+LandKeeperTransport.swift:131` before the writer finish at :134. So when `isFinished` is true, the terminal latch is already set, and the two agree on order.
- **D4. Deletions.** Everything in §2.1 goes in one commit per layer:
  1. the WST map, the public and package `registerSession`, the counters and the log helper;
  2. `OutboundElement.mapping`, `enqueueMapping`, the consumer arm and `mappingHolds:`;
  3. 0b's `.registerMapping` / `.registerMappingForHarness` with the `runOwed` arm, `AdapterHarnessMappingSink` and `decideMapping`;
  4. option B's marker, with D3;
  5. the renames of §2.2;
  6. the rows of §3, by disposition.
- **D5. Lints and pins.** `LinkWorkerAwaitLint`'s launcher seed and any pin that counts `runOwed` arms (one fewer). No lint gains a rule here; #1715's M3a lint (transport calls only from the writer and command arms) becomes cheaper because the mapping call site is gone.

## 5. Public API change

> The transport's `SwiftStateTreeTransport.EventTarget` loses `.player`, `.broadcast` and `.broadcastExcept`; it addresses sessions only. `Transport.send(_:to:)` and `sendBatch(_:)` stay, with that enum. `registerSession(_:for:)` is removed from `WebSocketTransport` (it isn't a `Transport` requirement, `Transport.swift:27–108`). To reach a player or every client, emit through a land: its adapter expands the target through its own membership. The land DSL's `SwiftStateTree.EventTarget` is unchanged.

This is a source break for code that names the three cases or calls `registerSession`. The maintainer's "delete it" (#1710) covers it, and no Sources, Examples or Tools code calls either (A3, A6).

## 6. Order and verification

1. **Before code:** PR 3 merges. Rerun P1 at its merge commit (`P1-census.sh <merge sha>`), diff it against `P1-census.out`, and fold every changed line into §2 and §3. This is a plan revision with its own `Probes:` line.
2. **Code:**
   - Build before every push.
   - Run the touched suites: §3's files, `OutboundWriter*`, `WebSocketTransport*`, `AdapterTestPort` users, and the lint filter (`ModelHoldsLintTests|TurnRulesLintTests|LinkWorkerAwaitLintTests|PlainDataLintTests|ActFreezeLintTests|TurnInlinableLintTests`), with `--skip` for each filtered file's exit tests, computed over the whole filter.
   - CI runs the full suite and E2E.
3. **API-surface check** (rev 0.1): the compiler guards D1, so there is no mutant for it. The census rerun's A6 must list no `.player`/`.broadcast`/`.broadcastExcept` of the transport enum, and part A no `registerSession`.
4. **Mutants** (cloud):
   - D3 dropped, so J15 answers success: J15 goes red.
   - D2's hold removed: the S rows hang at their bound.

## 7. Questions (ruled by Review, rev 0.1)

- **Q1, the alternative:** remove the three cases from the public transport `EventTarget`, and give the adapter a package `OutboundTarget`. No runtime drop, no `framesDroppedUnroutedTarget`. §5 is rewritten. (D1)
- **Q2:** `BindFenceTests:378`'s second arm retires ("with no transport map there is no registration to fence"). The first arm stays, minus its map lines. (§3)
- **Q3:** D3 holds. The marker could only be `.accepted` or `.droppedAfterFinish`; the ceiling never drops a control element (A5). It agrees on order with PR 4's `.landEnded`. (D3)
- **Q4:** the renames in §2.2 go in this pull request.

## Pull requests

Pull requests: none yet — this is the spec; the code PR opens after PR 3 merges, carrying D1–D5 and §3.

## Probes

Probes: `Notes/plans/probes/2026-12-18-delete-transport-player-route/P1-census.sh` at `5cb39bdcc` adds one mapping counter observation to the ledger refusal row.

Probes: P1 — `Notes/plans/probes/2026-12-18-delete-transport-player-route/P1-census.sh`, output `P1-census.out` (git grep at `wip/b31c-pr3` `db669e1ac`, no build; rev 0.1 adds parts A5 and A6).

- **P1 (verified):**
  - Part A lists every Sources, Examples and Tools site of the deleted symbols.
  - Part A2 lists WST's three non-session arms.
  - Part A3 shows the only production `send` caller is `.session` (AutobahnEcho).
  - Part A4 lists the conformers.
  - Part A5 (rev 0.1) shows what the marker's enqueue can return: `.accepted` or `.droppedAfterFinish`; the ceiling only on frames; `isFinished` reads the same condition.
  - Part A6 (rev 0.1) lists every use of the transport enum's three cases outside WST.
  - Part B lists the 68 test lines with their enclosing `@Test`.
  - The §3 dispositions are read from the row names and doc comments. Each K row's dropped assertion is to be quoted in the code PR (assumption until then).
- **Also from #1715's P3** (on that pull request's branch, verified at main `c38d982bc`): `.broadcast` reaches another land's session, and `.player(p)` reaches p's session in another land.

## Rev 0.1 (Review's rulings on rev 0)

Probes: P1 — rev 0.1 reruns `Notes/plans/probes/2026-12-18-delete-transport-player-route/P1-census.sh` at `db669e1ac` with parts A5 and A6 added; output `P1-census.out`.

- **Q1:** the transport `EventTarget` becomes session-only, with a package `OutboundTarget` for the adapter. D1, §2.1, §2.3, §3.4 and §5 are rewritten, and the runtime drop is gone.
- **Q2:** `BindFenceTests:378` is split: the second arm retires, and the first stays without its map lines.
- **Q3:** D3 now records the marker's possible results (A5) and the order with PR 4's `.landEnded`.
- **Q4:** the renames are in this pull request.
- **§6:** the `.broadcast` mutant is replaced by an API-surface check in the census rerun.
