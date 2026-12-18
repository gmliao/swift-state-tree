# Delete the transport's player route and its mapping machinery (#1710, #546)

Status: open · rev 0 (spec only; no code until B3-1c PR 3 merges) · census at `wip/b31c-pr3` `db669e1ac`; rerun at PR 3's merge commit before the code (§6).

## 1. Decision and scope

- **The maintainer's decision (#1710):** delete the transport-level player/broadcast route, plus `WebSocketTransport`'s `playerSessions` map and all the mapping machinery. This ships as its own pull request, right after PR 3 merges. 0b merges as it is. `EventTarget` stays.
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
  - The adapter's own expansion of player and broadcast targets through its membership (`TransportAdapter+Outbound.swift` `sessionIDs(for:)`, `EventSendingPipeline`). That is the land's route and it stays.
  - The ledger (`liveConnections`, `isLiveConnection`, `joinGenerationSnapshot`, `connectionGeneration(for:)`), and the frame generation stamp.

## 2. Census (P1, at `db669e1ac`)

Line numbers are at `db669e1ac`; §6 reruns them at PR 3's merge commit.

### 2.1 Requirements and their callers

| Deleted requirement or symbol | Definition | Production callers | Notes |
|---|---|---|---|
| `Transport.send(_:to:)` / `sendBatch(_:)` with `.player`, `.broadcast`, `.broadcastExcept` | `Transport.swift:42/48`; WST `send` :481, arms :493/:502/:507; `dispatchBatch` :520, arms :530/:538/:542 | **none** (A3: the only production `send` is `Tools/AutobahnEcho/main.swift:35`, `.session`) | The requirements stay, because `Transport`'s default `sendSessionFrames` (`Transport.swift:160`) forwards `.session` frames through `sendBatch`. Only WST's routing of the three cases goes (Q1) |
| `WebSocketTransport.playerSessions` | WST:248 | readers: WST:494, :531 (the two arms above); writers: :391 (`stop`), :639–643 (disconnect removal), :687 (`registerSession`) | test hook `playerSessionsForTesting` WST:708, also read by `admittedNotRegisteredForTesting` TA:5074 |
| `WebSocketTransport.registerSession(_:for:)` (**public**) and `registerSession(_:for:connectionGeneration:)` (package) | WST:672, :680 | the writer's consumer OW:219 (package form); **no** Sources, Examples or Tools caller of the public form | `CountingTransport.registerSession` (Benchmarks :36) is that type's own method, uncalled (§2.3) |
| counters `mappingAttempts`, `lateMappingCommits`; `mappingRecordCountForTesting` | WST:255, :257, :693 | none in production; tests only (§3) | |
| `lastMissingPlayerLogAt`, `logDropMissingPlayer` | WST:259, :1067–1078; reset at :688 | the `.player` arms only | |
| `mapSession` / `commitMapping` / owner-keyed `unregisterSession` | gone at `db669e1ac` (PR 3 D5 deletes the hold API) | — | If PR 3's merge commit still has any of them, they go here too |
| 0b's owed `.registerMapping(SessionID, PlayerID, generation:)` and `.registerMappingForHarness` | `AdapterMachine.swift:19`, :31; harness step :466–467 | `runOwed` arm TA:310–311; option B's marker TA:3700–3701 | 0b merges as it is; this PR removes both cases and the arm |
| `OutboundElement.mapping`, `enqueueMapping`, the consumer arm, `mappingHolds:` | OW:69, :320–321, :216–221, :200; passed at TA:1546 | TA:311, TA:3701 | The consumer arm holds `.registrationBound` (OW:217): see §4 D2 |
| `AdapterHarnessMappingSink` / `recordMapping` / `AdapterTestPort.decideMapping` | `AdapterTestPort.swift:50–51`, :61–65 | OW:220–221; tests (§3) | |
| option B's marker | TA:3694–3702 (`runJoinAnswerOwed` enqueues the mapping for a bound decision) | its result feeds TA:3482–3483 (`droppedAfterFinish` → `landClosed`) | The landClosed answer stays, from another source: §4 D3 |
| `TransportAdapterHoldPoint.registrationBound` | TA:96 | OW:217 | §4 D2 |

