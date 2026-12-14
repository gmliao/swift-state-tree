# B3-4: the bind's fences — a registration whose connection ended (#1272) and mappings with an owner (#1274) (#546)

Rev 2, plus the code PR's amendments in §10 (MF6's pending/active split in D2, r1t's keeper entry, the ledger refusal's own counter, the differential row). **Scope shrunk to D1 and D2** (Main's decision, Review agrees): rev 1's D3 (the admission kept in the keeper's step, `bindAdmission`, the supersede's lag end as mail) moves to a B3-3d rev 2 plan, with Codex's B1–B4 on rev 1, the rebind interval and Review's question on the entry rule (§8). This PR no longer amends B3-3d. Rev 2 also folds Codex's B5 (`stop`'s stale-alive case, argued from the host's lifecycle, with probe P4) and B6 (a nil accepted generation that the transport maps).

Earlier: rev 1 answered Codex's NOT GO on rev 0.1 (7 must, with P2 and P3); rev 0.1 folded Review's GO items on rev 0 (§7). Q1 answered by Main: the B3 plan's own B3-4 list becomes B3-5.

- **Base:** main at 892c7d83 for P1–P3; rev 2's readings (P4) at main 7ff9adb9. All are git grep, no build, except P3 (built and run); output under Probes.
- **Inputs:**
  - `2026-12-10-b3-membership-on-the-core.md` rev 4: rows c, d, e, f; §3.1.2; its B3-4 item, R11;
  - `2026-12-13-b3-3d-one-join-chain.md` rev 3a: B3-3d lands after B3-4 and calls a bind with B3-4's two fences; its rev 2 plan decides the rest (§8);
  - #1272 and #1274, both deferred from #1269.

## 1. Scope

B3-4 is the two transport fences #1269 left open, which B3-3d's bind needs:

1. **#1272.** A bind refuses a registration, or a join's end, whose connection ended before the bind (D1).
2. **#1274.** Each player-to-session mapping has an owner, so an undo removes only its own hold (D2).

The bind B3-3d's admission mail calls (rev 1's D3) is not in this slice: it moves to B3-3d's rev 2 plan (§8).

The B3 plan's own B3-4 list moves to B3-5, after B3-3d (Q1, answered by Main):
- `WithdrawToken` on the membership inputs;
- #240's defaults;
- `JoinAdmission.refused`;
- the D2 stamp;
- G5 and G7's reused-ID rows.

## 2. Today (P1)

- **The registration's bind runs outside the model's turns.** It is a fenced act from the chain's worker (`worker.interimAct { access in access.registerBind(plan) }`, Flows:409). Flow.swift:262 calls such an act "an interim exception (#1427): a fenced act runs host code from a worker, outside the model's turns". So **the bind takes no mail**, and a notice posted to the adapter's mailbox is not seen by it (R1). This changes #1272's proposed fix (D1).
- **The transport's disconnect.**
  - In its first segment, `handleDisconnection` removes the queue (WebSocketTransport:543) and every `playerSessions` entry of the session (:548).
  - Only then does it await `delegate?.onDisconnect` (:554, R2).
  - So from :543 on, the transport knows the connection ended, and the adapter doesn't until its queued disconnect runs.
- **The mapping.**
  - `mapSession` answers `inserted` (WST:598).
  - The chain keeps `mappedGeneration` only when it inserted (Flows:402, :471).
  - `unregisterSession` removes by (player, session, generation) (WST:608).
  - Nothing names the call that wrote the mapping (R3).
