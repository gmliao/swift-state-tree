# Plan: refuse a reused SessionID where the adapter can see it (#652)

Rev 0.5, plan only (rev 0.5: Review-2's n1 on rev 0.4, the adapter records the connection's generation at connect; the maintainer's words quoted in §5; rev 0.4: the maintainer's second decision, 2026-12-14, `transport-delegate-generation`, after Review-2's F6: all three delegate methods take a `TransportConnection`; s5b true, new row s5c, C's cut and sizing; rev 0.3: the maintainer's §5 decision, 2026-12-14: option (d) as a direct API change, recorded in §5; C refuses at connect for every transport; s5, s5b, s8 and §8's C cut rewritten; rev 0.2: Review-2's n1 on rev 0.1, E's connect site is a warning like C's, s8 reworded; rev 0.1: Review-2 on rev 0, F1–F5 folded: §5 option (d), C's reach, the second ended-marker removal, the order with B3-3d and #1487, the PR cut E → G → C). Rev 0 was the first draft. Base: main at 4462551a. The source sites below were inventoried at 98b189f7, and none of the cited Transport sources changed between the two. Inputs: #652, #1040, #1159 (what is already enforced), #1499 (the rule stated in docs).

Abbreviations, all under `Sources/SwiftStateTreeTransport/`:
- **A** is `TransportAdapter.swift`;
- **R** is `LandRouter.swift`;
- **W** is `WebSocketTransport.swift`;
- **O** is `TransportAdapter+Outbound.swift`;
- **MC** is `MembershipCoordinator.swift`.

## 1. Problem and decision

A `SessionID` names one connection. When a host reuses an ID for a second connection while the first one's state is still in the adapter, the second connection inherits or overwrites that state. The overwrite can involve the client, the auth, the handshake phase, the session ticket, the lag record, or the "ended" marker. A late operation from the first connection then acts on the second one.

Decision (maintainer, 2026-12-09, on #652 and #1040): a reuse is refused explicitly wherever the adapter (or the router, or the stock WebSocket transport) can see it. A reuse that no component can see, such as an ID whose history was evicted, stays a host contract violation, as #1499 documents.

## 2. Today

### Already refused

| Point | Site | Answer |
|---|---|---|
| WebSocket: a second connection while the first socket is live | W:521–547, 576–579 | `.rejected(.sessionIDInUse)`; the incoming socket is closed; counter `connectionsRejectedSessionIDInUse` |
| WebSocket: a second connection during the first's disconnect | W:576–601 (`closingSessions`) | Same |
| WebSocket: a second connection after a server close, before its confirmation | W:576–589, 907–921 (`serverClosedSessions`) | Same |
| WebSocket: a mapping or registration with a missing queue or a mismatching generation | W:640–669 | `nil` (refused) |
| WebSocket: stamped frames or closes for an old generation | W:791–795, 825, 907, 947–964 | Dropped and counted; a generation-checked close does nothing |
| A routed join after the adapter processed the disconnect | A:3177–3180, 3634–3642; R:1171–1181, 1272–1288 | `staleJoinAttemptsRefused`, `nil`, JOIN_DENIED |
| A join over an existing member from a different known connection generation | A:3167–3176, 3087–3094 (#1159) | Stale counter, `nil`, JOIN_DENIED |
| A join while another attempt exists | A:3181–3188 | Stale counter, `nil` |
| A join as another player | A:3189–3200; `AdapterErrorMapping.swift:47` (#1469) | `JoinError.alreadyJoined` → JOIN_ALREADY_JOINED |

### Not refused

| Point | Site | State seen | Effect today |
|---|---|---|---|
| N1. Router: duplicate connect before joining | R:332–355 | Client, auth, handshake phase, connect ticket | #1159 replaces the auth, `nil` included. B overwrites A's handshake state. |
| N2. Router: duplicate connect while joining | R:346–355, 415–425, 917–938 | `.joining`, the attempt, the provisional binding | B resets the phase while A's attempt and binding are live. Only a second join *frame* is answered (JOIN_IN_PROGRESS or JOIN_ALREADY_JOINED). |
| N3. Router: duplicate connect while joined | R:340–349, 930–939, 1801–1817 | `sessionToBound`, client, generation | B replaces the client, auth and phase while A's land binding survives. |
| N4. Router: reconnect while a refusal is closing, or after removal | R:370–387, 415–425, 778–787, 1264–1270 | `refusedSessions`, or nothing (forgotten) | B can connect before A's detached adapter disconnect arrives, which then ends B's adapter state. |
| N5. Adapter: duplicate direct connect, unjoined | A:1463–1473, 1542–1579; MC:64–81 | Connected client and auth | B overwrites them; A's queued disconnect then removes B. |
| N6. Adapter: duplicate direct connect, joined | A:1463–1465; MC:64–72 | Membership, client, auth, admitted ticket | B replaces the client and auth while the membership stays A's. |
| N7. Adapter: connect during admission, flip or drain | A:2214–2258, 3658–3670 | `joinAttempts`, `joiningSessions`, waiter, deferred inbound | No connect check. A second admission has its own guards, but the connect has already replaced state. |
| N8. Adapter: connect after a disconnect | A:1496–1519, 1463–1465 | `endedSessions` | Connect doesn't consult the ended set. B is connected while still marked ended. |
| N9. Direct `performJoin` / `admitJoin` after a disconnect | A:2923–3011, 3177–3180 | Ended ID, no routed attempt number | The stale check runs only when `joinAttempt != nil`, so B joins under A's ended ID. The legacy direct join after a reconnect (A:7392–7575) behaves the same way. |
| N10. Direct `registerSession` after an end | A:1693–1725, 1814–1834, 1945–1960 | Ended ID | A new ticket is issued, and a successful registration removes the ended marker. |
| N11. Registration with a conflicting accepted generation | A:1842–1975 | The adapter's generation vs the incoming one | Partial: keeper mismatch, transport refusal and ledger checks exist, but there is no explicit "a known, different generation" refusal. |
| N12. Lag record | A:1503–1515, 4655, 4703–4715 | `syncLag[id]` | If B connects before A's cleanup, B's ACK can act on A's lag state. |
| N13. Evicted history | O:346–376 (capacity 4096) | Nothing (evicted) | Undetectable by design. Out of scope (§1). |

When B3-3d PR 1b (#1497) lands, its `routerAnswerOwed` entry is one more piece of retained state for N5–N8. The checks below cover it through the same "state this ID still holds" test.

## 3. Proposed shape: C + E + G

### C. Connect ownership (N1–N7)

- **Check sites:** the adapter's `onConnect`, before A:1465; the router's connect, before R:340.
- **What it checks:** whether the ID still has:
  - a connection;
  - a membership;
  - an admission or join attempt in progress;
  - a closing or refused record.
- **When:** before anything is replaced: client, auth, phase, ticket or generation.
- **Answer:** a warning naming the `sessionID`, the incoming client and the reason, then a close with **1008, reason `SessionID reused; use a fresh ID`**, addressed to the incoming connection (see §5 for how). The first connection's state is untouched.
- **Order:**
  - It runs before #1159's auth replacement. #1159's legitimate case, the same connection registering again without auth, never reaches `onConnect` twice, so it keeps its behavior (`JoinPlayerIdentityTests.swift:506–520`).
  - The WebSocket transport's own refusal of a held ID (`isHeld`, W:576–579: connected, closing, or server-closed and awaiting its disconnect) runs first.
- **The generation the comparison reads (rev 0.5, Review-2 n1):** today the adapter records `connectionGenerations` only at registration (A:1956) and at the join's bind (A:3552), so an unjoined A has none to compare with. C records the connection's generation at connect, from `TransportConnection`, in the same adapter segment as the connect's other state. The adapter then ignores an `onMessage` or `onDisconnect` whose generation differs from the one recorded for that session ID (s5b, s5c). Registration and the bind keep their own checks against the recorded value.
- **Reach (rev 0.1, Review F1/F2):**
  - **At the adapter**, C's reachable case is a transport that doesn't refuse a held ID itself (a custom transport); the stock WebSocket transport refuses one before the adapter's `onConnect`. Today `TransportDelegate.onConnect` (`Transport.swift:184`) carries no connection generation. Under §5's decision (rev 0.3), `onConnect` takes the connection generation as a required parameter, so C refuses at connect for every transport: a warning, and a close of the incoming connection addressed by that generation. N5's harm (B's `onMessage` and later `onDisconnect` by ID acting on A) goes, because B is never connected.
  - **At the router**, the transport is always `WebSocketTransport`, whose `isHeld` refuses N1–N3 first. Router-C is defense in depth. Its reachable paths are a server-close expiry (#110, #1485), which releases the ID while the router still holds it, and N4. Rows s1–s3 are built on the server-close-expiry path, or are labelled direct-call pins (see §7).

### E. Retained ended IDs (N8–N10, N12)

- **Check sites:**
  - the adapter's connect (with C);
  - inside the ordered admission decision, in `admitJoin`'s stale check at A:3177–3180, made independent of `joinAttempt`;
  - inside the registration lane at A:1814–1834.
- **Answers:**
  - routed and legacy join: **JOIN_DENIED, message `SessionID reused`**, then a generation-addressed 1008 when the close can be addressed;
  - direct programmatic admission: a distinct thrown error, `JoinError.sessionIDReused`;
  - registration: **`.refused(.sessionIDReused)`**, a new case, with a warning and a counter.
- **Order:** the existing outcomes keep precedence where they already refuse:
  - a ticket already invalidated answers `.ended` first;
  - a stale accepted generation answers `.connectionNotLive` first (`AdapterLateRegistrationTests.swift:267–303` keeps its expectation);
  - `.entryNamesAnotherSession` keeps its place.

  E only answers where nothing else would.
- **Ended marker:** two sites remove it today:
  - a successful registration (N10);
  - the join's bind, `endedSessions.remove(sessionID)` at A:3552 (rev 0.1, Review F3).

  Both are reached only after E's check, so a reused ID never gets that far.
- **Best effort (rev 0.1, Review F3):** E sees an ended ID only while `endedSessions` still holds it. The set is bounded (O:346–376, capacity 4096), so after eviction the reuse is N13, out of scope.
- **Same-connection refresh:** E doesn't refuse it. Every `endedSessions` insert comes with that connection's close, so an ID in the set has no live connection to refresh (Review's check 2).
- **Dependencies (rev 0.1, Review F4):**
  - E's connect check also reads B3-3d's `routerAnswerOwed` (PR 1b, #1497) as retained state, and its admission check sits next to 1c's lifecycle (`JoinAttemptEnd`). E lands after both: 1b, then 1c, then E. 1b doesn't edit `makeJoinStart`.
  - If #1487 (PR C-D1, open) lands first, it removes N9's legacy direct-join path (A:7392–7575), and E's admission check covers only `admitJoin`.

### G. Conflicting registration generation (N11)

- **Check site:** the registration lane, A:1842–1866 and 1903–1916.
- **What it checks:** the accepted generation against the adapter's existing generation for the ID.
- **Answer:** a known, different generation is refused with **`.refused(.sessionIDReused)`**. The ticket is not renewed, the player is not changed and the replacement is not mapped.
- **Order:** after `.connectionNotLive`, the transport's own stale-generation refusal. A demonstrably stale generation keeps today's answer.

### What isn't refused

These stay as they are:
- **Re-registration on the same connection** after a keeper-only leave, a membership-ticket refresh, a same-player rejoin, or a same-session keeper rejoin. The tests that pin these are:
  - `IntakeAdmittedMembershipTests.swift:398–442, 549–586, 646–679, 773–792`;
  - `JoinAsAnotherPlayerRefusalTests.swift:41–77`;
  - `SupersedeCloseOrderTests.swift:409–426`.
- **A blanket "this ID has a ticket / player / registration" check is rejected,** because it would break those paths.

## 4. Rejected: H, a router- or transport-wide ID history

H would remember retired IDs in the router or the WebSocket transport and refuse any later reuse, including after eviction. It is rejected for two reasons.

1. **It goes past the decision's scope.** The decision covers reuse that the adapter can see; an ID nobody retains is the host's contract (#1499).
2. **It breaks the probes that deliberately reuse an ID after its history is gone.** These exist to pin stale-answer and stale-generation behavior: at least 20 more test functions, beyond C/E/G's fallout. Among them:
   - `LandRouterJoinAttemptTests.swift:516–552, 646–785`;
   - `JoinPendingInboundTests.swift:564–850`;
   - `TakeoverRetiresOldSessionTests.swift:988–1044`;
   - `JoinPlayerIdentityTests.swift:639–680, 722–752`;
   - the WebSocket-only replacement tests (`WebSocketTransportSessionIDTests.swift:99–128, 261–275`, `TransportSessionCloseTests.swift:145–172`, `HandshakeFrameLimitTests.swift:385–825`, `SupersedeCloseOrderTests.swift:555–579`, `SyncLagCloseDecidedLogTests.swift:169–184`, `TransportAdapterOutboundWriterTests.swift:202–249`, `DifferentialHarnessHooksTests.swift:149–165`).

   These all stay green under C, E and G.

## 5. Decision: how a refusal reaches a custom transport

`LandKeeperTransport` / the transport delegate's `onConnect` returns `Void`, and the adapter's disconnect acts by session ID alone. A refusal that only logs and returns can't stop a custom transport from delivering the refused connection's frames. A close by ID would also hit the first connection.

| Option | What changes | Cost |
|---|---|---|
| (a) `onConnect` returns a result (accepted / refused with a reason) | Public API change: every custom transport must handle the refusal and close its own connection | A source break for external transports; the clearest contract |
| (b) The refusal goes through a connection-addressed close | The adapter asks the transport to close the *incoming* connection by its generation, via the existing generation-addressed close (`O:122–145`, W:907) | Only for transports that supply a generation; a transport without one gets a log only |
| (c) Stock transports only; custom transports documented | WebSocketTransport and the router enforce it; the docs (#1499) say a custom transport must not reuse an ID | No API change; custom transports stay unprotected |
| (d) An additive delegate entry (rev 0.1, Review F1) | A new `onConnect(sessionID:clientID:authInfo:connectionGeneration:)` (or one returning an accept/refuse decision), with a protocol-extension default forwarding to today's method | No source break: an existing custom transport keeps compiling and is log-only. A transport that adopts the new entry gets the refusal, and with a generation it can be closed with (b)'s connection-addressed close |

(b) alone can't address the incoming connection at connect (Review F1). `onConnect` carries no generation, so for a custom transport, which is the only adapter-level case C reaches, there is nothing to close with. (b) works only once the connection has a generation, which (d) supplies.

**Decision (maintainer, 2026-12-14, on #1509; war-room item `sessionid-reuse-onconnect`): (d), as a direct API change.** The maintainer's words: "如果d比較好那直接改api就好了吧反正沒人用" ("if (d) is better, just change the API; nobody uses it anyway"). So there is no additive entry and no default forwarding.

- `onConnect` gains the connection generation as a **required** parameter on the `TransportDelegate` protocol (`Transport.swift:184`), `TransportAdapter` (`TransportAdapter+Membership.swift:6`), `LandRouter` (R:332) and `TransportAdapterBenchmarkHandle` (`TransportAdapterBenchmarkHandle.swift:64`).
- Every in-repo caller and conformer changes in the same PR (C's), including:
  - the EncodingBenchmark calls and the conformer at `Examples/GameDemo/Sources/EncodingBenchmark/RouterJoin.swift:124`;
  - the Demo test;
  - the test conformers (17 in `Tests/`).

  At main, `onConnect(sessionID` appears in 110 files (281 sites, declarations included). The PR body states the source break. (Rev 0.4: with the second decision below, `onDisconnect(sessionID` adds 71 files and 131 sites, and `onMessage(` adds up to 76 files and 210 sites. That last grep also counts unrelated `onMessage(` names, so it is an upper bound.)
- With the generation at connect, **C refuses at connect for every transport**, not as a warning only. It closes the incoming connection with (b)'s connection-addressed close (generation-addressed, O:122–145, W:907).
- (c)'s doc line stays: a transport must not reuse a session ID, and the refusal is the backstop.

**Second decision (maintainer, 2026-12-14, war-room item `transport-delegate-generation`, after Review-2's F6 on rev 0.3; the maintainer's word: "可以", "fine").** With the generation on `onConnect` only, a custom transport's `onDisconnect` for a refused B would still end A by ID: `TransportDelegate.onDisconnect(sessionID:clientID:)` (`Transport.swift:187`) carries no generation, and the adapter's public `onDisconnect` forwards `nil` and acts by ID (`TransportAdapter+Membership.swift:10–16`). `onMessage` had the same gap in the window before B's close lands. So:

- a public value type, `TransportConnection: Hashable, Sendable { sessionID: SessionID; generation: UInt64 }`;
- all three `TransportDelegate` methods take it in place of the bare `sessionID`:
  - `onConnect(connection:clientID:authInfo:)`;
  - `onDisconnect(connection:clientID:)`;
  - `onMessage(_:from connection:)`, and the frame-kind variant `onMessage(_:kind:from connection:)` (`Transport.swift:196, 203`);
- the change applies on `TransportAdapter`, `LandRouter` and `TransportAdapterBenchmarkHandle` alike;
- the internal `onDisconnect(…, generation:)` (#911, `TransportAdapter+Membership.swift:17`) becomes the public path;
- it is the same PR C, a direct source break, with every in-repo conformer and caller changing in it. This replaces the first decision's `onConnect`-only parameter.
- (a) is not taken.

## 6. Test fallout

These counts are static predictions from the inventory: tests whose current expectation becomes incompatible.

| Check | Functions | Cases |
|---|---|---|
| E, root package | 15 | 27 |
| E, Demo and GameDemo `SyncTablesFrameIdentityTests` (`SessionID(fixed: "s-\(name)")` rebuilt per join) | 7 | 30 default / 120 full |
| C | 4 definite, plus 2 that depend on how the refusal is delivered | 5, plus 4 |
| G | 1 definite, plus 1–3 that depend on check order | 1, plus up to 3 |
| **Total** | **about 27** | **about 63 default, 153 full** |

How each class moves:
- **E, ordinary reconnect rows** move to fresh deterministic IDs (`s1`, then `s1b`). These are in `TransportAdapterConcurrencyTests.swift:235–301, 417–486`, `TransportAdapterStateTransitionTests.swift:205–278`, `TransportAdapterStateManagementTests.swift:266–337`, `TransportAdapterErrorHandlingTests.swift:186–265`, `TransportAdapterJWTErrorHandlingTests.swift:73–133`, `TransportAdapterOutboundWriterTests.swift:252–284`, `SyncStreamProducerTests.swift:123, 268–278`, `PerPlayerSyncTablesScenarioTests.swift:221–372`, `SupersedeCloseOrderTests.swift:89–98, 606–633` and `TakeoverRetiresOldSessionTests.swift:1407–1472`. The player ID stays, so the rows still test a player's rejoin.
- **E, the examples' fixed-ID matrices**: the fixture derives the session ID from the player name plus a join counter. The frame-identity comparison compares runs, not IDs, so it is unaffected.
- **E, the ActionJob rows** (`TransportAdapterActionJobTests.swift:156–166, 283–317, 347–364`). Their old answer, held across a same-ID reconnect, is what tests the action-response ticket guard (#652 notes that a fresh ID loses this coverage). They keep it by holding the old answer across a reconnect that the adapter still accepts: the same ID after its history is evicted (`setEndedSessionCapacityForTesting`). That still proves the ticket, not the ID, decides. A twin row with a fresh ID pins the ordinary path.
- **E, `TransportAdapterJoinFlipTests.swift:305–318, 545–594`**: an old flip timeout against a newer admission. Moves to the eviction form for the same reason.
- **C, the auth-replacement rows** (`JoinPlayerIdentityTests.swift:475–501, 529–541, 760–774`): become refusal assertions (1008, the first connection's auth and player unchanged).
- **C, conditional rows** (`SupersedeCloseOrderTests.swift:373–405`, `IntakeAdmittedMembershipTests.swift:228–235, 715–733`): their second `onConnect` on a live ID becomes a re-registration, or the row asserts the refusal.
- **G** (`TransportAdapterRegisterSessionTests.swift:416–442`, generation 5 then 6 on one ticket): becomes a refusal assertion. The rows at `:445–483, 665–693, 850–878` are checked against the final check order.

## 7. Rows and mutants

One red row per not-refused case. Each is red at main and green with its check, and is forced by order (a hold or a held disconnect), never by timing.

| Row | Case | Expect |
|---|---|---|
| s1 | N1: router duplicate connect before joining, reached through a server-close expiry (#110, #1485) that frees the ID in `WebSocketTransport` while the router still holds it; otherwise labelled a direct-call pin | 1008 to B; A's auth and phase unchanged |
| s2 | N2: as s1, while A is joining (A held at the keeper) | 1008 to B; A's attempt completes for A |
| s3 | N3: as s1, while A is joined | 1008 to B; A's binding, client and auth unchanged |
| s4 | N4: B connects at the router after A's removal, A's adapter disconnect held | B is refused at the adapter (E) until A's disconnect lands; nothing of B's is ended by A's disconnect |
| s5 | N5: adapter duplicate direct connect, unjoined, A's disconnect queued | B refused at connect (warning, then a close addressed to B's generation); A's disconnect removes only A |
| s5b | N5: B's later `onDisconnect` (rev 0.1, Review F1; rev 0.4) | B's disconnect arrives as `onDisconnect(connection: B, …)`, at B's generation; B was never connected, so it is a no-op for A (A's membership, ticket and client stay) |
| s5c | N5: B's `onMessage` in the window between C's refusal and B's close landing (rev 0.4) | `onMessage(_:from: B)` carries B's generation, which isn't A's; it is dropped, and nothing reaches A's session or the keeper as A |
| s6 | N6: adapter duplicate direct connect, joined | B refused; membership, client and auth stay A's |
| s7 | N7: connect during A's held admission | B refused; A's admission completes |
| s8 | N8: connect after A's disconnect, ID still in `endedSessions` | Refused at connect (rev 0.3: `onConnect` carries the generation, so the incoming connection is closed by it); the ended marker stays. Before C lands, E's own PR pins the refusal at B's admission and registration (s9, s10), and the connect only warns |
| s9 | N9: direct `admitJoin` / `performJoin` under an ended ID, no routed attempt | `JoinError.sessionIDReused` |
| s10 | N10: `registerSession` under an ended ID | `.refused(.sessionIDReused)`; the ended marker stays; no ticket issued |
| s11 | N11: registration with a known, different generation | `.refused(.sessionIDReused)`; ticket, player and mapping unchanged |
| s12 | N12: B's ACK before A's cleanup | B refused at connect; A's lag record is acted on only by A's own ACKs |
| s13 | Same-connection re-registration and refresh (§3) | Still accepted (pins that C/E/G don't over-refuse) |
| s14 | Eviction: the same ID after its history is evicted | Accepted (pins the scope; guards against H creeping in) |

Mutants (each must turn a named row red):

| Mutant | Rows |
|---|---|
| M-C1: drop C's check at the adapter's `onConnect` | s5–s7 |
| M-C2: drop C's check at the router's connect | s1–s3 |
| M-C3: run C *after* the auth replacement | s1, s5 (A's auth changed) |
| M-E1: keep the admission's stale check conditional on `joinAttempt` | s9 |
| M-E2: let a successful registration clear the ended marker before the check | s10 |
| M-E2b: let the join's bind (A:3552) clear the ended marker before the check (rev 0.1, Review F3) | s9 (its in-turn twin, routed through `admitJoin` and the bind) |
| M-E3: E answers before `.connectionNotLive` | `AdapterLateRegistrationTests.swift:267–303` |
| M-G1: compare generations only when both are non-nil and equal | s11 |
| M-S1: a blanket "the ID has a ticket" refusal | s13 |

## 8. Pull requests

Three small PRs, in this order (rev 0.1, Review F5: E first, since it needs no §5 answer and carries most of the fallout). Each carries its rows, its mutants (run by hand, recorded in the PR body) and its test migrations.

1. **E, retained ended IDs**, after B3-3d 1b (#1497) and 1c, since it reads `routerAnswerOwed` and sits next to 1c's lifecycle. It covers connect, admission and registration, with `JoinError.sessionIDReused` and `.refused(.sessionIDReused)`. Rows s8–s10, s12 and s14; mutants M-E1–M-E3 and M-E2b. Migrations: the root package's reconnect rows, the examples' fixed-ID fixtures, and the ActionJob and JoinFlip eviction forms.
2. **G, conflicting registration generation**: the registration lane; row s11; mutant M-G1; G's fallout.
3. **C, connect ownership, with the `TransportConnection` API change** (§5's two decisions, 2026-12-14). It adds the public `TransportConnection` (`sessionID` plus `generation`). It changes `TransportDelegate`'s `onConnect(connection:clientID:authInfo:)`, `onDisconnect(connection:clientID:)`, `onMessage(_:from connection:)` and the frame-kind `onMessage`, on `TransportAdapter`, `LandRouter` and `TransportAdapterBenchmarkHandle` too. It updates every in-repo caller and conformer: the Examples EncodingBenchmark calls and `RouterJoin.swift`'s conformer, the Demo test, and the test conformers. At main that is about 110 files for `onConnect`, 71 for `onDisconnect` and up to 76 for `onMessage`, overlapping, so it is a large mechanical diff. The source break is stated in the body. C itself refuses at the adapter's and the router's connect, with a close addressed to the incoming connection's generation. Rows s1–s7, s5b, s5c and s13; the connect half of s8; mutants M-C1–M-C3 and M-S1; C's fallout. A mechanical-first commit (the API change, all callers, no behaviour change) followed by the refusal commit keeps the review readable.

## Probes

Probes: none — a decision record built from a source inventory at 98b189f7 (unchanged at 4462551a for the cited Transport files). Rev 0.1–0.4 add no behavioral claim beyond Review-2's cited lines and the maintainer's decision (`Transport.swift:184`, R:39 and 350, W:576–579, A:3552). The design choices rest on cited lines, and the behavior of each not-refused case is the acceptance row listed for it in §7, which the PR carrying that check adds.

Probes: none — rev 0.5 records the maintainer's words and states where C records the generation (A:1956 and A:3552 cited from source); no new behavioral claim.
