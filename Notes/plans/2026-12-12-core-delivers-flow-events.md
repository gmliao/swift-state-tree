# #1238: one routing call for the flow engine's events (#954 5d)

Status: rev 2, plan only. Issue: #1238. Umbrella: #1335 (after F3, before F4a).

Rev 2 replaces rev 1's core-level routing (option C). Review on rev 1 found two problems:
- Routing before `handle` skips each host's per-step wrapper.
- PR 1 didn't build, because the keeper is a framed host.

Rev 2 keeps the routing inside each host's `handle`, as one shared call (§3).

## 1. What exists (read at origin/main 8919214e; a worker's wrapper list at 9c9d3f5e)

`FlowHost` (`Sources/SwiftStateTurns/Flow.swift:1086`) asks each host for three builders. The engine uses them, and they stay:
- `flowResumeInput(_:)`;
- `flowTimerInput(_:at:)`;
- `flowEffect(_:_:)`, which builds the host's `Effect`.

Each host forwards the inputs back by hand: `.resume` → `flowResume`, `.timer` → `flowTimer`, `.result` → `flowResult`, and `handleLateResult` → `flowLateResult`.

**Per-step wrappers.** Only the keeper and the adapter wrap their `handle` switch:

- **Keeper** (`KeeperMachine.swift:800-816`; `Frame = KeeperFlowFrame`, KeeperFlows.swift:73):
  - a prologue: `stepBaseline` at :805, and a `coreRefusal` that returns before the defer (:806-812);
  - `defer stepEpilogue` at :816 (teardown start, wait release, join-row prune, stepped route).
  - The three engine cases (:925-940) run inside `withFlowFrame`.
  - `.result` also arms the empty-room check in the frame (F-c, `joinResultArmsEmptyRoom` → `scheduleDestroyIfNeeded`).
  - Every case ends with `flowKickInputTurns` (:939).
  - `handleLateResult` (:1458-1461) is `flowLateResult` only.
- **Adapter** (`AdapterMachine.swift:246-306`, frameless):
  - `checkLanesDrained` before the switch;
  - `drainLanes` and `releaseSettledWaits` after it, with no defer;
  - the same wrapper at :389 and :424-427.
  - Its engine cases (:279-284) do nothing else.
  - `handleLateResult` (:430-436) is `flowLateResult` inside the same wrapper.
- **Test machines** (`Tests/SwiftStateTurnsTests/Support/`):

| Machine | Engine cases | Late result |
|---|---|---|
| FlowProbeMachine | meter wrap, DEBUG cancel probe, board events (:179-270) | `flowLateResult` :281 + "late" event |
| MeteredFlowMachine | `.resume` :85, `.result` in `HostCallMeter` + `fixture.open` (:86-90) | `flowLateResult` :102 + `fixture.open` |
| PlainActMachine | `.result` :43, `.resume` :44 | `flowLateResult` :54 |
| MailStepFlowMachine | `.resume` :72, `.timer` :73 | none |
| HostWaiterMachine | `.resume` :86-87 | none |
| FramedFlowMachine | framed (`FramedFrame`); `.result`/`.resultFailed` through `inFrame("result")` (:105-116); resume and timer map to `.end` | none |
| NoBarrierFlowMachine | `.result` :40-41; resume and timer map to `.end` | none |

`flowLateResult` isn't idempotent: it counts `lateUnmatched += 1`. A second call for the same input would miscount.

## 2. Goal and non-goals

**Goal**: one shared call routes an engine event, inside the host's own step wrapper, so that:
- the forwarding is written once;
- a framed host lends its frame in one place;
- `flowLateResult` has one caller.

**Not goals**:
- core-level routing, which skips the wrappers (rev 1, NOT GO);
- removing the builders: the engine needs `flowEffect` to build an `M.Effect`;
- the record format, the mailbox, and the order of an engine event against the host's inputs.

Every engine event stays an `M.Input` on the core's queue, as today.

## 3. Design

**3.1 `FlowEvent` and `flowEvent(of:)`.**
- `package enum FlowEvent { case resume(FlowInstanceID), timer(FlowInstanceID, at: TurnInstant), result(FlowSeam, Result<any FlowValue, any Error>) }`.
- `FlowHost` gets the requirement `static func flowEvent(of input: Input) -> FlowEvent?`, the inverse of the input builders. It has no default, so every host writes it in PR 1.
- A host whose builders map resume or timer to another input (`.end`, `.noop`) maps that input to nil. For those hosts the input never was an engine event.

**3.2 The routing calls.** These are extension members the host calls, not requirements, so no witness rule is involved (rev 1's P1 isn't needed any more).
- `mutating func flowRoute(_ input: Input, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult?`:
  - it runs the event's engine entry with the host's frame and returns that entry's result;
  - it returns `nil` for a host input.
  - A framed host reads the result's handoffs: the keeper's frame closure returns the entry, and its step reads `result.handoffs` (KeeperMachine.swift ~:2513); `FramedFlowMachine` answers its handoffs too (Review on rev 2).