- **Connection generations** come from one counter per transport (`lastConnectionGeneration += 1`, WST:494), so a generation is never reused on a transport (R4).
- **`registerBind` refuses `.connectionNotLive` only on the transport's own nil answer** (TA:1903, R5). A close after the transport's answer isn't seen.
- **The join's end has the same window.** Its transport link calls `mapSession` (Flows:466), then `joinEndBind` (TA:3409) binds (R6).
- Rev 1's readings for D3 (a mail's wake, the in-turn sync's mail take, the in-step admission's writes, the supersede's nested query; R7–R9, P2 M5–M7) go with D3 to B3-3d's rev 2 plan.
- **`stop` clears in bulk** (P2 M1). `stop(closingWith:)` empties `sessionQueues` and `playerSessions` (WST:311–312) before it awaits each close (:320, `try?`). NIOLandServer:434 calls it at shutdown.
- **`stop` delivers no disconnect itself** (P4 B5a, B5b, B5c).
  - It never calls `handleDisconnection`, and it swallows a close's error.
  - The NIO handler enqueues its own `handleDisconnection` when the handler goes (WebSocketSessionHandler:376, :389).
  - A `handleDisconnection` that finds no queue returns early only for a session the server closed (`serverClosedSessions`, WST:531). `stop` adds none, so after `stop` the handler's call still reaches `onDisconnect` (:554).
- **The managed host stops the transport last** (P4 B5d). `NIOLandHost`'s shutdown:
  - closes the sessions and awaits their leaves (step 3, NIOLandHost:869);
  - destroys the lands (step 4, :881), whose adapters end their session tickets in `onLandDestroyed` (TA+LKT:131–132);
  - ends the abandoned lands' session tickets (step 5, :896; NIOLandServer:426);
  - only then stops the transports (step 6, :908; NIOLandServer:434).
- **A bind checks its ticket first** (P4 B5e, TA:1894). An ended ticket refuses before any write.
- **A nil accepted generation maps the live connection** (P4 B6).
  - `mapSession` compares generations only when given one (WST:597), and the transport link records its answer (`acceptedByTransport`, Flows:400, :469).
  - The package registration takes `connectionGeneration: UInt64? = nil` (Membership:56).
  - Today's row-e refusal fires only when the caller gave a generation (TA:1903).

## 3. Decisions

### D1. #1272: a liveness ledger, written at every removal of a live connection and read by the bind

**Change.**
- `WebSocketTransport` keeps a lock-guarded mirror of each session's live connection generation, `liveConnections: Mutex<[SessionID: UInt64]>`. **Every write of `sessionQueues` writes it in the same segment** (Known-traps: every removal site):
  - the accept, WST:505;
  - the disconnect's removal, :543;
  - `stop`'s `removeAll`, :311, which clears it (M1).