### 2.2 Kept, renamed or re-pointed (not deleted)

| Symbol | Where | Why it stays | Change |
|---|---|---|---|
| `mappingRequested: UInt64??` | `AdapterMachine+Sessions.swift:99`, `+Membership.swift:84`; written at `+Sessions.swift:362` | It holds the start's ledger generation: the outer nil means not asked, the inner nil a ledgerless direct join. `connectionGenerations` (TA:2921, :2946) and `ledgerEnded` (TA:3442, :3559, :1949) read it through `mappedGeneration` | Rename to `startGeneration` (and `mappedGeneration` → `startConnectionGeneration`) in the same PR: the name no longer describes a mapping (Q4) |
| `StartReads.mappingGeneration` | `TransportAdapter+Flows.swift:122`, :301–303 | the same value at the ledger read | Rename with the above |
| `InTurnJoinDecision.transportRegistered`, `.markJoinRegistered` | `+Sessions.swift:173`, :237, :441–443; TA:3643 | It means "the bind ran", the flip's readiness | Keep the semantics; renaming is optional (Q4) |
| `admittedNotRegisteredForTesting` | TA:5071–5077 | It is used by rows that stay (§3, group K) | Drop the `playerSessionsForTesting` read; answer from the model alone |
| `JoinTimeout` lifecycle `.mapping` | `JoinTimeout.swift:146` | It is the pre-keeper stage, now the ledger read | Rename to `.ledgerRead` (Q4) |

### 2.3 Conformers to update

| Conformer | Today | Change |
|---|---|---|
| `WebSocketTransport` | routes `.player` through `playerSessions`, and `.broadcast`/`.broadcastExcept` over every `sessionQueues` entry (which crosses lands) | The three arms in `send` and `dispatchBatch` stop routing (Q1). `logOutgoing` (WST:1021–1025) keeps its description switch |
| `SwiftStateTreeBenchmarks/CountingTransport` | counts any target; its own `playerSessions` (:13) and `registerSession` (:36–37), commented "required by TransportAdapter" | Delete the dictionary and the method: nothing calls them, and the comment is false |
| `Examples/GameDemo/.../EncodingBenchmark/CountingTransport` + `ViewCapture.target(_:)` | counts and captures any target; `ViewCapture` switches on all four cases | **No change**: `EventTarget` keeps its cases |
| `KeeperStepBench/StepWorkload` | `send` is a no-op | none |
| about 60 test transports (Tests, Demo, GameDemo) | count, record `"\(target)"`, or nothing; they only ever get `.session`, through the default `sendSessionFrames` | none, except `SupersedeCloseOrderTests`' `OrderedCloseRecordingTransport`, which drops its `AdapterHarnessMappingSink` conformance (§3) |

## 3. Test rows

The rows come from P1 part B, 68 lines over 17 files. Each row has one disposition:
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
| `AdapterLateRegistrationTests:102` "…leaves no mapping of its own, and the newer one stays" | #1274: an undo spares a newer connection's mapping | No mapping to undo |
| `JoinEndChainTests:338` "A bind refused after the transport mapped the player leaves no mapping of the session" | A refused bind's mapping kept routing player sends to a dropped session | No transport routing by player |
| `JoinEndChainTests:496` "r18: only the bound end registers a mapping" (×3 args) | option B: only a bound decision queues the marker | No marker |
| `JoinEndChainTests:545` "r18: a denied join never registers or receives a player send" | r18/F1 and #1710: a public send during `CanJoin` must not reach a denied joiner | The public player route is gone |
| `JoinEndChainTests:1192` "A public WebSocket player send can reach the old socket before its takeover close" | #1710's bypass, pinned to turn red once ordered | The bypass is deleted, which resolves #1710 |
| `SupersedeCloseOrderTests:734` "FIFO: public player routing changes only at marker consumption" (×2) | option B: the routing change happens at the marker's FIFO position | No marker, no routing |
| `SupersedeCloseOrderTests:999` "A ledgerless transport observes the nil-generation mapping only at FIFO consumption" | the harness sink's view of the marker | No marker, no sink |
| `WebSocketTransportRegisterSessionTests` (whole suite: :32, :42, :56, :65, :90, :97, :104) | `registerSession`'s contract: connected only (#549), the generation (B3-4 row e), the disconnect race | The API is removed. The connected/generation facts the suite also shows are the ledger's, which `isLiveConnection` rows pin |

