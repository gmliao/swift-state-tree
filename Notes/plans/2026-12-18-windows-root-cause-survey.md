# Survey: the windows fixed site by site in B3-1c, and the mechanisms that would close them (#546)

Status: open · rev 0.1 (Review's read of rev 0 folded in: M3d's gate premise, M2b/M1b/R1 scope, M4a's order; probes P2 and P3 run) · analysis only, no code · refs: main `c38d982bc` (P1–P3), 0b `fe2bf9200`, PR 1 `db90c73e1` (#1711, P2) / `wip/b31c-pr1` `90fd2742e` (P1), `wip/b31c-pr2` `4e480cabc` (P2), `wip/b31c-pr3` `5b7363110`.

The maintainer asked that the windows fixed one by one during B3-1c be checked for a common lower-layer cause, or for an architectural mechanism that closes the whole class, instead of being patched site by site. This survey groups today's findings F1–F4 into four root classes (A1), weighs 1–3 mechanisms for each (A2), cites prior art (A3), backs the premises with probes (A4) and recommends an order (A5). Every premise below is marked **verified** (probe output in § Probes) or **assumption** (not yet probed).

Abbreviations: TA = `Sources/SwiftStateTreeTransport/TransportAdapter.swift`; TT = `TurnActor.swift`; WST = `WebSocketTransport.swift`; OW = `OutboundWriter.swift`.

## A1. Root classes

| Class | Findings | Invariant that breaks | What the framework guarantees today | Where the guarantee stops |
|---|---|---|---|---|
| **R1. User code at a non-quiescent host point** | F1 (#1705): 0b's `supersedeClose`; PR 1's `finalClose`; PR 2's `flipTimedOut` ×2; PR 4 plan :87, :123–124 | User code, a configured `LogHandler` first of all, runs only at an entry boundary: no half-applied site writes, no hand-off in progress. A handler is synchronous in its caller's context: swift-log calls `handler.log` inline once the level passes (`Logger.swift:283` in the swift-log checkout, verified) | (1) inside a sync commit, `logAfterCommit` defers the line (TA:2251–2257, verified); (2) a DEBUG wrapper traps a line emitted in a commit's part 3 (`CommitTripwireLogHandler.swift:37` → `FlowTripwire.userCode`, which traps only `if isCommitting`, `FlowTripwire.swift:59–65`, verified); (3) a re-entry from inside a step stops in the step's borrow check | (a) outside a sync commit, `logAfterCommit` emits at once (TA:2255); (b) inside `runOwed`, C5 is a DEBUG check only (TT:342, verified): a release build lets a handler that re-enters reorder the wire, as #1705 shows; (c) host code between two queries, before PR 1 makes each site one query; (d) the writer's ceiling line, which is handed back through `enqueue(log:)` (OW:247–250) and must be placed by each caller. The fixes so far are per site: 1 comment site at 0b, 4 at `wip/b31c-pr1`, 2 at `wip/b31c-pr3` (probe Q3) |
| **R2. One host segment, several entries, each taking the mailbox** | F2: PR 1's `detach`, `sendFinalFrameAndClose`, `queueBehindDrain` (N10) | When a host segment writes the model through an entry, no later entry of the same synchronous segment steps mail against the half-written site | `beginEntry` takes the mailbox before the entry's step (TT:161 `if began { beginEntry(entry) }`, verified), so each entry's own checks see the mail. A nested entry doesn't take; an in-segment query is no entry (PR 1 plan §2.4, P3 (a)(b)) | Nothing links two entries made by one synchronous host segment: the second one's take steps mail between the site's writes. The fix is a shape (PR 1 §2.4: the query first, every write in its step), checked by a DEBUG take counter per site. A new site that queries twice gets no check |
| **R3. More than one route to the client, not all ordered or fenced** | F3: MF6 (the mapping before the decision); the takeover window (`.player` frames between map(s1) and close(s1)); r2b (a direct join's connection pinned by a generation snapshot); the router's join error racing a failed land's 4016 close (`sendJoinError` → `deliver`, fixed in PR 3 at the funnel by consulting the adapter's `outputGate`); #1710 | Everything a client can observe on a connection (a frame, the mapping that routes to it, its close) is applied in the order of the decisions that made it, and only to the connection those decisions were about | (1) the writer FIFO: one consumer hands each element to the transport in order, and a close goes behind the queued frames (OW:165–168, 224–226, verified); (2) generation fencing: a stamped frame for an older connection is dropped (WST:1041), and a mapping element with a generation maps only that connection (`mapSession` WST:719); (3) 0b owes the mapping from the decision (`registerMapping`; MF6's option B) | (a) **three senders reach one socket's queue**, and only the first is ordered by the decisions: the adapter's writer FIFO; the router's `deliver` (LandRouter:1962 → `transport.sendSessionFrames` at :1975; also :1468, :1686, :1795, verified), which sends join errors and denials outside any writer; and the public `Transport.send(_:to:)` / `sendBatch` (Transport.swift:42/48; WST:500, `.player` at :512/:549) reads `playerSessions` and enqueues straight into the socket queue: not through any writer, and with no generation (verified; no Sources caller, 6 test callers, probe Q10); (b) closes made directly with `await transport.close…`, outside the FIFO: 6 in TA, 8 in `LandRouter` (Q10); WST's per-socket queue is the only place all three meet, and its one rule is a tombstone: a frame enqueued after the close marker is dropped (WST:465–468, verified). That rule orders a frame after a close, never a frame before one, which is the 4016 race; (c) 10 sites at `wip/b31c-pr3` pass `generation: nil`, which means "not checked" (Q12); (d) `Transport`'s default `sendSessionFrames` ignores generations (Transport.swift:55, verified): a transport other than `WebSocketTransport` gets no fence at all |
| **R4. Engine contracts the plans can't see, and outcomes callers can drop** | F4: T4 (settle keeps model writes); the `lagQuery` silent-nil refusal (PR 1 4c, fixed by `modelQuery`) | Every "the engine does X when Y" a plan relies on is a stated, cited contract, and every refusal reaches the caller as an outcome it must handle | Settle keeps model writes by design (Flow.swift:3689, verified; also the stale-answer paths :3013, :3024). `modelQuery` (at `wip/b31c-pr1` 47bdc2eee) fails the land on a refusal | (a) the contract lives in a doc comment, not in a contract index that a plan cites; (b) the adapter's `flowFinalCheck` is constant nil (AdapterMachine.swift:666, verified), so an adapter flow never settles: T4's question can't arise on the adapter, and nothing in the types says so; (c) `checkedQuery` returns nil on a refused entry (TT:192); `lagQuery` passes that nil on, silently unless `refusesNestedCoreEntry` stopped it (TA:4734–4736); `coreSend` is `@discardableResult` (TA:4727) (all verified) |

R1 and R2 share a deeper cause: the adapter's host code is a sequence of synchronous calls, and nothing in the turn core marks where in the entry/segment lifecycle that code runs. The core knows (`entryOpen`, `inSegment`, `runningOwed`, `borrows`), but the user callbacks (R1) and the host's own second entry (R2) don't consult it. R3 is the outbound side of the same rule that 0a/0b set for the model ("decide in a step, act through an owed command"): it covers the adapter's own frames and the mapping, and stops at the transport's public API and the direct closes.

## A2. Mechanisms

Costs marked *(probe)* aren't measured. § A4's "not run" list gives the measurement for each.

### R1: user code at a non-quiescent host point

| # | Mechanism | Cost | Blast radius | What it deletes | Per-site fixes it replaces |
|---|---|---|---|---|---|
| M1a | **An adapter log sink.** The adapter wraps its logger at init, in release too, as D27's DEBUG wrapper does today (TA:1252–1256). Whenever the core has an entry open, a step running, or `runningOwed` set, the wrapper appends the line to a per-adapter buffer; the buffer drains on the actor after the entry's hand-off, with no core entered. This generalizes `logAfterCommit` from "after the sync commit" to "after the entry" | One array append per **emitted** line (lines below the level never reach the handler, since swift-log checks the level first, verified); the drain is a hook at the end of `endEntryIfOpen`, or the adapter's `runOwed` epilogue plus `logAfterCommit`'s existing drain. Allocation: a captured message and metadata per emitted line *(probe: `LandKeeperAllocationBudgetTests` at the default level)* | Adapter only; no public API; log lines move later within the same actor job | `logAfterCommit` (20 uses, probe Q2's site) becomes the sink's API, and the `enqueue(log:)` plumbing goes | 0b G1's launch Task, PR 1's `finalClose` job, PR 2's two `flipTimedOut` jobs, PR 4 plan :87/:123–124 |
| M1b | **A DEBUG trap, widened.** `CommitTripwireLogHandler` traps when a line is emitted while the **adapter's own** hand-off (`runOwed`/`refusedOwed`) or the **adapter's own** step is running, not only `isCommitting`. It must not trap on "any core is stepping": the census (P2) finds every adapter log line in the keeper's step window, the sanctioned path where the keeper's step calls the adapter's sync and event code | One flag read per emitted line, DEBUG only | Adapter, DEBUG. **P2's census (verified):** at main, 0b, PR 1 (`db90c73e1`), PR 2 (`wip/b31c-pr2` `4e480cabc`) and PR 3 (`wip/b31c-pr3` `5b7363110`), over the Transport test module, no production line falls in the adapter's `runOwed` or the adapter's step. The one `runOwed` line (PR 2, PR 3) comes from a test seam (`FlipTimeoutCommitTests.swift:193–200` calls `holdOrDropEvent` inside the flip-timeout arm's DEBUG seam). So M1b turns that one row red and nothing else: the per-site fixes at the tips already hold. The flush's `decideJoinAnswer` logs don't appear in any window | Nothing; it detects | Turns each "reviewed by hand" site into a trap; keeps the per-site fixes until M1a lands |
| M1c | **A lint.** No `logger.` call, and no call of a function that logs, inside a `runOwed` arm or a command function (SwiftSyntax, like `LinkWorkerAwaitLint`) | CI time only | Lint suite | Nothing | Catches a new command that logs. Syntactic only: it misses a helper that logs one call deeper, so it backs M1b and doesn't replace it |

**What isn't R1 (Review, scope 3):** the land's own handlers (`OnJoin`, actions, resolvers) run inside keeper steps by design; that is the keeper's step model, not a window. R1 is host-side callbacks only: log handlers, transport delegate hooks, `onSent`-style closures. This survey probes the log handlers (P2); the delegate hooks and `onSent` closures are listed, not probed.

### R2: several entries in one host segment

| # | Mechanism | Cost | Blast radius | What it deletes | Per-site fixes it replaces |
|---|---|---|---|---|---|
| M2a | **A DEBUG trap on a second entry** (Review's hypothesis): the core records that a host segment wrote the model through an entry, and a later entry begun in the same synchronous segment traps unless it's declared a second query (`.dropStart`, admitJoin's after-await query). Prior art: `RefCell`'s borrow flag, our own `borrows` | One flag write per entry end and one read per entry begin, DEBUG | Turn core plus every adapter site; declared second queries need an annotation | The per-site DEBUG take counters | PR 1's "one query first" checks on `detach`, `sendFinalFrameAndClose`, `queueBehindDrain`. **Feasibility unproven:** the core has no identity for "one synchronous host segment". An await ends it, but Swift gives no hook at the suspension. A candidate is an epoch the actor's own job wake (`mailboxWoke`/`ownJob`) bumps, but entries made from an external job don't bump it *(probe: a throwaway compile and run on the 0a core)* |
| M2b | **A lint on the site shape.** In one function body, no second core entry (`query`, `checkedQuery`, `coreSend`, `sessionsQuery`, `modelQuery`) after the first, unless annotated (`// second-query: <reason>`), with a pin count like ActFreezeLint's | CI only | Lint suite. **Scope (Review):** in one body only, it would not have caught N10, whose second entry sat in a callee (`sendFinalFrameAndClose`'s `modelQuery`). To catch that, the lint follows one hop into same-type callees, as #1700 G3's lint does; else it claims only same-body cases | Nothing | Pins PR 1 §2.4's table as a count that only goes down. The per-site take-probe rows stay the real guard until M2a's segment identity is proven |
| M2c | **Take only at the segment's first entry.** Later entries of the same segment don't take, so mail can't step between a site's writes; it waits for the next segment | Mail waits longer (one segment) | Turn core semantics; replay ordinals change (mail steps at a different entry) | §2.4's "first in its segment" argument, case by case | All of F2, by construction. It needs the same segment identity as M2a, and it changes the mail timing that #1625/#1335 rows pin: **not recommended without a design round** |

### R3: more than one route to the client

| # | Mechanism | Cost | Blast radius | What it deletes | Per-site fixes it replaces |
|---|---|---|---|---|---|
| M3a | **The outbox rule.** Anything a client can observe (a frame, a mapping change, a close) becomes visible only through a command owed by the deciding step and applied as a writer element in FIFO order. A lint forbids `transport.send*`, `transport.close*`, `registerSession` and `unmapSession` outside the writer's consumer and the command arms, with an allowlist pin that goes down as sites move | A writer element per close that today is a direct `await transport.close…`; no new hop for frames | TA, `LandRouter` (8 direct closes), OW; no public API for the adapter's own paths | The detached-close Tasks that bypass the FIFO; their ordering arguments per site | MF6's option B (already this rule applied once); the takeover window's "every `.player` send goes through the writer" premise becomes a lint fact |
| M3b | **Fences on every element.** Every element that targets a connection carries the generation of the decision that made it (a generalized `GenerationTable.ifCurrent` at the executor); `nil` stays only for "any connection" at the transport level, never on the adapter's paths. `Transport`'s default `sendSessionFrames` gets a fence too, or a protocol requirement that a transport report its generation support | One `UInt64` per element; the 10 `generation: nil` sites (Q12) each need the generation their decision read. The change to `Transport`'s default `sendSessionFrames` is a behavior change for third-party transports, so **that part is the maintainer's call** | TA, OW, `Transport`'s default implementation (public behavior for third-party transports: frames for an ended connection get dropped where today they're delivered) | Per-site generation snapshots | r2b's snapshot, by construction; the nil-generation ends |
| M3d | **One per-socket order, or a gate every sender consults.** The per-socket queue in WST is already the one point all three senders meet. Give each session an owner (the land whose adapter mapped it) and hand the transport that owner's `LandOutputGate`, a `Sendable` reference. The gate is lock-protected and nonisolated by design (`package nonisolated let outputGate`, TA:237; `isClosed` is `lock.withLock`, LandOutputGate.swift:13), and PR 3's `deliver` already reads it synchronously from the router. A sender other than the owner's writer (the router's `deliver`, the public send) enqueues only while the gate is open, read in the same transport-actor job as the enqueue. **No mirror:** a closed flag the writer's close element sets would lag the gate and bring the 4016 race back. The other form: the owner's writer is the only route, and the router hands its frames to that land's writer (or to a router-owned writer for sessions no land owns yet) | (gate) one lock read per non-writer frame, on the transport actor *(probe P4 not run: a synchronous gate read in WST's enqueue and its cost per non-writer frame)*; (route) a writer element per router frame, no new hop | WST (a per-session gate reference), `LandRouter`; no public API for the gate form. The public send needs M3c anyway | PR 3's funnel check as a one-off; the bypass arguments of #1710 and the 4016 race | All three F3 sender cases at once: PR 3's `deliver` gate becomes the general rule rather than a router special case |
| M3c | **The public `.player` send.** Three options:<br>(i) route it through the land's writer: it needs the land, which `Transport.send` doesn't have, so it becomes `TransportAdapter.send(_:to:)` or a `LandHandle` API;<br>(ii) restrict or deprecate `.player` (and `.broadcast*`) on `Transport.send`/`sendBatch`: `@available(*, deprecated)` now, removed at the next major;<br>(iii) tombstone: keep it, document that it is unordered with respect to the land's frames and unfenced, and make the transport drop `.player` frames for a player whose mapping is mid-change | (i) a new public API plus a migration; (ii) a deprecation warning for callers and conformers, removal is a semver-major break; (iii) docs, plus a check per send | (i)/(ii): public API of `SwiftStateTreeTransport` (`Transport` is public; `EventTarget` too); (iii): WST only | (i)/(ii): the bypass itself; with (ii) the takeover window's premise holds for every caller | The takeover window's "safe only if" condition. **#84 crossing (P3, verified):** one `WebSocketTransport` serves one router over two instances of a land type. `send(_, to: .broadcast)` reaches the other land's session (a different player); `send(_, to: .player(p))` reaches p's session in the other land when p is in both. So the public send breaks #84's rule that a land's frames reach only its own sessions (OW:11–13). No Sources code calls it; an application that does gets cross-land delivery. Whether that is a security-class answer is the maintainer's call; the survey's reading is that it is an isolation bug in a public API, not reachable from the framework's own paths |

### R4: contracts and outcomes

| # | Mechanism | Cost | Blast radius | What it deletes | Per-site fixes it replaces |
|---|---|---|---|---|---|
| M4a | **Must-handle outcomes.** Core entries the host makes return a non-optional outcome (`answered(Answer)` / `refused(Reason)`), with no `@discardableResult`; the adapter's default wrapper fails the land on a refusal (`modelQuery`, generalized). `coreSend`'s Bool becomes the same outcome | None at runtime | Every adapter call site of `checkedQuery`, `lagQuery`, `coreSend` (package API only) | `lagQuery`'s silent nil | PR 1 4c's move to `modelQuery`, made the default |
| M4b | **Declared host capabilities.** A host whose final check can't fail says so in its type (`static var finalCheckCanFail: Bool { false }`, or a `NoFinalCheck` marker), and the engine's settle path is statically dead for it; a plan row about settlement on that host is then unreachable by construction | None | `FlowHost` (package) | Nothing | T4-style questions on the adapter |
| M4c | **A contract index.** `Notes/design/flow-engine-contracts.md` lists every engine behavior a plan may rely on (settle keeps model writes, owes drop on settle, the stale answer, refusal routes, C5, H3), each with its source line and its pinning row; the plan checklist gets a row: "cite the contract line for each 'what the engine does if X' claim" | Docs, kept current by the rows it cites | Plans | Nothing | T4's round trip (a plan assumed the opposite of Flow.swift:3689) |

## A3. Prior art

- **Elm's `Cmd`:** `update` returns the new model and the commands; the runtime runs the commands after the model is replaced, so no effect sees a half-updated model ([guide.elm-lang.org/effects](https://guide.elm-lang.org/effects/)). That is 0a's `owe` + `runOwed`; R1 and R3 are the places where effects still run outside it.
- **Erlang/OTP `gen_server`:** `handle_call` returns `{reply, Reply, NewState}`, and the reply goes out after the state is the new one ([gen_server](https://www.erlang.org/doc/apps/stdlib/gen_server.html)). OTP's `logger` runs handlers in the caller but offers handler processes with overload protection, `logger_std_h` ([Logger chapter](https://www.erlang.org/doc/apps/kernel/logger_chapter.html)), the shape of M1a.
- **Transactional outbox:** a state change and the message it causes are written in one transaction; a relay publishes in order ([microservices.io](https://microservices.io/patterns/data/transactional-outbox.html)). This is M3a.
- **Akka Persistence Typed:** `Effect.persist(event).thenRun(sideEffect)`: side effects only after the state change is durable ([Akka docs, Effects and Side Effects](https://doc.akka.io/docs/akka/current/typed/persistence.html#effects-and-side-effects)). It is M1a/M3a for an actor.
- **Fencing tokens:** every write carries a monotonically increasing token, and the resource refuses an older one (Kleppmann, "How to do distributed locking", 2016, [martin.kleppmann.com](https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html)). This is M3b, and our `GenerationTable.ifCurrent` already uses it in-process.
- **Redux:** reducers may not dispatch, and the store throws on dispatch inside a reducer ([redux.js.org, Reducers](https://redux.js.org/understanding/thinking-in-redux/three-principles)). It is a runtime trap for a nested entry, as in M1b and M2a.
- **Rust `RefCell`:** a dynamic borrow flag that panics on an overlapping mutable borrow ([std::cell::RefCell](https://doc.rust-lang.org/std/cell/struct.RefCell.html)). It is M2a's flag; `#[must_use]` is M4a's ([reference](https://doc.rust-lang.org/reference/attributes/diagnostics.html#the-must_use-attribute)).

## A4. Probes

The § Probes section has the commands and raw output of P1–P3. Not run (each needs the slot or a design round first; listed so the claims marked *(probe)* aren't taken as measured):
- **M1a cost:** wrap the adapter logger with a buffering handler in a throwaway branch; run `LandKeeperAllocationBudgetTests` and the adapter's allocation rows at the default level and at `.debug`.
- **M2a feasibility:** a compile and run probe on the 0a core for a "same synchronous host segment" epoch. If none exists, M2a falls back to M2b.
- **M3d (P4):** a synchronous `LandOutputGate` read in WST's `enqueue` for a non-writer frame, and its cost per frame (one `lock.withLock`).

## A5. Recommendation

1. **Now, alongside PR 1–4 (DEBUG and lint only, no release cost):**
   - M1b, which widens the existing DEBUG log trap to the adapter's own `runOwed` and step (P2: it turns one test-seam row red, no production site);
   - M3a's lint, with today's direct transport calls as the allowlist pin, which only goes down;
   - M4c's contract index and checklist row;
   - M2b's lint for "one query first".

   These turn F1, F3 and F2's per-site reviews into failing checks, without touching the release paths PR 1–4 are moving.
2. **Keep every per-site fix in flight as the interim:** the isolated `Task { log }` jobs (0b G1, PR 1, PR 2), §2.4's one-query shape and its DEBUG take counters, option B's owed mapping, PR 3's `deliver` gate, and `modelQuery`. Each one is correct; the mechanisms make them general, not wrong.
3. **Right after PR 1 merges, as its own small PR:** M4a (PR 1 already moved 4c/4d to `modelQuery`; the rest is `lagQuery`'s remaining callers and `coreSend`'s discardable Bool). Not inside PR 1.
4. **After PR 4**, when every adapter flow owes:
   - M1a's log sink, after its allocation probe. It deletes the per-site log jobs.
   - M3d, the per-socket gate, as the one rule for every sender (it generalizes PR 3's `deliver` check), then M3a's code half (the direct closes become writer elements) and M3b's non-optional fences, which sweep the 10 nil-generation sites. M3d before M3a: it covers the router and the public send, which M3a's writer rule alone doesn't reach.
5. **The maintainer decides M3c and M3b's transport default.** M3c is public API, and P3 shows the public `.player`/`.broadcast` send crosses lands on a shared transport. The cheapest safe option is (ii), deprecating `.player` and `.broadcast*` on `Transport.send`/`sendBatch` (no Sources caller); (i) is the long-term shape if external callers need a player send. M3b's fence in `Transport`'s default `sendSessionFrames` changes behavior for third-party transports.
6. **Not recommended now:** M2c (mail only at a segment's first entry). It changes mail timing that existing rows pin, and M2a/M2b catch the same class without that.

## Pull requests

Pull requests: none — analysis only; each mechanism that is adopted gets its own plan and pull request.

## Probes

Probes: P1, P2, P3 — P1: `Notes/plans/probes/2026-12-18-windows-root-cause-survey/P1-windows-sites.sh`, output `P1-windows-sites.out` (git grep at main, 0b, `wip/b31c-pr1` and `wip/b31c-pr3`; no build). P2: `Notes/plans/probes/2026-12-18-windows-root-cause-survey/P2-run-ref.sh` (with `P2-run-census.sh`, `P2-apply.py`, `P2-LogWindowProbe.swift`), output `P2-run-ref.out`. P3: `Notes/plans/probes/2026-12-18-windows-root-cause-survey/P3-ProbeCrossLandTests.swift`, output `P3-ProbeCrossLandTests.out`. Also read by hand: swift-log's `Logger.swift:283` (`if self.logLevel <= level {`) in `.build/checkouts/swift-log`; TT:140–240 and :310–350 (query, `checkedQuery`, `beginEntry`, `handOffOwed`); 0b's `runOwed` at `fe2bf9200` TA:225–275.

Output (verbatim; `P1-windows-sites.out`):

```
# commit c38d982bc5ce7b2390be875fd6172254f1b95256 · git grep, no build (main) · wip/b31c-pr3 5b7363110 · wip/b31c-pr1 90fd2742e · 0b fe2bf9200
## Q1 the DEBUG log tripwire traps only in a commit's part 3 (FlowTripwire.userCode)
origin/main:Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift:37:        FlowTripwire.userCode("the transport adapter's log handler (\(level): \(message))")
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift:59:    package static func userCode(_ entry: @autoclosure () -> String) {
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-60-        #if DEBUG
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-61-        if isCommitting {
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-62-            fatalError("#954 D27: \(entry()) entered after a flow step's final check; part 3 runs framework code only")
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-63-        }
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-64-        #endif
origin/main:Sources/SwiftStateTurns/FlowTripwire.swift-65-    }
## Q2 logAfterCommit defers only during a sync commit; else emits now
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift:2252:        if commitLogs != nil {
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-2253-            commitLogs?.append(emit)
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-2254-        } else {
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-2255-            emit()
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-2256-        }
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-2257-    }
## Q3 per-site #1705 fixes (isolated log jobs) on the in-flight branches
fe2bf9200: 1 comment sites
origin/wip/b31c-pr1: 4 comment sites
origin/wip/b31c-pr3: 2 comment sites
## Q4 runOwed: C5 is a debug check (runningOwed flag), the release build has none
origin/main:Sources/SwiftStateTurns/TurnActor.swift:342:        // forbidden entry traps, and no release-build code reads the flag (C5 is a debug check).
## Q5 an entry takes the mailbox before its step; checkedQuery returns nil on refusal
origin/main:Sources/SwiftStateTurns/TurnActor.swift:161:        if began { beginEntry(entry) }
origin/main:Sources/SwiftStateTurns/TurnActor.swift:192:        guard acceptsEntry(in: domain) else { return nil }
## Q6 lagQuery: nil from checkedQuery is silent (no land failure) unless refusesNestedCoreEntry stopped it
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift:4734:    func lagQuery(_ entry: String, _ query: AdapterMachine.Query) -> AdapterMachine.Answer? {
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-4735-        guard !refusesNestedCoreEntry(entry, .query) else { return nil }
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-4736-        return checkedQuery(query, in: domain)
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-4737-    }
## Q7 coreSend is @discardableResult
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift-4727-    @discardableResult
origin/main:Sources/SwiftStateTreeTransport/TransportAdapter.swift:4728:    func coreSend(_ entry: String, _ input: AdapterMachine.Input) -> Bool {
## Q8 settle keeps model writes
origin/main:Sources/SwiftStateTurns/Flow.swift:3689:    /// It drops the step's handoffs and staging only: a link body's writes to the model stay.
## Q9 the adapter's flowFinalCheck is constant nil
origin/main:Sources/SwiftStateTree/Runtime/KeeperFlows.swift:120:    func flowFinalCheck(_ behavior: KeeperBehavior) -> String? {
origin/main:Sources/SwiftStateTreeTransport/AdapterMachine.swift:666:    package func flowFinalCheck(_: AdapterFlowBehavior) -> String? { nil }
origin/main:Sources/SwiftStateTurns/Flow.swift:1417:    func flowFinalCheck(_ behavior: Behavior) -> String?
## Q10 routes to the socket at wip/b31c-pr3
writer consumer:
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/OutboundWriter.swift:224:                    if !frames.isEmpty { await transport.sendSessionFrames(frames) }
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/OutboundWriter.swift:226:                        await transport.closeSessionAfterQueuedFrames(
public send (.player reads playerSessions, no generation):
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/WebSocketTransport.swift:500:    public func send(_ message: Data, to target: EventTarget) {
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/WebSocketTransport.swift:512:        case let .player(playerID):
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/WebSocketTransport.swift:549:            case let .player(playerID):
direct transport.close* outside the writer (adapter, router):
TransportAdapter.swift: 6
LandRouter.swift: 8
Sources callers of Transport.send/sendBatch with .player:
none
test callers:
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/BindFenceTests.swift:272:        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/BindFenceTests.swift:300:        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/JoinEndChainTests.swift:1179:        await f.transport.send(Data("to-p1".utf8), to: .player(f.player))
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift:111:        await transport.send(Data("to-player-before".utf8), to: .player(player))
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift:125:        await transport.send(Data("to-player-after".utf8), to: .player(player))
origin/wip/b31c-pr3:Tests/SwiftStateTreeTransportTests/SupersedeCloseOrderTests.swift:738:        await f.transport.send(Data([1]), to: .player(f.player))
## Q11 default sendSessionFrames ignores generations
origin/wip/b31c-pr3:Sources/SwiftStateTreeTransport/Transport.swift:55:    /// implementation ignores generations and forwards to `sendBatch` with `.session` targets.
## Q12 unfenced (nil-generation) closes/ends at wip/b31c-pr3
      10
## Q13 the router's join error sends on the transport directly (deliver), outside any writer
origin/main:Sources/SwiftStateTreeTransport/LandRouter.swift:1962:    private func deliver(_ data: Data, kind: WebSocketFrameKind, to sessionID: SessionID, generation: UInt64? = nil) async {
origin/main:Sources/SwiftStateTreeTransport/LandRouter.swift:1468:                await transport.sendSessionFrames([SessionFrame(data: data, sessionID: sessionID, connectionGeneration: generation, kind: .text)])
origin/main:Sources/SwiftStateTreeTransport/LandRouter.swift:1686:            await transport.sendSessionFrames([
origin/main:Sources/SwiftStateTreeTransport/LandRouter.swift:1795:            await transport.sendSessionFrames([SessionFrame(data: errorData, sessionID: sessionID, connectionGeneration: generation, kind: kind)])
origin/main:Sources/SwiftStateTreeTransport/LandRouter.swift:1975:            await transport.sendSessionFrames([
## Q14 WST's per-socket tombstone: a frame after the close marker is dropped
origin/main:Sources/SwiftStateTreeTransport/WebSocketTransport.swift:465:    private func enqueue(_ data: Data, kind: WebSocketFrameKind, into queue: SessionSendQueue) {
origin/main:Sources/SwiftStateTreeTransport/WebSocketTransport.swift-466-        if queue.closeMarkerYielded {
origin/main:Sources/SwiftStateTreeTransport/WebSocketTransport.swift-467-            framesDroppedAfterCloseMarker += 1
origin/main:Sources/SwiftStateTreeTransport/WebSocketTransport.swift-468-            return
```

**P2 (verified), the log-window census (Review's scope 2):**
- **What it is:** a recording probe, not a trap; no crash or exit runs on the Mac.
- **The patch** (`P2-apply.py`) adds a thread-local stack of the core types stepping on this thread (pushed in `TurnCore.enterStep` and popped in `leaveStep`) and a depth for the owed hand-off (around `runOwed`/`refusedOwed` in `handOffOwed`). It also makes the adapter's DEBUG log wrapper record every line emitted inside either window, at every level (the wrapper reports `.trace` and forwards only lines at the base level).
- **The run:** the Transport test module, skipping its 11 exit tests, at each ref.
- **What the windows show:** every adapter line falls in `stepping[KeeperModel]`, the keeper's step calling the adapter's sync and event code. None falls in the adapter's own step. The one owed-window line is the test seam above.
- **What it doesn't cover:**
  - The census counts lines the tests reach, not every site.
  - PR 3's WIP tip is red (15 failing tests listed in the output, mapping-hold and join-end rows), so its counts are a lower bound. The failures are assumed to be the tip's own, not the probe's; that was not re-run without the probe.

```
# commit c38d982bc5ce7b2390be875fd6172254f1b95256 · debug build on the Mac (slot), swift test --filter SwiftStateTreeTransportTests --skip <the module's exit tests>, LOG_WINDOW_PROBE_FILE set; P2 patch applied by P2-apply.py at each ref
## main: main at c38d982bc5ce7b2390be875fd6172254f1b95256
━ Test run with 1487 tests in 239 suites passed after 21.465 seconds with 1 known issue.
lines by window:
13259 stepping[KeeperModel]
## 0b: at fe2bf920066feed1a29f2c20db53a576869d5ec0
━ Test run with 1486 tests in 238 suites passed after 16.549 seconds with 1 known issue.
lines by window:
13237 stepping[KeeperModel]
## pr1: at db90c73e1d8410c982b22cee572ebd15d3ac39b0
━ Test run with 1509 tests in 244 suites passed after 16.012 seconds with 1 known issue.
lines by window:
13248 stepping[KeeperModel]
## pr2: at 4e480cabc050bf27c5512bedc568af1a7e18728e
━ Test run with 1500 tests in 241 suites passed after 19.525 seconds with 1 known issue.
lines by window:
   1 runOwed
13239 stepping[KeeperModel]
## pr3: at 5b73631105b0810b391e5c73bb6614033e8721c2
✘ Test run with 1514 tests in 245 suites failed after 126.030 seconds with 152 issues (including 1 known issue).
lines by window:
   1 runOwed
13268 stepping[KeeperModel]
## distinct sites at pr3 (window, function, level), with line counts
8092 stepping[KeeperModel]	sendEventImmediately(_:to:failsEncoding:)	trace
4568 stepping[KeeperModel]	sendEventImmediately(_:to:failsEncoding:)	info
 202 stepping[KeeperModel]	runSyncPhaseInTurnResult(state:events:includeSync:recording:)	error
 202 stepping[KeeperModel]	logSyncFailureIfDue(_:)	error
 117 stepping[KeeperModel]	endSupersededSession(_:of:newSessionID:)	info
  31 stepping[KeeperModel]	logFailedJoin(_:reason:)	info
  20 stepping[KeeperModel]	logJoiningEventDrop(_:total:)	debug
  15 stepping[KeeperModel]	closeLaggingSession(_:code:at:)	warning
   8 stepping[KeeperModel]	sendEventImmediately(_:to:failsEncoding:)	error
   6 stepping[KeeperModel]	enqueueEventSynchronously(_:to:digest:)	error
   3 stepping[KeeperModel]	runSettlePhase(state:settle:recording:)	error
   2 stepping[KeeperModel]	init(keeper:transport:transportSendQueue:landID:createGuestSession:onLandDestroyed:enableDirtyTracking:syncStrategy:transportEnvConfig:codec:stateUpdateEncoder:encodingConfig:pathHashes:eventHashes:clientEventHashes:suppressMissingPathHashesWarning:logger:joinsThroughRouter:eventEncodeCountsForTesting:clock:)	error
   1 stepping[KeeperModel]	writeElement(_:isSyncCycle:)	error
   1 stepping[KeeperModel]	runSyncCommitPart3Probe()	info
   1 runOwed	logJoiningEventDrop(_:total:)	debug
## the one runOwed line (pr2 and pr3), rerun on pr3 with --filter FlipTimeoutCommitTests alone
runOwed	TransportAdapter.swift:5665	logJoiningEventDrop(_:total:)	debug	Targeted events to a joining session were not delivered
source: FlipTimeoutCommitTests.swift:193-200, the test's beforeFlipTimeoutDelivery seam calls holdOrDropEvent inside the flipTimedOut arm (a DEBUG test seam, not a production path)
## failures seen
main, first run (probe v1, before the machine name was recorded): P6b NestedEntryRetirementTests.swift:408 failed once; the rerun with the final probe passed (1487 tests)
pr3 (wip tip):
✘ Test "The adapter reserves queueLimit mail credits, and no more" failed after 2.153 seconds with 5 issues.
✘ Test "Each mail recovers once before its decision or retirement" with 2 test cases failed after 2.575 seconds with 1 issue.
✘ Test "A bind refused after the transport mapped the player leaves no mapping of the session" failed after 2.658 seconds with 1 issue.
✘ Test "r18: a denied join's end undoes the start's hold once" failed after 2.909 seconds with 2 issues.
✘ Test "admittedNotRegistered and the join commits through a real router attempt: keyed by the router's attempt number" failed after 3.032 seconds with 1 issue.
✘ Test "On the join's end, a pending mapping isn't routable: a player-targeted send during the hold reaches nothing" failed after 3.188 seconds with 1 issue.
✘ Test "r2b on the join's end: a join with no accepted generation, mapped and then closed, binds nothing" failed after 3.245 seconds with 2 issues.
✘ Test "r18: a start its checks refuse after the map undoes its own hold once" failed after 3.351 seconds with 4 issues.
✘ Test "reconnect with the same SessionID: frames for the old connection do not reach the new one" failed after 3.390 seconds with 2 issues.
✘ Test "A join end the transport accepted and the ledger then refused leaves no mapping of its own, and the newer one stays" failed after 3.534 seconds with 1 issue.
✘ Test "A new connection takes the session while the close is held: the close is not sent to it" failed after 3.817 seconds with 1 issue.
✘ Test "A routed join that flipped, then was superseded before its end ran, gets its JoinResponse and the 4017 close, never JOIN_DENIED" failed after 4.834 seconds with 2 issues.
✘ Test "A join that flipped, then ended before its end ran, answers the flip's success and isn't counted stale" with 2 test cases failed after 5.287 seconds with 4 issues.
✘ Test "Cell 6: an inserted, unadmitted join whose session disconnected before its answer leaves its entry once" failed after 0.202 seconds with 2 issues.
✘ Test "G1 on the session lane: a join start queued behind its session's held item doesn't start after the teardown" failed after 61.222 seconds with 3 issues.
✘ Test "x1: a start refused before its act makes no owed command: no answer state, every credit free" failed after 61.551 seconds with 1 issue.
✘ Test "x2: a teardown by the direct API during a keeper join that isn't draining: the join binds and flips (the teardown can't fence an admission; production's paths can't reach this order)" failed after 0.003 seconds with 2 issues.
✘ Test "x2c: a teardown during the keeper's join, its flip held then released: the join binds, as in x2" failed after 0.002 seconds with 1 issue.
✘ Test "x3: a transport disconnect before the answer's step: no mapping is left or committed, and the record goes" failed after 0.002 seconds with 1 issue.
✘ Test "S1: a teardown before the start's act: no keeper join, no join answered, the lanes free" failed after 61.660 seconds with 1 issue.
✘ Test "A withdrawn start between a held start and a queued disconnect hands the lane to the disconnect once" failed after 61.670 seconds with 1 issue.
✘ Test "A disconnect keeps its membership place while its session lane is busy" failed after 61.670 seconds with 1 issue.
✘ Test "A join start whose teardown runs in the hop onto the adapter doesn't start a keeper join" failed after 61.671 seconds with 4 issues.
✘ Test "R1-b: an expiry after the grant keeps the start past its commit, which isEnded refuses: no keeper join" failed after 61.677 seconds with 6 issues.
✘ Test "an owed commit held by a hold that doesn't park stays busy for the fixture's settle (#1640 F1)" failed after 61.684 seconds with 1 issue.
✘ Test "r31b: the first join on a cold adapter settles, and no output is dropped" failed after 0.151 seconds with 1 issue.
✘ Test "r18: every end settles the start's hold on the mapping" with 3 test cases failed after 61.717 seconds with 3 issues.
✘ Test "X2: what comes during the start's map settles the map's hold once" with 2 test cases failed after 61.717 seconds with 2 issues.
✘ Test "r19: a connection removed before the start's map starts no keeper join" failed after 61.717 seconds with 1 issue.
✘ Test "r19b: a reconnect between the start's map and the admission isn't admitted" failed after 61.717 seconds with 1 issue.
✘ Test "A teardown against a join's answer: before the decision nothing is registered; after a bound decision the commit lands and the flip answers landClosed" with 2 test cases failed after 61.735 seconds with 1 issue.
✘ Test "r1t on the join's end: a bind before stop is committed late, and stop's disconnect ends it once" failed after 61.798 seconds with 1 issue.
✘ Test "R2-d: a joinDeadline already passed, behind a held owner: refused at once, no lane" failed after 62.507 seconds with 4 issues.
✘ Test "R1-g: an expiry while the admission is before its enqueue: the start is never queued" failed after 62.519 seconds with 4 issues.
✘ Test "R1-f: two starts of one session ID; the router attempt's expiry ends only its own" failed after 62.519 seconds with 6 issues.
✘ Test "R1-a: a router join's start queued behind its session's held owner ends at its budget's expiry: it leaves the queue, runs no keeper join" failed after 62.519 seconds with 8 issues.
✘ Test "A tick land's joiner has its join frames before its mapping commits; a transport player send reaches it only after" failed after 64.352 seconds with 1 issue.
✘ Test "A joiner's first action between its answer and its hold's commit is handled as the bound player's" failed after 64.352 seconds with 1 issue.
✘ Test "Review-2: a disconnect between the answer and the owed commit leaves the keeper's player once" failed after 60.025 seconds with 1 issue.
✘ Test "Review-2: a joiner disconnected before its owed commit leaves the keeper once" failed after 67.123 seconds with 1 issue.
✘ Test "R2-e: a far-future joinDeadline doesn't wrap: behind a held owner it waits, and is admitted after the release" failed after 72.525 seconds with 4 issues.
✘ Test "#1295 R1-d: a queued start ended by the expiry, the expiry's resume first: one JOIN_DENIED" failed after 120.951 seconds with 10 issues.
✘ Test "#1295 R1-d: a queued start ended by the expiry, the admission's nil first: one JOIN_DENIED" failed after 120.951 seconds with 11 issues.
✘ Test "R2-b: a direct admitJoin without joinDeadline arms no sleep and is admitted after the owner" failed after 121.151 seconds with 5 issues.
✘ Test "R2-h: joinDeadline first: the start leaves its session's queue, and the owner's release hands the lane to the next item" failed after 121.153 seconds with 7 issues.
✘ Test "R2-a: a direct admitJoin behind a held owner is refused at its joinDeadline on the core's clock and leaves no lane" failed after 121.157 seconds with 3 issues.
✘ Test "R2-f: release first under a due, undelivered joinDeadline: the hand-off wins and the start is admitted" failed after 121.157 seconds with 3 issues.
✘ Test "R2-c: a router join's start arms no deadline at its park, joinDeadline or not" failed after 121.157 seconds with 5 issues.
✘ Test "R2-g: grant first, then the joinDeadline passes while the start runs: it is admitted" failed after 121.157 seconds with 4 issues.
✘ Test "R2-j: two starts behind one owner: after the first's refusal, the second still ends at its own instant" failed after 121.158 seconds with 11 issues.
✘ Test "Takeover in the window: s1's late owed commit is a no-op, and .player(p1) reaches s1b" failed after 60.006 seconds with 1 issue.
✘ Test run with 1514 tests in 245 suites failed after 126.030 seconds with 152 issues (including 1 known issue).
```

**P3 (verified), the #84 crossing:**
- **The setup:** two instances, A and B, of one land type, on one `WebSocketTransport` and one router, joined through the router.
- **The sends:** the public `send` to `.player("p")` and to `.broadcast`, then a `.session` marker to each session. The marker is enqueued after the probe frames into each session's FIFO queue, so they arrive before it.

```
# commit c38d982bc5ce7b2390be875fd6172254f1b95256 · debug build on the Mac (slot), swift test --filter ProbeCrossLandTests with P3-ProbeCrossLandTests.swift added to Tests/SwiftStateTreeTransportTests
P3 RESULT [different players] land A session (player p): player-p=true broadcast=true; land B session (player q): player-p=false broadcast=true
P3 RESULT [same player in both lands] land A session (player p): player-p=true broadcast=true; land B session (player p): player-p=true broadcast=true
✔ Test run with 1 test in 1 suite passed after 0.025 seconds.
```