- `Transport` gains a public requirement, `nonisolated func isLiveConnection(_ sessionID: SessionID, generation: UInt64) -> Bool?`, with a default of `nil` ("not known") in a protocol extension.
- `WebSocketTransport` implements it as a **public, nonisolated method with the requirement's exact type, `Bool?`**. The witness is explicit: P3 shows that a non-public method returning `Bool` isn't a witness, and a call through `any Transport` then gets the default `nil` (M2).
- The binds call it through `any Transport` (the adapter's `transport`), not through a cast. Rows r1 and r2 go through the existential.
- `registerBind` and `joinEndBind` read it **after their refusal records and marks checks and before their first binding write** (S1's wording). A known-ended generation (`false`) refuses with `.connectionNotLive` and binds nothing.
- **Which generation the read names (B6).** The bind reads the ledger for `acceptedByTransport ?? acceptedGeneration`: the generation the transport mapped when it answered, else the caller's.
  - A caller with no generation whose mapping the transport answered with g is fenced on g. Rev 1's text named only the accepted generation, so this case read nothing and could bind a connection that ended at `.registrationTransportAnswered`.
  - The both-unknown case is unchanged: no caller generation and no transport answer (a transport that isn't a `WebSocketTransport`, or a session it never connected) reads nothing and binds without a mapping, as today (TA:1903's comment).
  - The ledger's own `nil` ("not known", the protocol default) binds as today. Only `false` refuses.

**The invariant (the `ifCurrent` rule).** The ledger read and the bind's binding writes share one synchronous segment of the adapter, with no await between. That rule constrains the adapter's segment. It does not serialize the read with the transport actor's segment (Codex on 9db69cda): the Mutex read and the transport's removal race.
- A removal whose ledger write lands before the read is seen, and the bind refuses.
- A removal that lands after the read is the stale "alive" case below.

Rev 0.1's "a removal at :543 can't be missed" overclaimed and is withdrawn.

**Why a stale "alive" is safe, per path.** In each path, the read says alive and the transport then removes the connection. That is safe only if the adapter hears of the end after the bind's writes, and from someone who owns it:
- **Registration:** the disconnect chain queues on the session lane behind the registration's chain, which holds the lane until its bind ends.
- **Join end:** the same lane order.
- **`stop`, argued from the host's lifecycle (B5), not from `stop`:** `stop` delivers no disconnect and swallows close errors (§2). So the case depends on who runs `stop`.
  - **Under `NIOLandHost`'s shutdown** the transports stop last (step 6), after every land was destroyed or had its session tickets ended (steps 4 and 5). A bind still in flight then finds its ticket ended and refuses first (TA:1894), so no binding is written after `stop` begins. The NIO handler's own disconnect, which reaches `onDisconnect` after `stop` (WST:531, :554), owns anything earlier.
  - **A host that calls `stop` on a live land** (the public transport API, outside `NIOLandHost`): a bind that read "alive" just before `stop`'s `removeAll` binds, and its `commitMapping` answers `false` (the record is gone). With an NIO connection, the handler's disconnect still reaches the adapter's `onDisconnect`, on the lane after the bind, and ends the binding. With a connection type that reports no disconnect, nothing does until the land's teardown. That is today's behaviour for any binding at `stop`, not one B3-4 adds; B3-4 promises no more.
- **What a `false` commit after a bind means:** the transport ended the connection after the bind's ledger read. The bind link writes nothing more: there is no mapping to undo, and an await-then-act cleanup is the pattern the reentrancy rule forbids. It counts the case (`lateMappingCommits`, a diagnostic) and leaves the binding to its owner: the session's disconnect, or the land's teardown. Row r1t checks the NIO path.

**Rows (red first):**
- r1 `registrationBindAfterSocketClosedIsRefused` (#1272's case), driven with the **adapter as the transport's direct delegate**: the router's `onDisconnect` forwards from a Task (LandRouter:399), so a router-driven row could pass with the write misplaced (S1).
  - Steps: hold at `.registrationTransportAnswered`, close the socket (`handleDisconnection` runs to its `onDisconnect`, which queues behind the registration on the lane), then release.
  - Expect:
    - `.refused(.connectionNotLive)`;
    - no adapter binding for the session;
    - the transport's mapping empty, with no hold or committed mark left for the pair;
    - the chain's late undo a no-op;
    - no keeper leave for this registration.
- r1s `registrationBindDuringStopIsRefused` (M1). Hold at `.registrationTransportAnswered`, run `stop(closingWith:)` with its first close held, then release the registration. Expect the same as r1, and no holds or marks left after `stop`.
- r1t `bindBeforeStopIsEndedByTheHandlersDisconnect` (B5). `registerBind` is synchronous, so no hold fits between its read and its writes. The row holds at a new point after the bind act and before `commitMapping` (`.registrationBound`), runs `stop` there, and releases. That is the state the race leaves: a bind made on a live read, then the record gone.
  - Expect the bind to bind and `commitMapping` to answer `false` (`lateMappingCommits` 1).
  - Then the NIO-style `handleDisconnection` for the session (as WebSocketSessionHandler:389 sends after `stop`) must reach the adapter's `onDisconnect` and end the binding: exactly one OnLeave.
  - Assumption checked here: `handleDisconnection` after `stop` isn't swallowed (WST:531).
- r2 `joinEndBindAfterSocketClosedIsRefused`. The same, on the join end's transport link, which **reuses `.registrationTransportAnswered`** (Flows:472, the nit). Expect no bind and exactly one OnLeave for the inserted entry.
- r2b `nilAcceptedGenerationMappedThenClosedIsRefused` (B6). A registration through the package API with `connectionGeneration: nil` on a live WebSocket session. The transport maps it (generation g); close the socket at `.registrationTransportAnswered`; release. Expect `.refused(.connectionNotLive)`, no binding, and no hold or mark left. Ticket live and marks clear until the read, so the ledger is the only failing predicate.
- r2c `bothGenerationsUnknownBindsAsToday` (B6's compatibility case): a session the transport never connected, no caller generation. Expect the bind as today, with no mapping. Green on arrival.
- r3 `closeBeforeTransportAnswerUnchanged` and r4 `nonWebSocketTransportBindsAsToday`: green on arrival, the characterization rows.

**Mutants:**
- M-D1a: the bind ignores the ledger. r1, r1s, r2 and r2b go red.
- M-D1b: the ledger written after `onDisconnect`'s await. r1 goes red: with the adapter as the direct delegate, `onDisconnect` waits on the lane behind the held registration.
- M-D1c: `stop` doesn't clear the ledger. r1s goes red.
- M-D1d: the witness returns `Bool`, not `Bool?`. r1 goes red, because the existential gets `nil`.
- M-D1e: the read names `acceptedGeneration` only (rev 1's text). r2b goes red.

### D2. #1274: a mapping record of holds and a commit mark, per (player, session)

**Change.**
- The transport keeps, per (player, session), a record `{ holds: multiset of owner tokens, committed: Bool }`. The mapping (`playerSessions`) exists exactly while its record has a hold or is committed. **Amended in §10 (MF6):** the record exists while it has a hold or is active (committed); the routable mapping in `playerSessions` exists exactly while it is active. That is the provenance M3 asked for: the record, not "who inserted", decides.
- `mapSession` takes a hold, a per-transport counter token, and answers `(generation, owner)`.
- `unregisterSession(_:for:owner:)` removes that token if it is outstanding; a token that isn't is a no-op. If no hold remains and the record isn't committed, the mapping and the record go.
- `commitMapping(_:for:owner:) -> Bool` (S2) requires the token outstanding, then moves it to the commit mark. A late commit, after a cleanup or an undo, is a no-op answering `false`. It runs in the bind link right after a bind act that bound, before the link returns, as the undo runs after a refusal.
- **The public wrapper** `registerSession(_:for:)` (WST:578–588) isn't transactional, so it commits its own token before returning (M4).
- **Cleanup at every removal site** (Known-traps): the disconnect's mapping cleanup (WST:548) and `stop`'s `removeAll` (:312) drop the records with the mappings, so nothing leaks per session (Review's rev 0 fold 2, M1). So a commit after either answers `false`; D1 says what that means for the binding.

**Truth table** (Review's ask (d)). Start: A's call inserted the mapping (holds {A}), and B's call mapped the same pair (holds {A, B}). Each cell is the state after both actions.

| Order | No commit | B commits | A commits |
|---|---|---|---|
| A undoes, then B undoes | holds {} → **removed** | n/a (B can't both commit and undo) | n/a |
| B undoes, then A undoes | holds {} → **removed** | n/a | n/a |
| A undoes, B commits (either order) | n/a | holds {}, committed → **stays** | n/a |
| B undoes, A commits (either order) | n/a | n/a | holds {}, committed → **stays** (#1269's MF2 row) |
| only B undoes | holds {A} → **stays** until A ends | n/a | n/a |
| only A undoes | holds {B} → **stays** until B ends | n/a | n/a |

Three more cases:
- **A mapping committed before any hold** (the public wrapper, or an earlier bind): later holds come and go, and the mapping stays.
- **A late undo or commit after the cleanup:** no record, so a no-op. The mapping stays absent.
- **Rev 0.1's rule** ("remove only if the undoing hold inserted it"): it leaves the mapping after "A undoes, then B undoes" with no commit, because B didn't insert. That is M3's leak.

**Rows (red first):**
- r5 `oldAdapterRollbackPreservesReplacementRegistrationMapping` (#1274's case): B committed, and B still holding.
- r5b `bothRollbacksRemoveTheMappingInEitherOrder` (M3): the two no-commit orders.
- r6 `refusedReregistrationPreservesCommittedTransportMapping`: stays green.
- r7 `lastUncommittedHoldRemovesInsertedMapping`: today's undo.
- r7b `directRegistrationLeavesNoProvisionalHold` (M4): after `registerSession(_:for:)`, zero holds and one committed mark.
- r7c `lateCommitAfterCleanupIsANoOp` (S2).

**Mutants:**
- M-D2a: undo by (player, session, generation). r5 goes red.
- M-D2b: rev 0.1's insert-provenance rule. r5b goes red.
- M-D2c: the wrapper doesn't commit. r7b goes red.
- M-D2d: commit without the outstanding check. r7c goes red.

## 4. Exit and owner table (the bind's paths after this slice)

| Path into a bind | Who decides | Who owns the leave if it refuses | Who owns the mapping |
|---|---|---|---|
| registration, live connection | `registerBind` (interim act) | n/a: a registration doesn't insert | its hold → `commitMapping` |
| registration, connection ended (disconnect or `stop`) after the transport's answer | `registerBind` reads the ledger | n/a | none left: the removal site dropped the record; the late undo is a no-op |
| registration, keeper rebound mid-flight (#1274) | the old adapter's `registerBind` refuses on its sink | n/a | the old adapter's hold only (D2's table) |
| registration, no caller generation, mapped as g, connection ended after the answer (B6) | `registerBind` reads the ledger for g | n/a | none left (cleanup) |
| registration bound, then `stop` removed the connection (B5) | the bind bound; `commitMapping` answers `false` | the session's disconnect (the NIO handler's, after `stop`), else the land's teardown | none (the record went with `stop`) |
| join end, live | `joinEndBind` | n/a | its hold → `commitMapping` |
| join end, connection ended after the transport's answer | `joinEndBind` reads the ledger | the end chain's `leaveGeneration` (today) | none left (cleanup) |
| the transport's disconnect, after a committed bind | the adapter's disconnect chain | the disconnect chain | the cleanup drops the record |

## 5. Questions

- **Q1 (Main, answered).** The public changes (`WithdrawToken`, #240's defaults, `JoinAdmission.refused`, the D2 stamp, G5 and G7's reused-ID rows) become **B3-5: the public changes**, after B3-3d. The exception: if Review finds one that B3-4 or B3-3d depends on, only that piece moves forward. When this plan merges, the B3-5 line is added to #546.
- **Q2 (withdrawn in rev 2).** Rev 1 amended B3-3d's D2c row and r13 to D3's shape. With D3 moved to B3-3d's rev 2 plan, this PR leaves B3-3d unchanged, and that plan decides both.
- **Q3 (Review, answered at rev 0's GO: the ledger as the transport-side `GenerationTable` ticket).** The ledger (D1) is a lock-guarded mirror written outside turns, the void flag's shape. Is that acceptable as an interim until binds are adapter steps? The alternative, a model mark fed by mail, is seen only by adapter steps (R1), and today's bind isn't one.

## 6. Public API

- `Transport.isLiveConnection(_:generation:) -> Bool?`: a public protocol requirement, additive, with a default of `nil`. **Approved by Main, additive with a default** (Review on rev 0).
- `WebSocketTransport.isLiveConnection(_:generation:) -> Bool?`: public and nonisolated, the requirement's explicit witness (M2, P3).
- `package`: `commitMapping(_:for:owner:)`, `unregisterSession(_:for:owner:)`, `mapSession`'s `(generation, owner)` answer, the adapter's `lateMappingCommits` diagnostic, and the hold point `.registrationBound` (r1t).
- The public `registerSession(_:for:)` keeps its signature and behaviour, and commits its hold (M4).

## 7. Review on rev 0 (#1450, GO at 9db69cda), folded in rev 0.1

1. **The ledger read and the bind's writes in one synchronous segment** (the `ifCurrent` rule). This is D1's stated invariant. D1 now also says, per path, why a stale "alive" is safe: the disconnect reaches the adapter after the bind's writes.
2. **Holds and committed marks dropped with the cleanup at WST:548,** so they don't leak per session. A late undo is a no-op; r1 checks both.
3. **Public API:** §6.
4. **Q2: yes** (rev 0.1 and rev 1; withdrawn in rev 2, §5). Rev 0.1's diff amended B3-3d:
   - its D2c row and r13's expectation: the in-step call writes the joining record and the supersede through `assumeIsolated`, and the mail step advances or abandons the record;
   - a sentence that these stay actor state until a later slice. That slice can't write them from a keeper step (B3-3d's H5), so it needs another route.

Nit: "multiset", not "stack" (D2).

## 8. Rev 2: Codex on rev 1 (171e3c66) and the split

Codex on rev 1 (gpt-6.3-astra, effort low, read-only; unprobed at the time) and Review's round on rev 1. Main's decision (Review agrees): B3-4 is D1 and D2; D3 and everything on it move to a B3-3d rev 2 plan against #1444's plan.

**Folded here:**
- **B5 (should):** `stop`'s stale-alive case. D1 now argues it from the host's lifecycle, with P4, and says what a `false` commit after a bind means. Row r1t.
- **B6 (should):** a nil accepted generation that the transport maps. D1 reads the ledger for `acceptedByTransport ?? acceptedGeneration` and keeps the both-unknown case. Rows r2b and r2c, mutant M-D1e. r2b keeps the ledger the only failing predicate, as Codex's r11 note asked.

**Moved to B3-3d's rev 2 plan, not answered here:**
- B1: a full mailbox refuses a post; admission mail, `.joinAnswered` and `.sessionLagEnded` are obligations. Main's input: a worker's mailbox-overflow inventory and a reserved channel as its own core step.
- B2: `abandonJoining` isn't the closed-connection undo.
- B3: the ticket and the attempt have two owners.
- B4: B3-3d removes the worker that acquires and settles the transport mapping.
- The rebind interval (Codex's should on r12) and r11's note, which name rows that went with D3.
- Review's round 1 must (M7's entry rule): is a keeper step allowed to enter an idle adapter core (the in-turn sync's `.lagCommit` already does)? D3's lag-end argument and r10b depend on the answer.
- Rev 1's D3, rows r8–r12, r10b, mutants M-D3a–e, and §8a's M5–M7 and S3–S4 answers. They stand as rev 1's record.

## 8a. Codex on rev 0.1 (a56a1fcc, NOT GO), answered in rev 1

Rev 1's answers. Those about D3 (M5, M6, M7, S3, S4) went with D3 in rev 2.

None is disputed. Each premise is confirmed in P2 at 892c7d83, and M2 in P3.

- **M1:** D1 and D2 write and clear at `stop`'s `removeAll` (WST:311–312); rows r1s and M-D1c.
- **M2:** an explicit public `Bool?` witness, called through `any Transport`; P3 shows the mismatch falls back to the default; M-D1d.
- **M3:** D2's record and truth table; r5b and M-D2b.
- **M4:** the wrapper commits its hold; r7b and M-D2c.
- **M5:** the routing identity stays in-step (D3); r8 in four cases, and M-D3a.
- **M6:** D3's transitional table; nothing B3-4 changes moves an issue site.
- **M7:** the supersede's lag end becomes mail (D3, with the inventory); r10b and M-D3d. The chain is admission → `applySessionPerPlayerPolicy` (TA:2064) → `supersedeSessions` (:2485) → `endSupersededSession` (:2493) → `lagQuery` (:2506), and the kick's retirement → `endSupersededSession` (:2615).
- **S1:** r1 uses the adapter as the direct delegate. D1 says "before the first binding write".
- **S2:** `commitMapping` placement and its outstanding-token check; r7c and M-D2d.
- **S3:** r10 uses an incumbent with no keeper entry, and asserts the clear in the join step's record.
- **S4:** `bindAdmission` never writes `consumed`; M-D3e.
- **Nit:** the join end reuses `.registrationTransportAnswered`.
- **Two corrections:**
  - the sync does take adapter mail, at `applySyncLag` (§2 and r8);
  - the ledger read isn't serialized with the transport's segment (D1's invariant text).

## 9. Pull requests

One PR, full track, after Review's GO. Commits:
1. the red rows: r1, r1s, r1t, r2, r2b, r5, r5b, r7b, r7c; r2c, r3, r4, r6, r7 are green on arrival;
2. D1 (the ledger at every removal site, the explicit witness, the binds' read of the mapped generation, `lateMappingCommits`);
3. D2 (the mapping records, `commitMapping`, the wrapper's commit, the cleanup).

Mutants M-D1a–e and M-D2a–d are listed in the PR body. A mutant that may trap goes to the cloud.

## 10. Amendments with the code PR

**A1. MF6 (Codex on #1454 rev 4, Review's sequencing; Main's go): a hold is pending, not routable.** B3-3d maps before the keeper's CanJoin resolves, so a pair the transport can route while CanJoin may still deny would take player-targeted sends for a player who never joined. B3-3d's bind is in the keeper's step and can't await the transport, so the split goes in D2's record from the start:
- `MappingRecord { holds, active }`. `playerSessions`, the only index a `.player` send expands (`send`, `dispatchBatch`), holds active pairs only.
- `mapSession` takes a pending hold and writes no index entry. `commitMapping` moves the token to the active mark and inserts the pair into the index, in one segment of the transport actor.
- An undo removes the record when no hold is left and it isn't active; it never touches the index, which holds active pairs only.
- The disconnect's cleanup and `stop` drop every record of the session (`stop`: every record), pending or active, with the index.
- Before: a mapped pair was routable from `mapSession` until its bind's undo. After: only from the commit. The adapter sends by session (`sendSessionFrames`), so only a direct `send(to: .player)` on the transport sees the difference. Row `refusedBindIsNeverRoutable`: a `.player` send during the hold reaches nothing; a later frame to the session arrives alone.
- B3-3d's admission-time activation (a synchronous mark from the keeper's step) is #1454's to add.
- r5–r7c are stated against `active` and the pending hold count (`mappingRecordForTesting`), not "the mapping exists".

**A2. r1t's keeper entry.** The plan expected exactly one OnLeave from the NIO handler's disconnect after `stop`. The disconnect does reach the adapter and ends the binding. But `stop` drops the client IDs once its closes are done (WST `stop`), so that disconnect names client "disconnected", and the keeper's leave by client and session matches no entry. The same holds with no race: the control row `bindingBeforeStopControl` binds before `stop` and gets the same count. This is today's behaviour, not B3-4's. The managed host stops its transports after the lands' destroy (P4), which owns the entry. r1t pins the binding's end, `lateMappingCommits` 1, and zero leaves.

**A3. The ledger refusal's counter.** A join end refused by the ledger answers nothing, as a stale end does, but counts `endedConnectionBindsRefused`, not `staleJoinAttemptsRefused`. `LandRouterJoinTimeoutTests`' #259 row counts stale refusals, and its session B's end is now refused by the ledger: B's disconnect reached the transport before its end bound. A registration refused by the ledger counts the same counter. `lateMappingCommits` lives on the transport, where `commitMapping` answers: the plan named the adapter.

**A4. The differential row `disconnect-at-registration`.** It drove #1272's race: the transport removed A's connection, then A's end bound and flipped A, and the queued disconnect left the entry. Now A's end is refused at its bind: A is never registered or flipped, the end leaves the entry by its generation, and the disconnect finds no member. The row's steps check that. Its goldens change: no seed for A, and in the tickless cells B no longer sees A's join and leave patches, because the end's leave runs before any sync shows A. The goldens are recorded on the pinned image (`scripts/record-differential-goldens.sh`, the cloud). `DiffLeaveTurnTests` still finds the leave's pass as a `tick` turn.

**A5. E1 in `JoinEndChainTests`** pinned main's answer (success to a closed connection). Restated: the end is refused and leaves the entry, and the forwarded disconnect leaves nothing more. Exactly one OnLeave.

**A6. A dependency to keep (Codex on #1459).** The ledger's refusal on the join end reuses `joinEndUndoClosed` (TA `joinEndUndoClosed`). That function does session-keyed cleanup (held events, deferred inbound, the session's own state, the waiter, the membership) in a fenced act that runs after the bind link may have awaited the transport (Flows, the `unregisterSession`/`commitMapping` await before `followUp.undoClosed`). It compares no ticket. It is safe only because the chain still holds the session's and the land's membership lanes (`.acquires(MembershipHolds.session, MembershipHolds.land)`) across that await, and because a session ID isn't reused while its lane is held. B3-3d, which moves the bind into the keeper's in-step admission and changes the lanes, must keep that guarantee or capture a ticket before the await and check it in the cleanup's act.

## Probes

Probes: none — §10 records what the code PR's rows and mutants show; their output is in the PR body.

Probes: none — A6 cites the code at the PR's head (the fenced act and the chain's `acquires`), read in the diff; the folded rows' output is in the PR's round comment.

Probes: P4 — `Notes/plans/probes/2026-12-13-b3-4-bind-fences/P4-rev2-reads.sh`, output `P4-rev2-reads.out`, git grep at main 7ff9adb9, no build: `stop` delivers no disconnect and swallows close errors; a later `handleDisconnection` still reaches `onDisconnect`; the NIO handler enqueues its own; the managed host stops the transports after the lands' destroy and the abandoned lands' ticket end; the bind's ticket check comes first; a nil accepted generation maps the live connection (B5, B6; rev 2).

Probes: P2 — `Notes/plans/probes/2026-12-13-b3-4-bind-fences/P2-codex-premises.sh`, output `P2-codex-premises.out`, git grep at main 892c7d83, no build: Codex's premises M1, M2, M4–M7, S1, S3, S4, the `applySyncLag` correction and the existing hold (rev 1).

Probes: P3 — `Notes/plans/probes/2026-12-13-b3-4-bind-fences/P3-witness.swift`, output `P3-witness.out`, built with `swiftc` and run on the dev Mac: a non-public `Bool` method doesn't witness a `Bool?` requirement with a default, and a call through the existential gets the default (M2, Review's ask (a); rev 1).

Probes: none — rev 0.1 folds Review's GO items (an invariant, a cleanup, the API note, the B3-3d amendment); every code claim is rev 0's P1 reading at 892c7d83, including WST:548 (R2).

Probes: P1 — `Notes/plans/probes/2026-12-13-b3-4-bind-fences/P1-reads.sh`, output `P1-reads.out`, git grep at main 892c7d83, no build. It reads:
- R1: the registration's bind is an interim act, outside the model's turns;
- R2: the transport's disconnect removes the queue and the mappings, then awaits `onDisconnect`;
- R3: the mapping's `inserted` flag and the undo by generation;
- R4: one generation counter per transport;
- R5: `registerBind`'s `.connectionNotLive` only on the transport's nil;
- R6: the join end's transport link and bind;
- R7: a mail's wake is a Task;
- R8: the in-turn sync phase is actor code in the keeper's step;
- R9: the in-step admission writes the joining record, events for a joining session are held, and the admission's clears are recorded in the keeper's step;
- R10: `TransportDelegate`'s requirements;
- R11: the B3 plan's B3-4 item and B3-3d's order.

Assumptions, each checked by a red-first row:
- a destroy that the host's step 4 cut by its deadline is one of step 5's abandoned lands, so every land's tickets end before step 6 (read from NIOLandHost:893–905; rev 1's r8 assumption went with D3);
- `handleDisconnection` after `stop` reaches the adapter (r1t);
- `handleDisconnection`'s first segment ends at :554's await, so a ledger write there precedes `onDisconnect` (M-D1b).

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