- `mutating func flowRoute(_ input: Input, _ turn: inout Turn<Self>) -> Bool`, in `extension FlowHost where Frame == FlowNoFrame`: the frameless form. The frameless entries return nothing, so it answers only whether the input was the engine's.
- `mutating func flowRouteLate(_ input: Input) -> Bool`:
  - it calls `flowLateResult` for a result input and returns `true`;
  - for any other input it returns `false`;
  - it becomes `flowLateResult`'s only caller.

**3.3 Where each host calls it.** Each call sits inside the host's wrapper, as a case of its switch:
- Adapter: `case .result, .resume, .timer: _ = flowRoute(input, &turn)`, and `_ = flowRouteLate(input)` in `handleLateResult`. P3 measured this shape.
- Keeper: the `.flowStep` case becomes `withFlowFrame(behavior, store) { m, frame in … }`. Inside the frame:
  - `flowRoute(input, &frame, &turn)`;
  - then, for a result, the F-c arm.
  - After the frame, `flowKickInputTurns`, as today.
  - The prologue, the refusal and the `stepEpilogue` defer don't move.
- Test machines: their own work stays in their case, around the call:
  - the meter wrap and the cancel probe around `flowRoute`;
  - the board events after it;
  - `FramedFlowMachine`'s `inFrame`;
  - the late events after `flowRouteLate`.

**3.4 Landing order.**
- This plan doesn't touch `LiveLandTurns.perform`. Rev 1's `flowPerform` is dropped, so this plan has no overlap with #1154 PR 2's `.filing` park in perform's `.flow` branch.
- F4a writes the leave flow's events through `flowRoute` (#1335 §3).

## 4. Pull requests

1. **One PR** (full track: turn core and keeper). It contains:
   - `FlowEvent`, the `flowEvent(of:)` requirement, `flowRoute` (both forms) and `flowRouteLate`;
   - every host's `flowEvent(of:)`, and its engine cases and `handleLateResult` moved onto the calls (the keeper, the adapter and the seven test machines);
   - the release-build cost check (§5).
   - It builds at every commit, because `flowEvent(of:)` lands together with every host's implementation.
2. **A lint** (light), which forbids, in `Sources/` and `Tests/`:
   - a direct `flowResume(`, `flowTimer(` or `flowResult(` call outside `flowRoute`;
   - a `flowLateResult(` call outside `flowRouteLate`;
   - a `default:` in a `FlowHost`'s `handle`. The guarantee that no engine case is forgotten is the switch's exhaustiveness, and a `default:` would hide a forgotten case;
   - each with a twin in `TurnRulesLintTests`.
   - Direct calls in engine tests that drive the engine without a host stay, with the lint's allow marker and a reason.

## 5. Tests

- Every flow suite and host suite passes unchanged through the calls. P3 already shows this for the adapter.
- New rows:
  - a round trip for each host: `flowEvent(of: flowResumeInput(id))` is `.resume(id)` and `flowEvent(of: flowTimerInput(id, at: t))` is `.timer(id, at: t)`, or nil for a host that maps them to another input; a `.result` input maps back to its seam;
  - a late result counts `lateUnmatched` once, through `flowRouteLate` (`lateUnmatched == 0` after a matched late result on `FlowProbeMachine`'s late rows);
  - the keeper: a result routed in its frame arms the empty-room check, and the epilogue still runs (`KeeperJoinFlowTests`' resolver-failure row, plus the census's stepped route).
- **Cost**: a release-build `swift run -c release` of `TurnsAdopterProbe`'s shapes, before and after, built with the same toolchain on the Mac. It is a check that the extra `flowEvent(of:)` switch costs nothing measurable on a step, not a host A/B.

## Probes

- `Notes/plans/probes/2026-12-12-core-delivers-flow-events/P1-default-witness.swift`: rev 1's question, kept as a record. Rev 2 needs no witness rule, since the routing calls are extension members the host calls.
- `Notes/plans/probes/2026-12-12-core-delivers-flow-events/P2-probe-machine-routed.md`: rev 1's core-level routing on `FlowProbeMachine`: flow suites 224, all of `SwiftStateTurnsTests` 648. It is superseded by P3's shape, and is kept for its findings: the frameless form only compiles in the constrained extension, and `flowLateResult` belongs to one caller.
- `Notes/plans/probes/2026-12-12-core-delivers-flow-events/P3-adapter-route.md`: rev 2's shape on the adapter, the host with a per-step wrapper. Its three cases call `flowRoute` and its late path calls `flowRouteLate`, inside `checkLanesDrained` / `drainLanes` / `releaseSettledWaits`.
  - Green: all of `SwiftStateTreeTransportTests` (1290 tests; 4 known issues, main's own).
  - Red variant, where `flowEvent(of:)` returns nil: 1062 failures within 600 s. So the suites exercise the route.

Rev 2 fold-in, after GO:
Probes: none — wording only. The framed `flowRoute` returns the engine entries' existing `FlowEntryResult` (Flow.swift:1491), which P3's patch already discarded with `_ =`; the `default:` lint adds no design claim.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
