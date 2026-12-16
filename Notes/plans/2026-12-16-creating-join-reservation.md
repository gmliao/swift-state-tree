# Hold a land for its creating join (#1638)

Status — open, rev 0.2. The [maintainer chose retry](https://github.com/gmliao/swift-state-tree/issues/1638) on 2026-12-16. D2 is moot. The implementation covers the publication warning and client guidance. Source lines refer to [main after #1636](https://github.com/gmliao/swift-state-tree/tree/7151a83e6b8acfa49c86a5489c71c9eab02e081e). Keeper files are under `Sources/SwiftStateTree/Runtime/` and transport files under `Sources/SwiftStateTreeTransport/`.

## Problem and scope

A request can create a room and then lose it to its own empty timer before the keeper sees a join. [#1306 decision (c)](https://github.com/gmliao/swift-state-tree/issues/1306#issuecomment-7768748790) accepts a retryable denial here. [#1638](https://github.com/gmliao/swift-state-tree/issues/1638) asks whether the first join merits extra protection. Any protection must expire because [unattended and refused rooms previously leaked](https://github.com/gmliao/swift-state-tree/issues/1306#issuecomment-7767777935). It must leave capacity, admission, shutdown, join deadlines, answer ownership and the wire and replay formats unchanged.

## Maintainer decision

### D1 — Who is protected, and how promptly must cancellation take effect?

**Decided 2026-12-16: option 4.** Keep the retry contract. The creating join gets no special hold. A client that receives `JOIN_DENIED` with “Land is shutting down, retry the join” can start a fresh attempt after that response. Other denials have their own handling.

1. **Track the winning request.** A nonce identifies the request whose creation closure runs. Only its intake, a reachable exit or expiry releases its hold. A follower can join and leave without exposing the stalled creator. This precision requires carrying identity through both router paths, the manager, adapter and keeper port. Even this option needs a cap because a disconnected request can remain suspended before it receives the keeper.
2. **Track every waiter.** Give each waiter a separate grant and order cancellation against publication. This supports prompt disconnect cleanup but requires session generations, a router turn design, a manager handoff for late waiters and an acknowledged keeper grant. A drain before grant still wins. Existing rooms would need a policy against indefinite renewal by traffic.
3. **Use an identity-free creation lease.** Each live timed keeper gets one lease at construction. It ends at the first join intake or the cap, whichever comes first. A follower can take over protection because its attempt blocks collection and a refusal restores X. Once that delay runs out, a still-stalled creator can lose the room. An abandoned creation waits for the cap even on a known exit, the same worst case option 1 accepts for unreachable exits. This version also delays collection of non-router creations because it has no creation-source flag. It needs no nonce, manager, router, adapter or port changes and no `.creatorEnded` input. It cannot use a shorter request budget that the keeper never receives.
4. **Keep the retry contract.** Document when a client can retry a fresh request and fix the warning independently. This preserves the existing collection deadline for every unattended room.

**Value against cost.** The window matters when publication and the remaining router hop, including authentication and admission, stall for at least X after initialization while the room stays idle. With X in seconds to minutes in production, a short configured delay or a long admission backlog makes this plausible. When X exceeds the remaining join budget, the request would already time out. The default budget is 12 seconds (JoinTimeout.swift:14–17,35–40). P1 demonstrates a retryable `JOIN_DENIED` at 1 ms and gives no frequency estimate. There is no evidence of costly retries within budget. Option 3 is the smallest intervention for those deployments because it needs keeper timer and handoff tests only, at the cost of retaining unrelated empty rooms. Option 1 adds about ten files across two changes plus identity and exit tests for faster cleanup and creator-specific coverage. Option 2 adds cancellation races and grant ordering for a broader guarantee than this incident requires.

### D2 — How much time remains on abandonment?

**Moot.** Option 4 introduces no hold to abandon, so the first delay still runs from initialization completion.

## Timeline of the window

This is one possible ordering. Eager initialization can also finish after publication. “Today” includes option 4. Each proposed hold below lasts only while eligible and unexpired.

1. **Request.** LandRouter.swift:1021–1039 starts the budget and lookup. No room exists yet under any option. Options 1 and 2 would capture request identity here.
2. **Lookup.** LandRouter.swift:1380–1436 calls `getOrCreateLand` for either ID path. No option protects a new room yet. Only option 2 would seek a grant on an existing room.
3. **Creation.** LandManager.swift:398–418,481–488,611 selects one builder. The shared task prevents duplicate construction but gives no timer protection today. The builder would seed the winner in 1, initial waiter grants in 2 or an unconditional timed lease in 3.
4. **Initialization.** LandKeeper.swift:1176–1193 and KeeperMachine.swift:990–1001 start the flow eagerly. Today X has yet to start. Options 1–3 would install their respective protection before the flow can complete.
5. **Timer arm.** LandKeeper.swift:7468–7472 and KeeperMachine.swift:3018–3040 stage and arm X. Today an idle fire drains the room. In 1 the winner blocks it, in 2 any grant blocks it and in 3 the lease blocks it.
6. **Publication.** LandManager.swift:488–509 rejects a draining keeper. Today there is no hold. Options 1–3 retain the winner, grants or lease respectively because P2 shows publication can follow a drain.
7. **Router return.** LandRouter.swift:1073–1112 checks the attempt and features after `.afterLand`. P1 found no protection today. Option 1 keeps the winner until reachable cleanup, 2 keeps each uncancelled grant and 3 keeps the lease even on disconnect.
8. **Authentication and admission.** LandRouter.swift:1119–1140,1174–1200 and TransportAdapter.swift:3685–3709 prepare the session and join handle. Neither creates a keeper attempt today. The winner in 1, remaining grants in 2 and lease in 3 still protect the room.
9. **Intake.** KeeperMachine.swift:3914–3926 and KeeperJoinFlow.swift:424–448 register the row and apply intake. Today the attempt protects the room. Options 1 and 2 release only the matching hold and 3 releases on any first intake. Immediate refusal leaves a row for pruning (KeeperMachine.swift:1486–1495).

## Alternatives considered

* I favor documented retry (4) because the reproduced stall uses an unusually short X and we lack evidence of material production impact.
* I would choose the keeper lease (3) for frequent first-intake losses. Restricting it to router-created rooms would require passing origin through creation, so that variant loses the main simplicity advantage.
* I would reserve winner tracking (1) for a requirement to protect the creator through follower churn or release promptly on known exits. A session ID alone can be reused during suspension.
* I would defer per-waiter grants (2) until prompt cancellation is required because a router dictionary alone cannot order disconnect against keeper publication.
* I ruled out starting protection at publication or on lookup return because P2 observes the actual drain before publication. Reusing rejoin reservations would debit capacity (KeeperJoinFlow.swift:575–591), although no seat was promised.

The [room lifecycle](https://docs.colyseus.io/room) and [matchmaking](https://docs.colyseus.io/matchmaker) examples informed the bounded hold. The [authoritative match lifecycle](https://heroiclabs.com/docs/nakama/concepts/multiplayer/authoritative/) also separates an attempt from arrival. The local [capacity analysis](../solutions/2026-11-25-capacity-check-before-an-await-needs-one-reservation-per-attempt.md) explains why borrowing a seat would change admission. The [phase ordering](../solutions/2026-11-25-phase-owned-by-one-actor-lags-another-actors-event.md) and [late binding](../solutions/2026-11-11-a-per-instance-close-misses-a-bind-after-its-snapshot.md) cases explain why the keeper must own the handoff.

## Rejected designs for options 1 and 3

### Ownership and release

Keep the lease as optional plain data beside the membership state so it cannot count as a player or occupy a seat. Capture an absolute deadline at construction for option 3 or at request start for option 1. Pass it into the first `.initialize` step. Use a separate one-shot key because insertion can cancel the ordinary timer while another request still has protection. Timer work belongs to the host after the final failure check, consistent with [handler principles](../design/handler-principles.md). No link waits between validation and application or calls a port.

Only option 1 needs a unique opaque nonce bound to the session and router attempt. Carry it through both lookups and admission (TransportAdapter.swift:3700–3709, AdapterKeeperPort.swift:65, KeeperOwner.swift:180–189). Preserve the stale-attempt check (KeeperJoinFlow.swift:402–407). A package overload would capture the seed inside the winning creation closure and return a caller-local winner flag from the same synchronous flight check. Keep the shared result free of identity so [followers](../solutions/2026-12-09-a-fast-path-in-front-of-a-single-flight-skips-its-rules.md) cannot release the winner. Public callers pass no seed.

For option 1, wrap the remaining router work in an async helper. On return or throw, the winner submits cleanup to the captured keeper after the existing answer decision. A stale continuation may release only its own ticket because a session or land ID can be reused. A parked lookup, lost send or suspended error delivery relies on expiry. Preserve the [single terminal answer](../solutions/2026-11-27-a-new-terminal-answer-goes-through-every-path-that-can-answer.md) by keeping cleanup outside the synchronous session check and its effects. Option 3 has no router cleanup. Option 2 needs a separate design before implementation.

### Turn accounting

The table covers options 1 and 3 under a hypothetical fresh-delay policy. Option 4 adds no keeper steps.

| State change | Synchronous owner step | Driving input and source |
|---|---|---|
| Install once unless the deadline has passed, then start expiry. | The keeper installs before the initialization flow can finish. | `.initialize` enters at KeeperMachine.swift:990–1001. |
| Arm X independently of expiry. | Initialization completion stages the arm and the host applies it. | `.initialize` or the completing `.flowStep` reaches LandKeeper.swift:7468–7472 and KeeperMachine.swift:3018–3040. |
| Consume a protected fire and remember it when empty. | The timer step checks the hold alongside attempts and leaves. | `.destroyTimerFired` runs at KeeperMachine.swift:852–881. The rearm predicate is at LandKeeper.swift:5202–5210. |
| End the expiry key on matching intake in 1 or first intake in 3. | The join step clears after flow begin and before the intake signal so there is no unprotected interval. | `.join` reaches KeeperMachine.swift:919–924,3914–3926 and KeeperJoinFlow.swift:424–448. |
| Finish refusal, cancellation or insertion. | End-of-step pruning rearms only if the room remains idle. | `.join`, `.flowStep` or `.joinCallerCancelled` reaches KeeperMachine.swift:1486–1495. |
| Clear once and conditionally stage X. | A keeper control step validates the live key and, in 1, the identity. | Add `.creatorExpired` and, only in 1, `.creatorEnded(identity)` following KeeperMachine.swift:309–314,763,3018–3040. |
| Drop the hold and key even on failed commit. | Teardown suppresses rearm because failure and stop outrank protection. | Failure mail, `.shutdown` or `.drainStart` reaches LandKeeper.swift:5604,6939 and KeeperMachine.swift:1128–1151,1695–1752,3251–3267. |

### Deadlines and replay

At equality expiry wins. If an ordinary fire sees an overdue lease before the expiry input, expire it first and consume the old fire so it cannot drain against the new deadline. A late intake follows ordinary admission. Before initialization completes, expiry only clears protection. After initialization, restart X once if idle even if no fire was ignored. When occupied, leave owns the next arm. When a leave or attempt blocks collection, preserve the pending rearm until the last blocker ends (LandKeeper.swift:5202–5231,6657). Ignore stale key generations. Expiry requires a functioning keeper executor.

Handoff itself never rearms. Even immediate refusal has a registered flow row, so pruning handles it. Under option 1 a follower's insertion cancels only the ordinary timer and its eventual leave still respects the creator. Keep all control inputs out of recorded gameplay, because replay consumes committed outcomes. Avoid [retaining the keeper through callback links](../solutions/2026-11-09-a-destroyed-land-kept-alive-by-its-own-links.md). Exclude [reevaluation](../solutions/2026-11-25-a-reevaluation-keeper-drain-runs-destroy-handlers.md) and untimed lands from installation and cleanup to avoid new lifecycle effects.

## Work items

1. Independently correct the guard at LandManager.swift:488–504. It checks any drain but claims initialization failed. Read the same keeper's `destructionCause` (LandKeeper.swift:423,3928–3939), include its value and land ID in the warning, and use neutral wording if absent. Keep the existing rejection and cleanup. Add T11.
2. In both languages, update the FAQ and land DSL to explain the first delay, the exact retryable denial (AdapterErrorMapping.swift:49), and how to start a fresh request after the first ends. Distinguish server-caused refusals from client errors (LandRouter.swift:147,1050–1058).

## Pull requests

One implementation pull request carries both work items and T11–T12. The warning and guidance explain the same race without changing the timer or the join protocol.

## Tests

T12 turns P1 and P2 into client regression tests. T1–T10 tested proposed holds and are out of scope under option 4.

| Row | What it pins | Mutant it kills |
|---|---|---|
| T11 | Capture the publication warning for P2 and a failed initialization. Require emptyTimeout and initializationFailed respectively with the correct ID, rejection in both and no warning for the control. | Hard-code either cause or log every publication. |
| T12 | In separate runs, hold the creating join at `.publish` and `.afterLand` until the 1 ms empty timer drains the room. Require exactly one client frame, `JOIN_DENIED` with “Land is shutting down, retry the join”. Send a fresh join for the same room on that connection and verify admission on a different keeper. | Map the refusal to a non-retryable error, send an extra frame or reuse the drained keeper. |

## Probes

`Notes/plans/probes/2026-12-16-creating-join-reservation/P1-after-land.md` — [P1 source](probes/2026-12-16-creating-join-reservation/P1-after-land.md) and [output](probes/2026-12-16-creating-join-reservation/P1-after-land.out) record the earlier run at d95f6ede6. With the router held after lookup, both keeper counts were zero. The lifecycle event reported emptyTimeout before release and the creator received JOIN_DENIED.

`Notes/plans/probes/2026-12-16-creating-join-reservation/P2-before-publication.md` — [P2 source](probes/2026-12-16-creating-join-reservation/P2-before-publication.md) and [output](probes/2026-12-16-creating-join-reservation/P2-before-publication.out) compare a 1 ms timer with no timer at 738365467. While publication was held, the timed keeper reported emptyTimeout and the control reported no cause. Only the control published and reached the router gate. Protection added at publication would miss that drain. The earlier ungated warning alone established no cause. Neither probe tests a proposed fix.

Probes: none — T12 specifies regression coverage for the existing P1 and P2 observations and the documented retry.
