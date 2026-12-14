# A turn execution domain: actors that share one executor, with in-step calls declared (#1533)

Rev 1 (rev 0 NOT GO: 2 must, 3 should; folded in below; a Codex track on rev 0 is still to come, rev 1.1). Base: main 2089e502. Plan and probes only: no `Sources/` change. Probes ran on `swift:6.4.3-noble` (Swift 6.4.3, x86_64 Linux, debug), in the pinned Linux dev container. P5 (per-call overhead, release) is not run; it is a named follow-up for a measurement brief (§9).

## 1. The problem, and what the probes add

A land's keeper, its turn core and its transport adapter run on one serial executor (`LandExecutorHost`, `LiveLandTurns.swift:75`), and code crosses between them with `assumeIsolated`. `SwiftStateTurns` has no notion of it. The issue (#1533) lists six places that depend on the shared executor; §6 maps each to a site and a call kind.

What the probes settled (all on 6.4.3):

- **P1** A call from one member to another inside a step compiles under Swift 6 with no `@unchecked`, no `nonisolated(unsafe)` and no `unowned(unsafe)`. A first version did **not** compile: `assumeIsolated` closures that captured the caller's `self` or a non-`Sendable` body failed region isolation (`sending 'self' risks causing data races`). It compiles when the call's body is `@Sendable` and the closure captures only `Sendable` values. A body that captures the caller's non-`Sendable` state is then refused, which is a wanted constraint: what crosses is values.
- **P2** Outside code cannot make the call synchronously, and a handle made inside a member cannot leave it. Both controls hold: the handle (`Near`) is explicitly not `Sendable`, and every call takes the caller as an `isolated` parameter. Rev 0 said the handle *could* leak and that only the `isolated` parameter stopped it; that came from compiling with `-typecheck`, which skips region isolation. At `-emit-sil` (all cases are now run that way) CASE2b, a handle sent into a task, fails with `sending 'near' risks causing data races`. Review found this on 6.4.2; rerun here on 6.4.3 gives the same. Crossing domains is a runtime refusal, not a compile error (§3 rule 3).
- **P3** Re-entry is catchable with an exact failure mode: B's body calling back into A while A's step runs gets `DomainError.reentry`, thrown before the callback's body runs and before it is journaled; the stepping set is restored on the way out. A sibling call (A to B twice) is not re-entry.
- **P4** A recorded read is served from the journal on replay and its body is never run; an output is compared with the journal and its body is never run. A changed computation stops the replay at the first differing output and names it. A third kind is needed (§4).
- **Not reproduced:** the host's Swift 6.3.3 `swiftc` exited 132 (illegal instruction) compiling P1, after a clean `-typecheck`; I did not look further. Swift 6.4.3 compiled and ran it, so by the maintainer's rule (the pinned toolchain is the gate) this is not a finding for the project. It is recorded here because the host toolchain is not the gate.

## 2. The API sketch

The names are provisional. The probes use a toy that has the shape; §8 says what the real one must prove again.

```swift
/// One serial executor, owned by the domain; also the domain's bookkeeping (isolated state).
public actor TurnDomain {
    // stepping members, the recorder/replayer seam, mode
}

/// A member runs on its domain's executor. Declared in the actor itself (an extension default
/// does not become the actor's executor: each member declares `unownedExecutor`, a lint checks it).
public protocol DomainMember: Actor {
    nonisolated var domain: TurnDomain { get }
}

extension DomainMember {
    func inStep<R>(_ body: () throws -> R) rethrows -> R      // marks this member as stepping
}

/// A checked handle on another member of the caller's own domain.
public struct Near<B: DomainMember> {
    init(_ target: B, from caller: isolated some DomainMember) throws        // same-domain check
    func read<R>(_ label: DomainCallLabel, from: isolated some DomainMember,
                 _ body: @Sendable (isolated B) -> R) throws -> R            // recorded read
    func output(_ label: DomainCallLabel, _ payload: some Sendable,
                from: isolated some DomainMember, _ body: @Sendable (isolated B) -> Void) throws
    func exchange<R>(_ label: DomainCallLabel, ... ) throws -> R             // see §4
}
```

