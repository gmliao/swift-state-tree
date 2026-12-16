# Hold a land for its creating join (#1638)

Status — open, rev 0. D1 and D2 await maintainer decisions. Plan only.

## Problem

A router request can cause the creation of the very land that times out under it. Initialization arms the first empty delay. Publication, lookup return, authentication and adapter admission can still separate it from keeper intake. At the router's `.afterLand` hold the keeper has no player or attempt to defend against the first firing. P1 exercises the 1 ms case. #1306 decision (c) accepts a retryable denial in #1636.

## Goals and non-goals

Protect the creating request across that gap with a finite lifetime. Preserve collection of unattended lands, the join budget, normal shutdown and the single terminal answer. No capacity promise, priority over other players, admission bypass, new wire field, public API or replay format. No change to lands without an empty timer.

## Decisions for the maintainer

**D1 — Who is protected, and how promptly must cancellation take effect?**

1. **Recommended.** Protect only the router request whose closure wins creation. Pass an immutable ticket into the keeper. Release at intake or on a reachable exit, with bounded expiry even if no exit arrives. Existing empty instances (including after a leave), followers of a shared creation and joins behind a non-router creation retain the retryable window. A follower may benefit incidentally while the winner holds the land. A disconnect while lookup or the router continuation is suspended can leave protection until expiry.
2. Guarantee immediate cancellation across publication and separate protection for every waiter. This needs a separate router core design (compare [#546](https://github.com/gmliao/swift-state-tree/issues/546) for the adapter), session generation and attempt ownership, ordering of cancellation against publication, a manager handoff for late waiters, and an acknowledged keeper grant before promising protection on existing rooms. A drain that wins before grant still wins. Decide separately whether traffic may keep extending an existing empty land.

Both actors lack a router-side turn core. Option 1 limits the new state to the owner already deciding disposal. Escalate if immediate disconnect cleanup is required. A post-lookup actor dictionary would itself need ordering against disconnect and replacement.

**D2 — What does the first delay mean on abandonment?** (pending D1)

Both alternatives keep the initialization arm. Propose a lease ending at the earlier of the original join deadline and request start + **12 s**, including a hard 12 s cap when the join budget is disabled. The number borrows the default in `JoinTimeout.swift:14,36–39`. It is a proposed independent maximum. It neither changes a configured budget nor manufactures a join timeout.

1. **Recommended.** Document a creator exception to the first grace period. Give a still-empty room a fresh full X from abandonment or expiry, like a refused join. This can retain a room longer than X, even when the original timer never fired. It avoids a special immediate drain path and gives another join the usual grace.
2. Preserve elapsed time. Keep the latest applicable empty deadline through an ignored fire, including a later leave's reset. On abandonment, retain the remaining time or drain in that step if overdue and idle. Carry overdue status across other blockers and respect #1306's reset on actual refusal. Costs an extra deadline and precedence rules.

## Sources read

All code references below are **read, not run** unless identified as P1 or P2. Line numbers use [#1636 head](https://github.com/gmliao/swift-state-tree/tree/d95f6ede6cc59a84f8c4308982414f01ba5fe020). File names resolve under `Sources/SwiftStateTree/Runtime/` for keeper files and `Sources/SwiftStateTreeTransport/` for transport files.

| Source | Finding | Consequence |
|---|---|---|
| [#1638](https://github.com/gmliao/swift-state-tree/issues/1638), [#1306 and decisions](https://github.com/gmliao/swift-state-tree/issues/1306#issuecomment-7767777935), [decision (c)](https://github.com/gmliao/swift-state-tree/issues/1306#issuecomment-7768748790) | Never-joined and refused rooms leaked. The router gap was deferred. | Bound every hold and retain retry semantics outside its scope. |
| [#1636 diff](https://github.com/gmliao/swift-state-tree/pull/1636/files), LandKeeper.swift:5197–5235,7465–7469, KeeperMachine.swift:1486–1495 | Initialization stages an arm. The former rearmDestroyAfterIgnoredFiring becomes rearmDestroyIfIdle, also reached by pruning refused rows. | Cover both the first arm and rearm. Update both languages with D2. |
| KeeperMembership.swift:65–72,90–107,162–164, KeeperJoinFlow.swift:424–445,572–588,620 | Intake reserves a returning player's place for a leave or takeover. Insert releases it, attempt end also releases it, teardown clears places. Capacity counts them. | Keep creation separate. |
| LandRouter.swift:1021–1039,1073–1084,1187–1198,1378–1434, LandManager.swift:392–418,490–496,611, TransportAdapter.swift:3559–3583 | Two create paths share a flight. The adapter constructs the keeper handle later. | Seed only the actual builder. |
| CLAUDE.md:86–92, Notes/design/handler-principles.md:25–35,87–105 | Ticketed inputs, adjacent validate/apply, effects in the host's committed step. | No asynchronous reservation check inside a join link. |
| Notes/solutions/ [capacity](../solutions/2026-11-25-capacity-check-before-an-await-needs-one-reservation-per-attempt.md), [flight](../solutions/2026-12-09-a-fast-path-in-front-of-a-single-flight-skips-its-rules.md), [close](../solutions/2026-11-11-a-per-instance-close-misses-a-bind-after-its-snapshot.md) | Duplicate attempts, draining instances and late binds defeat key-only checks. | Match the exact attempt and instance. Preserve the manager's flight. |
| [Router phase](../solutions/2026-11-25-phase-owned-by-one-actor-lags-another-actors-event.md), [terminal answers](../solutions/2026-11-27-a-new-terminal-answer-goes-through-every-path-that-can-answer.md), [lifetime](../solutions/2026-11-09-a-destroyed-land-kept-alive-by-its-own-links.md), [replay drain](../solutions/2026-11-25-a-reevaluation-keeper-drain-runs-destroy-handlers.md) | Observers lag, answers race, retained links keep instances alive, replay destruction can run handlers. | No callback cycle or extra reply. Exclude replay. |
| [Colyseus rooms](https://docs.colyseus.io/room), [matchmaker](https://docs.colyseus.io/matchmaker), [Room implementation](https://github.com/colyseus/colyseus/blob/master/packages/core/src/Room.ts#L2273-L2358) | onCreate initializes a room. reserveSeatFor bridges matchmaking to connection. Seat reservation time (seatReservationTimeout, formerly setSeatReservationTime, default 15 seconds) bounds unclaimed seats. autoDispose checks outstanding reservations and leaves. | Borrow bounded disposal protection only. |
| [Nakama authoritative matches](https://heroiclabs.com/docs/nakama/concepts/multiplayer/authoritative/) | Match Join Attempt and Match Join are separate callbacks. | Keep admission distinct from arrival. |

## Design (pending D1, fresh delay pending D2)

### Ownership and creation (a, b, e — pending D1)

At request start (LandRouter.swift:1021–1039) mint a unique opaque nonce, e.g. UUID bytes as two plain UInt64s, in a local immutable value. Bind it to session and router attempt. Counters can repeat across routers. Keep the nonce off the wire and out of metadata. Carry the same local identity through both lookups and admission. Preserve the existing routerAttempt ordering check (KeeperJoinFlow.swift:402–407). Pass identity alongside it through the package path (TransportAdapter.swift:3343–3353,3574–3583, AdapterKeeperPort.swift:65, KeeperOwner.swift:180–189), never by looking up the session again after suspension.

LandManager.swift:392–418,481–509,611 takes an optional seed via a package overload delegating to a common implementation with the public method passing nil. Capture it only in the winning creation closure. The existing-land return, no-create wait and flight followers never install, replace or extend a seed. Never return the winner's nonce in the shared container. In the same synchronous segment as the flight lookup, derive a per-call Boolean from the existing joinsFlight check. Return that local alongside the awaited shared result only to the internal caller. Only the winner needs exit cleanup. The live fast path returns false. No extra writes to the manager. Pass the seed through a package construction path before eager start (LandKeeper.swift:771,1176–1192). Waiting for publication or making a second call to reserve loses the race even before .afterLand.

One optional plain-data field in KeeperMembership beside rejoinReservations stores the identity and absolute TurnInstant. No player, client, task, actor reference, sequence number or capacity debit. Only a live, timed land can install it. Give the first .initialize input the immutable seed. Install before initializationFlowStart, including synchronous completion. Arm a separate one-shot key owned by the land, independent of .destroyTimer and loop configuration. No router, manager or adapter reservation table. The only extra data crossing their awaits is immutable call data.

### Turn accounting (pending D1, reset policy pending D2)

| State change | Synchronous owner step | Driving input and existing seam (read, not run) |
|---|---|---|
| Install once and start expiry key unless already due, failed or draining | Keeper initialization entry before the flow | .initialize, KeeperMachine.swift:990–1001. Skip an expired seed. |
| Stage the ordinary empty arm, retain separate expiry | Keeper initialization completion and host epilogue | .initialize or completing .flowStep, LandKeeper.swift:7465–7469, KeeperMachine.swift:2092–2115,3018–3040 |
| Consume ordinary fire, set destroyFiringIgnored if empty and protected | Keeper timer step | .destroyTimerFired, KeeperMachine.swift:852–881. Add the hold to the idle predicate and LandKeeper.swift:5202–5210. |
| Clear matching lease and end expiry key as intake takes ownership | Keeper join entry immediately after flowBegin in joinFlowBegin, before intake signal | .join, KeeperMachine.swift:919–924,3914–3926, KeeperJoinFlow.swift:424–445. The attempt now exists or intake already ended. |
| Finish refusal, cancel or insertion | Existing join release and end-of-step pruning | .join, .flowStep or .joinCallerCancelled, KeeperMembership.swift:90–107, KeeperMachine.swift:1486–1495, KeeperJoinFlow.swift:620 |
| Clear matching lease and cancel expiry, conditionally stage fresh arm | Keeper control step, same failure checks as other timer work | Proposed .creatorEnded(identity) or .creatorExpired(identity), following KeeperMachine.swift:309–314,763,3011–3040. Validate live key and identity. |
| Drop lease, end key, suppress rearm even on failed commit | Keeper teardown in the step taking failure or requesting drain, backstop at endCore | .landFailure mail in any step, .shutdown or .drainStart, LandKeeper.swift:5601,6936, KeeperMachine.swift:1128,1695–1752,3251–3267 |

Use one idempotent clear operation. No link calls a port. Host stages timer work only after the final check, in the same step. A settled flow can retain model writes, so teardown must clear even when normal commit effects are suppressed. No wait between validate and apply or between commit, effects and reply. A stale queued fire cannot end a newer timer generation.

### Release and deadlines (c, d — pending D1 and D2)

* Convert the absolute request deadline once using `Sources/SwiftStateTurns/Values.swift:279–290`. Use min(request start + 12 s, joinDeadline if present). Never restart on a slow previous drain, publication or initialization. Inject deadlines in the keeper clock domain for held-clock tests. At equality expiry wins. On a destroy step that sees a due lease before its expiry input, perform expiry first and consume the old fire without draining against the new deadline. If intake wins the queue at or after expiry, drop protection and process the ordinary join if still eligible. Expiry grants no admission and sends no answer.
* Before initialization completes, expiry or cancellation clears only. Initialization still arms X. After completion, restart X once when idle, even if no fire was ignored. If occupied, the next leave owns arming. If empty but blocked by another attempt or leave, preserve a pending rearm via the ignored flag until the final blocker ends (LandKeeper.swift:5202–5231,6654). Do not let a stale ignored flag overwrite a newer arm. A follower can join and leave while the creator is stalled. Its insertion cancels only the ordinary timer. Its leave's firing must still respect the creator.
* On matching intake, hand off without a new arm. Even immediate refusal registers a row before flowBegin (KeeperMachine.swift:3918–3926). Intake refusal, CanJoin denial, validation failure, resolver error, cancellation and supersession use the same prune path. Success inserts and cancels normally. A refusal before a row exists needs the pre-intake exit below. Never clear another request's lease on an unrelated join.
* After lookup returns, wrap the remaining router work in an async helper. On normal return, early return or throw, the winning caller sends .creatorEnded to the captured keeper. Use an explicit async tail on both success and error. No synchronous defer can await the isolated send (Sources/SwiftStateTurns/TurnActor.swift:50–54). On known refusals finish the existing router decision and submit cleanup outside its critical segment. Never insert an await between the session check and its effects. Cancellation observed at a checkpoint takes the same exit. Cancellation while parked, a lost send or an indefinitely suspended error delivery relies on expiry until that tail runs. Duplicates after intake or cancellation do nothing. Do not launch independent membership tasks. A lookup throw before a keeper exists owes nothing. A built but unpublished failure is torn down by the publication guard or bounded by expiry (LandManager.swift:489–507).
* Disconnect, session reuse, feature mismatch, stop and budget expiration keep the existing checks and answer ownership (LandRouter.swift:381–390,1073–1112,1442–1498, TransportAdapter.swift:3559–3583). On resumption a stale continuation submits only its own cleanup. While disconnected at a hold or still awaiting lookup, the disconnect handler may have no keeper capability. The bound on retention then comes from the keeper timer even if the router never resumes. A budget firing can end the hold without voiding a join already in the keeper. Never release by land ID.
* Explicit stop, failure and manager shutdown outrank the hold. A lost router or manager with a surviving keeper needs no callback to expire. Process loss leaves no in-memory land. Expiry assumes the keeper can step. It cannot recover a wedged executor or replace initialization failure handling.

### Reevaluation (f — pending D1)

Live control only. The actor timer at LandKeeper.swift:3166–3170,5235 and the #612 exception in CLAUDE.md:87 stay untouched. Pass nil for reevaluation, skip installation and control submissions there. Do not record the nonce, release, expiry or elapsed router time as land inputs. Replay consumes the existing recorded gameplay and lifecycle outcomes. Compare records for equivalent committed inputs. Escalate any need to replay the reservation itself before expanding the format.

## Work items (pending D1 and D2)

1. Define the package-only seed, immutable join identity and initialize payload. Add the optional sibling, plain-data invariants, control classifications, expiry key and lifecycle cleanup. Require at most one install per instance and no live key without a hold at step exit.
2. Implement the timer predicate, expiry ordering, handoff, refusal and teardown in keeper steps. Keep control inputs out of recorded sequences and snapshots. Verify key and timer cleanup on a failed final check.
3. Thread the candidate through both router branches, the single builder and internal adapter overload. Add the scoped exit and cancellation delivery. Leave public entry points delegating with nil. Check no strong back-reference survives drain.
4. Exercise the matrix below. Update the LandDSL duration contract, docs/core/land-dsl and docs/FAQ in English and Traditional Chinese with the approved exception, exact bound and retry cases.

## Tests (pending D1 and D2)

Use a held turn clock and explicit gates. Observe a stepped timer or completed drain, never infer survival from a short wait. Assert membership and deadlines in the keeper and the final answer at the connection.

| Row | What it pins | Mutant it kills |
|---|---|---|
| T1 | Hold publication, then .afterLand on both ID paths. Step X before the cap, observe ignored fire, release, one admitted player and no lease. | Install after lookup or protect one branch only. |
| T2 | Hold initialization through expiry. Completing it arms exactly X. Also run synchronous initialization with the seed already expired. | Start cap at publication or arm during initialization. |
| T3 | Hold after intake across X on a tick land. Lease gone, attempt present, success cancels timer. | Clear before intake in another step or skip attempt protection. |
| T4 | Intake refusal, CanJoin denial, validation rejection, resolver failure and caller cancellation each leave zero holds and one full new delay, then emptyTimeout. | Release only on insert or double reset on late cleanup. |
| T5 | Disconnect before lookup returns and at .afterLand, cancel during adapter wait, reject features, expire budget. Assert no ghost member, existing answer count and eventual drain with continuation still parked. | Depend solely on returning to the router or send a second denial. |
| T6 | Omit release entirely. Shorter budget wins, disabled and longer budgets cap at 12 s. Step equal deadlines in both orders, then X. | Disable lease expiry with timeout or drain on the stale fire. |
| T7 | Two waiters share a flight. Follower exits or joins then leaves. Creator stays protected, full capacity available. Repeat on an existing leave-armed room with no hold. | Share the winner ticket, count a seat, or renew on lookup. |
| T8 | End creator while another leave or join blocks collection. Last blocker ends, timer runs once. | Lose ignored firing or arm over an occupied land. |
| T9 | Fail initialization, post failure at final check, stop during hold, replace same ID and session, deliver stale release and expiry. No retained old keeper or changed replacement deadline. | Match by ID alone or let hold block administrative drain. |
| T10 | Non-router creation drains after X, untimed land has no key. Replay equivalent committed inputs with identical hashes and no creator events. | Seed every construction or serialize timer traffic. |

## Pull requests

Pending D1 and D2. This draft records the decisions and baseline only. After approval:

1. Keeper-only package plumbing and lifetime tests with injected seeds, production callers still nil (T2–T4, T6, T8–T10).
2. Router and manager wiring, adapter identity and scoped cleanup, integrated gate tests (T1, T5, T7, T9), and the bilingual contract in the same change. Recheck #1636's never-joined and refusal suite. If D1 option 2 wins, replace this split with a router design first.

## Probes

[P1 source](probes/2026-12-16-creating-join-reservation/P1-after-land.md) and [output](probes/2026-12-16-creating-join-reservation/P1-after-land.out) under `Notes/plans/probes/2026-12-16-creating-join-reservation/P1-after-land.md`. On #1636's open head the creator is held after lookup. Sample both existing reservation and attempt counts before observing destruction, then release and inspect the response. Both counts were zero. The lifecycle log reported emptyTimeout while the gate remained closed. After release the creator received JOIN_DENIED and liveLand returned nil. The initialization resolver gate isolated this window.

[P2 source](probes/2026-12-16-creating-join-reservation/P2-before-publication.md) and [output](probes/2026-12-16-creating-join-reservation/P2-before-publication.out) under `Notes/plans/probes/2026-12-16-creating-join-reservation/P2-before-publication.md`. In the first, ungated run, attachment was refused with landEnded and publication failed before .afterLand. The warning does not identify the drain cause. A reservation at publication would already be too late (LandManager.swift:489–507,705–713).

Both runs use the #1636 head at export, d95f6ede6. The subsequent revision 738365467 changes documentation and fixtures, with no keeper or router implementation change. Neither run tests the proposed fix.

## Open questions

* Pending D1 — Is bounded cleanup acceptable when the creator disappears before publication, and may followers and existing-room joins still need to retry?
* Pending D2 — Approve the request-relative cap even with disabled budgets, and grant a fresh delay or preserve elapsed time? The choice changes the public explanation and T6's expected drain instant.