**Split row:** `JoinFlipBeforeCommitTests:74` "A tick land's joiner has its join frames before its mapping commits; a transport player send reaches it only after".
- **Retired half:** "a transport player send reaches it only after".
- **Kept half (K/S):** the joiner's frames come from its commit tick's own pass, r32 (#1328 acceptance 1, mutant M-R16.4); the hold re-seats.

### 3.2 Kept (K): the mapping assertion goes

- `BindFenceTests:146` r2; :210 r1s; :262 r1t control (`lateMappingCommits == 0`); :346 r3 (`mappingRecordCountForTesting() == 0`); :369 r2b on the join's end; :404 r2c.
- `JoinEndChainTests:173` E1; :208 E2; :428 r19; :450 r19b; :576 r18 refused concurrent start (`mappingAttempts == 0`); :647 X2 (×2); :706 x2; :740 x2c; :765 d1; :816 d1b; :878 x3; :1075 Cell 6; :1247 J9/J12/J13 (×3); :1313 J15 (rewritten with D3, which keeps its `landClosed` answer).
- `JoinFlipBeforeCommitTests:203` (×2).
- `RoutedJoinSupersededTests:1860`.
- `TakeoverRetiresOldSessionTests:662` (×2), :761, :1078.
- `DifferentialHarnessHooksTests:383`.
- `DiffLeaveTurnTests:85` (NIO) and `TransportAdapterJoinFlipTests:825` use `admittedNotRegisteredForTesting`: unchanged rows, through the hook's model-only answer (§2.2).

Each of these states its property in its name without the map: the join binds nothing, leaves the entry once, starts no keeper join, or answers `landClosed`. The PR re-reads each row and quotes the assertion it drops.

### 3.3 Re-seated (S): `.registrationBound` holds

| Row | Property kept | Map-only part dropped |
|---|---|---|
| `BindFenceTests:226` r1t | #1460: the binding's owner is the disconnect `stop` delivers, and it leaves the keeper's entry once | "the commit is counted late" (`lateMappingCommits`) |
| `BindFenceTests:378` r2b direct (×2) | The `.joinAnswerStep` arm: a direct join never binds a replacement socket (the generation snapshot) | The `.registrationBound` arm's "the marker maps the old generation only": that arm retires, or re-seats if D2's seam gives it a meaning (Q2) |
| `JoinAnswerWindowLeakTests:78` (fixture) and `JoinEndChainTests:1125` Review-2 | Review-2 on 2c: a disconnect between the answer and the owed work leaves the keeper's player once | "no mapping is committed for the removed connection" |
| `JoinEndChainTests:1152` "Adapter player sends after takeover reach only the replacement" | The adapter's own player sends after a takeover go only to the replacement | Option B's FIFO placement of the old registration |
| `JoinFlipBeforeCommitTests:40` fixture, :74 (kept half), :325, :390 | :325, the first action in the window after the answer is handled as the bound player's (routed by session); :390, #1640 F1: owed work held by a hold that doesn't park stays busy for the settle | "before its marker's delivery" |
| `TakeoverRetiresOldSessionTests:931`, :944 (×2) | A teardown or ceiling close against a join's answer: before the decision nothing binds; after a bound decision the flip answers `landClosed` | "the commit registers the mapping" |

### 3.4 Rewritten (W) and unchanged (U)

- **W, `SupersedeCloseOrderTests:921`** "Refusal uses the keeper note credit even with a full ordinary mailbox": `refusedOwed([.registerMapping(…)])` (DEBUG) and `decideMapping` (release) use the mapping as an arbitrary owed command. They take another `AdapterMachine.Owed` case (`.supersedeClose`), or a harness step that owes one.
- **W, `SupersedeCloseOrderTests:107`:** `OrderedCloseRecordingTransport` drops `AdapterHarnessMappingSink`.
- **W, `LinkWorkerAwaitLintTests`:** the scanner's seed `launching` set (:428) drops `"enqueueMapping"`. The fixtures :770 / :912 / :975 / :986–988 swap the `.registerMapping` arm and the `enqueueMapping` text for another command (`.supersedeClose` / `enqueueClose`). They test the lint, not the mapping. If the lint's real-source pins count the `.registerMapping` arm, they go down by one.
- **U, `MachinePortLintTests:490`:** `"transport.send(Data(), to: .broadcast)"` is a string fixture for the port lint; `EventTarget` keeps `.broadcast`.
- **U, `Examples/GameDemo/Tests/CountingTransportAnswerWaitTests`** :20, :62, :75: `.broadcast` to the benchmark's own `CountingTransport`, which counts any target.

## 4. Design

- **D1. WebSocketTransport's non-session targets.** `send` and `dispatchBatch` route only `.session`. A `.player`, `.broadcast` or `.broadcastExcept` frame is not delivered:
  - it is counted (`framesDroppedUnroutedTarget`);
  - it is logged once per rate window;
  - a DEBUG `assertionFailure` names the change.
  - `Transport.send`'s documentation and `EventTarget`'s case docs (`Transport.swift:220–236`) say a transport delivers session targets only, and a land's player and broadcast targets go through its adapter.

  The alternative is Q1.
- **D2. The seam after a bound decision.** `.registrationBound` sat in the writer's consumer, at the marker. Its users (§3.3) need "after the bound decision, before the owed follow-up runs". The seam is the start of `runJoinAnswerOwed`'s task (TA:3694–3720), named `.joinFollowUpStarted` (its HostWork category is `.joinFollowUp`, TA:3705). It is a hold point, so a row parks there as it parked at `.registrationBound`. #1640 F1's busy-while-held property (`:390`) still holds, because the task's HostWork is open across the hold.
- **D3. `landClosed` without the marker.** Today a bound decision's answer is `landClosed` when the marker's enqueue returns `.droppedAfterFinish` (TA:3482–3483; PR 3 D11: `finish`'s only caller is `onLandDestroyed`). Without the marker, the same branch reads the writer's finished flag (`OutboundWriter.isFinished`, OW:360, which says whether `finish(timeout:)` was called) in the same segment. J15 (`JoinEndChainTests:1313`) keeps its answer and loses only `mappingAttempts == 0`.
- **D4. Deletions.** Everything in §2.1 goes in one commit per layer:
  1. the WST map, the public and package `registerSession`, the counters and the log helper;
  2. `OutboundElement.mapping`, `enqueueMapping`, the consumer arm and `mappingHolds:`;
  3. 0b's `.registerMapping` / `.registerMappingForHarness` with the `runOwed` arm, `AdapterHarnessMappingSink` and `decideMapping`;
  4. option B's marker, with D3;
  5. the renames of §2.2;
  6. the rows of §3, by disposition.
- **D5. Lints and pins.** `LinkWorkerAwaitLint`'s launcher seed and any pin that counts `runOwed` arms (one fewer). No lint gains a rule here; #1715's M3a lint (transport calls only from the writer and command arms) becomes cheaper because the mapping call site is gone.

## 5. Public API change

> `WebSocketTransport.registerSession(_:for:)` is removed. `WebSocketTransport.send(_:to:)` and `sendBatch(_:)` deliver `.session` targets only: `.player`, `.broadcast` and `.broadcastExcept` are no longer routed by the transport (dropped, counted, and a DEBUG assertion). Address a session, or emit through a land, whose adapter expands player and broadcast targets through its own membership. `EventTarget` keeps its cases, and the `Transport` protocol's requirements are unchanged.

## 6. Order and verification

1. **Before code:** PR 3 merges. Rerun P1 at its merge commit (`P1-census.sh <merge sha>`), diff it against `P1-census.out`, and fold every changed line into §2 and §3. This is a plan revision with its own `Probes:` line.
2. **Code:**
   - Build before every push.
   - Run the touched suites: §3's files, `OutboundWriter*`, `WebSocketTransport*`, `AdapterTestPort` users, and the lint filter (`ModelHoldsLintTests|TurnRulesLintTests|LinkWorkerAwaitLintTests|PlainDataLintTests|ActFreezeLintTests|TurnInlinableLintTests`), with `--skip` for each filtered file's exit tests, computed over the whole filter.
   - CI runs the full suite and E2E.
3. **Mutants** (cloud):
   - D3 dropped, so J15 answers success: J15 goes red.
   - D1's arm still routes `.broadcast`: #1715's P3, kept as a new row "a public broadcast on a shared transport reaches no session", goes red.
   - D2's hold removed: the S rows hang at their bound.

## 7. Questions

- **Q1 (for Review; the maintainer if it changes API):** does the transport's `EventTarget` keep `.player`/`.broadcast`/`.broadcastExcept`?
  - D1 says yes: the adapter uses those cases internally (`EventSendingPipeline.swift:30`, :102–146; `TransportAdapter+Outbound.swift:185–209`), `ViewCapture` and test transports compile unchanged, and "EventTarget stays" is the decision.
  - The cost is a runtime drop instead of a compile error for an external caller.
  - The alternative: remove the three cases from the transport's public enum and give the adapter a package `OutboundTarget` (3 files, plus `ViewCapture`). A caller then fails to compile instead of losing frames.
- **Q2:** D2's seam (`.joinFollowUpStarted` at the follow-up task's start). Does `BindFenceTests:378`'s second arm keep a meaning there, or retire with the marker?
- **Q3:** D3 reads `OutboundWriter.isFinished` in the decision's segment. Is anything else between the decision and the old marker's enqueue that the marker's refusal covered (PR 3 D11)? At `db669e1ac`, `finish`'s only caller is `onLandDestroyed` (the PR 3 plan's fact), so the flag and the refusal agree.
- **Q4:** the renames in §2.2 (`mappingRequested` → `startGeneration`, `JoinTimeout.mapping` → `.ledgerRead`): in this PR, or a separate rename? Recommended here, since this PR is the one that makes the old names false.

## Pull requests

Pull requests: none yet — this is the spec; the code PR opens after PR 3 merges, carrying D1–D5 and §3.

## Probes

Probes: P1 — `Notes/plans/probes/2026-12-18-delete-transport-player-route/P1-census.sh`, output `P1-census.out` (git grep at `wip/b31c-pr3` `db669e1ac`, no build).

- **P1 (verified):**
  - Part A lists every Sources, Examples and Tools site of the deleted symbols.
  - Part A2 lists WST's three non-session arms.
  - Part A3 shows the only production `send` caller is `.session` (AutobahnEcho).
  - Part A4 lists the conformers.
  - Part B lists the 68 test lines with their enclosing `@Test`.
  - The §3 dispositions are read from the row names and doc comments. Each K row's dropped assertion is to be quoted in the code PR (assumption until then).
- **Also from #1715's P3** (on that pull request's branch, verified at main `c38d982bc`): `.broadcast` reaches another land's session, and `.player(p)` reaches p's session in another land.