How the three adopters would join (all construction-time; no behavior change in PR 2/3):

- **`LandKeeper`**: owns `let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `unownedExecutor` returns `domain.unownedExecutor`. `LandExecutorHost` is deleted once nothing names it. The keeper's step entry (`TurnActor.send` path) wraps the step in `inStep`, which is also where `isStepping` gets its answer.
- **`LiveLandTurns`**: `LandExecutorSource.host(...)` becomes `.domain(TurnDomain)`; the core is created with the keeper's domain, as it borrows the host today. `forwardSync` (`KeeperOwner.swift:790`, keeper to its own core) becomes the domain's entry for the keeper's own core.
- **`TransportAdapter`**: takes the domain at init (today `keeper.unownedExecutor`, `TransportAdapter.swift:164`). The `AdapterKeeperPort` protocol's `unownedExecutor` requirement is replaced by `domain`; the adapter's constructor then refuses a keeper of another domain **at attach**, which today is only the runtime trap inside the first `assumeIsolated`.

## 3. The rules, as probed

1. **Members are on the domain's executor** by their own declaration. A member made with another domain's value never type-checks differently: the check is the same-domain test in `Near` (3).
2. **A call is a declared kind** (§4): there is no unlabeled synchronous call. The label is what a recorder and a replay driver key on.
3. **Cross-domain is refused at run time, before any body runs** (P3, last lines). The domain is a value (one per land), so a phantom type per domain cannot express it. This replaces today's `assumeIsolated` trap, which fires only when the executors differ.
4. **Re-entry is refused**: a call whose target is in its step is caught before the body runs (P3). What the refusal does is Q1 (§7), three options: throw to the caller; end the land (what the adapter's `refuseNestedQuery` does today: the keeper counts a re-entry and the land ends, the process continues); stop the process (what the core's own refusal does, `TurnCore.swift:137–142`).

## 4. Call kinds, from the replayed machine's side

The replayed machine is the keeper's turn core. The adapter is never replayed (a reevaluation keeper is headless), so a call is classified by what the replay driver must do with it:

**A call out of the replayed machine's step** (the keeper into the adapter, K to A): `Near.read/output/exchange`, journaled and not run on replay.

| Kind | Live | Replay | Used for |
|---|---|---|---|
| **output** (void) | runs, payload journaled | not run; payload compared | frames and events handed out; notes the keeper makes of consumed inputs |
| **recorded read** | runs, value journaled | not run; value served | a value the step uses: a stale-join check, a "joins awaiting sync" flag |
| **recorded exchange** | runs (it has effects on the callee), result journaled | not run; result served | a call that has effects on the adapter and returns a value the step uses |

`runSyncPhaseInTurn` returns drafts the keeper numbers in the same turn and enqueues frames on the adapter: an output (the frames) and a read (the drafts) in one call. `admitJoiningSessionInStep`, `retireSessionInStep` and `runSettlePhaseInTurn` have the same shape. Splitting each into two calls would open a gap between the effect and its answer, which the shared segment exists to remove. That leaves Q2: a third kind, or a split. It affects four rows (7, 8, 12, 13).

**A call into the replayed machine** (the adapter into the keeper, A to K): these are not calls to be journaled by the domain. They are **keeper entries**: when one changes the keeper, it is the keeper's input and is recorded as such (`syncTurnNow`, `submitSyncStream`, `refuseNestedQuery`, a join, a leave), by the keeper's own input journal, not by the domain's call journal. A call that only reads the keeper (`recordsSyncStream`, `entryRead`) is not part of the replayed machine's step and is not journaled. The domain's job here is the entry and the guard: it enters the keeper on the shared executor, refuses re-entry (the keeper in its step), and the keeper's entry declares itself an input. This settles the issue's open Q3 (`syncTurnNow`): it is a keeper entry that runs a sync-only turn, an input, not an exchange.

A read's body must be pure. The probe does not enforce it (a read body can mutate); the real API gets a read-only view type for read bodies (A3, §8).

## 5. How it serves #612's rule

#612 requires that a synchronous cross-actor call inside a step be an output (compared, not run on replay) or a recorded environment read. With the domain API that rule is a property of the call itself, not of the adopter's discipline:

- The **recorder** hooks the domain's one seam: each `read`/`output`/`exchange` appends a journal entry keyed by label and step ordinal (P4's `journal`).
- The **replay driver** sets the domain to replay mode: a read is served, an output is compared, an exchange is served; no member's body runs, so a headless reevaluation keeper needs no adapter (today it is "never behind a transport adapter" by construction).
- A call out of the step that is not declared cannot be made (rule 2), and an entry into the keeper is its input, so a new in-step call (the adapter move, #1312/#1531) cannot be added without choosing a replay behavior. This is the "needs a place in the core to be enforced" of the issue.
- A mismatch is reported at the first differing call with both entries (P4, replay 2).

What it does not do: decide what the journal's on-disk form is, or how the recorder numbers steps. That is #612's plan; this plan gives it the seam and the three kinds.

## 6. P6: the migration census (main 2089e502)

`assumeIsolated` appears on 45 lines of `Sources/`; 15 are comments, so there are **30 code sites**. Directions: A to K is the adapter into the keeper (a keeper entry, §4), K to A is the keeper into the adapter (a call out of the step), W is a flow worker into the adapter on the shared executor, K to C is the keeper into its own core.

| # | Site (the adapter-side method; `TransportAdapter.swift` rows cite the `assumeIsolated` line) | Dir | What it does | Target |
|---|---|---|---|---|
| 1 | `TransportAdapter.swift:4608` `refuseNestedQuery` | A to K | the adapter refuses a nested entry; the keeper counts a re-entry and ends the land | keeper entry (a land-failure input) |
| 2 | `TransportAdapter.swift:4653` `syncTurnTicket` | A to K | the keeper's sync ticket | keeper entry; to check: whether taking a ticket changes keeper state (assumption) |
| 3 | `TransportAdapter.swift:4658` `syncTurnNow` | A to K | one sync-only keeper turn | keeper entry (input); settles Q3 |
| 4 | `TransportAdapter.swift:5348` `recordsSyncStream` | A to K | whether the keeper records | read of the keeper, not journaled |
| 5 | `TransportAdapter.swift:5379` `submitSyncStream` | A to K | legacy drafts submitted | keeper entry (input) |
| 6 | `TransportAdapter.swift:5530` `submitSyncStream` | A to K | clear draft submitted | keeper entry (input) |
| 7 | `TransportAdapter+LandKeeperTransport.swift:22` `admitJoiningSessionInStep` | K to A | issue table row 2: admission and clears, returned | exchange |
| 8 | `TransportAdapter+LandKeeperTransport.swift:33` `retireSessionInStep` | K to A | issue table row 3: retirement and clear drafts | exchange |
| 9 | `TransportAdapter+LandKeeperTransport.swift:42` `refusesStaleJoin` | K to A | the stale-join check | recorded read |
| 10 | `TransportAdapter+LandKeeperTransport.swift:49` `noteJoinInputsConsumed` | K to A | the join inputs' results | output |
| 11 | `TransportAdapter+LandKeeperTransport.swift:56` `hasJoinsAwaitingSync` | K to A | a flag read in the turn | recorded read |
| 12 | `TransportAdapter+LandKeeperTransport.swift:88` `runSyncPhaseInTurn` | K to A | issue table row 1: frames out, drafts back | exchange |
| 13 | `TransportAdapter+LandKeeperTransport.swift:101` `runSettlePhaseInTurn` | K to A | issue table row 4: the settle turn | exchange |
| 14–28 | `TransportAdapter+Flows.swift:45–118` (`AdapterAccess`, 15 acts, listed in the file) | W | the adapter's own state, entered from a link worker on the shared executor; `syncTurnTicket` and `syncTurnNow` continue into rows 2 and 3 | adapter-own entry: a plain `enter`, refused on re-entry; not in a keeper replay |
| 29 | `TransportAdapter+Flows.swift:630` | test | a probe for a nested entry | test hook; keeps `assumeIsolated` or moves to `enter` |
| 30 | `KeeperOwner.swift:790` `forwardSync` | K to C | the keeper's entries run on its own core | keeper-own entry (`enter`) |

**K to A calls that have no `assumeIsolated`** (the port's nonisolated members, `TransportAdapter+LandKeeperTransport.swift`, read at 2089e502; rev 0's census missed them). They share the executor by convention, not by an isolation check, and each needs a class under the domain:

| Site | What it is | Target |
|---|---|---|
| `runsSyncPhaseInTurn(of:)` / `isAttached(to:)` (`:16`, `TransportAdapter.swift:169`) | the witness: is this keeper the adapter's own | the domain identity test, `adapter.domain === keeper.domain`; it replaces the executor comparison |
| `recordsInTurnSyncFolds`, `noteInTurnSyncFold`, `noteInTurnJoinSyncTick` (`:65`, `:67`, `:71`) | the profiler's counters (`profilerCounters`) | diagnostics, not replay input: stay nonisolated, outside the call kinds |
| `closeOutputs(for:)` (`:112`) | closes the output gate on a land failure; nonisolated so it works off the executor | an output, declared; stays callable from outside the domain, so it is the one call kind that must not require the domain's isolation |
| the async port calls (`sendEventToTransport`, `onLandDestroyed`, `landDidFail`, `waitForWriterDrainForInTurnSync`) | hops, not synchronous | out of scope: they stay asynchronous |

Issue table rows not at an `assumeIsolated`:

| Issue row | Site | Target |
|---|---|---|
| Registration's entry read (B2 row A9) | `TransportAdapter+Flows.swift:387` `await keeper.entryRead(for:)` against `LandKeeper.swift:1309` | read of the keeper (§4), not journaled. Today an `await` that does not suspend because the executor is shared; "read and bind in one segment" holds by that convention. The domain's read has no `await` in it, so the invariant becomes a property of the call. |
| `isStepping` refusal | `TurnCore.swift:137–142`; adapter side `TransportAdapter.swift:4596` `refusesNestedCoreEntry` | the domain's stepping set answers "is this member in its step"; the adapter's check and the core's `isStepping` become one rule (Q1) |

Counts: 6 A to K, 7 K to A with `assumeIsolated` (4 of them exchanges), 15 W, 1 test, 1 K to C, plus the 5 nonisolated K to A members above.

## 7. Questions

For the maintainer (Main asks):

- **Q1** What a re-entry does. (a) Throw `DomainError.reentry` to the caller: P3 shows the caller can swallow it (B's body caught it, and A's step then returned normally). (b) End the land: the keeper counts the re-entry and fails the land, as `refuseNestedQuery` does today; the process continues, and the other lands are unaffected. (c) Stop the process, as the core's own refusal does. Recommendation: (b) in production, with (a) kept as the test seam; (c) takes every land down for one land's bug.
- **Q2** Call kinds: add the recorded exchange (§4), or split each of rows 7, 8, 12 and 13 into an output plus a read made with no `await` between. Recommendation: the exchange; the one-segment property is what this change protects.

Mine:

- **Q3** settled in §4: `syncTurnNow` is a keeper entry (an input), not a call kind of the domain.
- **Q4** Order. PR 2 (the primitive, no adopter) needs nothing and can merge after #546 B3-3d PR 1c as the issue says. The adopter PRs (3, 4) are cut after the adapter move (#1531), because the census changes size when it lands. Planned in §10.

## 8. What the real API must prove again

The probes use a toy `DomainHost` actor and a plain actor, not `TurnActor`/`TurnCore`. Marked **assumption** until step 1's tests run:

- **A1** The real `TurnActor` declared with the domain's executor behaves as the toy (the core's `isStepping` and the domain's stepping set agree). Tested by a test that drives a step and checks both.
- **A2** `-Xswiftc -enable-testing` release builds and the `@inlinable` step path stay specialized with the `inStep` wrapper (the unspecialized-canary test, `TurnsUnspecializedCanary.swift`, covers it).
- **A3** The read body's purity is enforceable with a read-only view.
- **A4** Windows and macOS builds of the module; P1–P4 ran on Linux 6.4.3 only (CI's rerun covers the pinned image).

## 9. Follow-ups, named

- **P5 (measurement brief, not run):** per-call overhead of `read`/`output` vs. today's `assumeIsolated`, release build on the measurement host, 6.4.3, the same-toolchain rule of CLAUDE.md. The toy has a `stepping` array append and a pointer compare per call; the real cost is what P5 measures. Not a merge gate (flow rules: a host A/B never gates a merge).
- A solutions entry if step 1 teaches something (the P1 region-isolation trap is a candidate: "`assumeIsolated` closures that capture non-`Sendable` caller state fail region isolation; make the body `@Sendable`").

## 10. Pull requests

Each is one PR with its tests; none changes behavior of a land.

- **PR 1 (this)**: the plan and probes. "Part of #1533".
- **PR 2**: `TurnDomain`, `DomainMember`, `Near` with `read`/`output` (and the exchange if Q2 says so) in `SwiftStateTurns`, the toy tests ported (P1 to P4 as `@Test`s on the real types, with mutants: re-entry check removed, replay running the body, cross-domain check removed). No adopter. Stands alone.
- **PR 3**: `LandKeeper` and `LiveLandTurns` join the domain; `LandExecutorHost` removed; census rows 30 and the keeper side of 7 to 13 move.
- **PR 4**: `TransportAdapter` joins; rows 1 to 29 move; `AdapterKeeperPort`'s `unownedExecutor` becomes `domain`. After the adapter move (#1531) or folded into it if Review prefers.
- **PR 5**: the recorder/replayer seam, with #612.

PR 3 and PR 4 are separate because 4 touches the adapter-side sites (rows 1 to 29 and the five nonisolated members) and needs its own review; PR 2 is separate because it has no adopter and can merge early.

## Probes

All ran against `2089e502` + this branch, `swiftc -swift-version 6` in the pinned Linux dev container (Swift 6.4.3, x86_64 Linux, debug); the `.out` files record the output. P1, P3 and P4 are full compiles (SIL and region isolation included); P2 runs at `-emit-sil -o /dev/null`, because `-typecheck` skips region isolation (rev 0's P2 error). P1, P3 and P4 are rerun by CI (`scripts/rerun-plan-probes.sh`, checked here in the same container: 3 passed). The prelude (the toy domain) is the same text in P1 to P4: diff them.

- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-near-call.swift`: two actors in one domain call each other in a step; compiles clean under Swift 6, no unsafe annotation; first attempt failed region isolation (§1).
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P2-no-outside-reference.swift`: must-not-compile cases. CASE1 (sync call from nonisolated code), CASE2 (a leaked handle called without `await`), CASE2b (a handle sent into a task, with `await`: `sending 'near' risks causing data races`), CASE3 (a handle stored in a member read from nonisolated code) fail; CASE0, the control, compiles. Not rerun by CI on purpose (the expected failures would read as failures); the diagnostics are in the `.out`.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P3-reentry.swift`: B calls back into A: refused with `reentry`, journal has no callback entry, set restored, sibling calls pass, cross-domain refused at run time.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P4-output-vs-read.swift`: live then two replays: reads served, outputs compared, the callee untouched (`touched=0`); a changed cart stops at its first output.
- P5: not run (§9). P6: the census above, from `grep -rn assumeIsolated Sources` and reading each site at 2089e502; 30 code sites counted by hand from that list.

**Verified** claims: §1's four bullets, §3's rules 1 to 3, the file and line of each census row (read at 2089e502). **Assumptions:** §8 A1 to A4, the call kind assigned to each census row (by reading the site, not by running it; row 2's ticket may change keeper state), and that the 15 W rows are not part of any replay (they enter the adapter's own state; the reevaluation keeper has no adapter).
