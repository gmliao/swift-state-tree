# Bound work inside one turn-core entry (#1088)

Revision 0.3, deferred (maintainer, 2026-12-16): decisions open until picked up before the public release. Source locations refer to ca33e7d64. The failure is a machine producing an unbounded chain of **completed** steps in one synchronous entry. A timer, cancellation or close waiting on that executor cannot interrupt it. A step that never returns needs separate supervision. The job-to-job paths of #1076 are outside this change.

## Three decisions for the maintainer

1. **What should happen when one request keeps generating work?** I recommend first logging how many steps valid requests take without interrupting them, then stopping the process only when a request exceeds a limit well above the measured maximum. If other lands must stay online, choose the more expensive single-land shutdown in PR 2 instead.
2. **Must replay independently verify why work stopped?** During the measurement freeze, I recommend counting only while the service runs and logging a stop marker, so replay reports the decision as “unverifiable.” Independent verification would require changing the frozen recording format to save the limit and identify which request caused each step.
3. **Should other work get a turn before that limit?** I recommend keeping today's ordering for now. Sharing time helps responsiveness, but it changes when a close can run and adds ordering information to replay.

## Which failure policy applies?

A core invariant and a land failure have different owners. The 20 explicit `fatalError` calls with TurnCore or TurnActor messages under Sources/SwiftStateTurns are listed below. They reject invalid configurations, illegal borrows or impossible protocol states. None demonstrates that a large step count by itself is a programming error.

| File and lines | Existing process-stop conditions |
|---|---|
| TurnCore.swift:483, 484, 485 | Reference machine, negative queue limit, release allowance below one |
| TurnCore.swift:569, 626, 633 | Read during write, late replay setup, divergence without a handler |
| TurnCore.swift:677, 678, 745, 747 | Enter step during write or read, query during write or read |
| TurnActor.swift:74, 175, 191, 203 | Cancelling replay call, post or credit reservation without a mailbox, test post without a mailbox |
| TurnActor.swift:273, 342, 937 | Entry mail take inside segment, finishing replay under borrow or segment, negative quiescence limit |
| Barrier.swift:273, 286, 290 | Replay wait, duplicate wait, wait after staging a reply |

For completeness the other 23 literal calls in the same module have different messages. They are TurnMailbox.swift:56, 57, 122 (capacity and credit), FlowTripwire.swift:25, 62 (decision boundaries), FlowBuilder.swift:267, 530, 836, 837, 839, 841, 843, 844, 847, 944 (gate, payload and definition contracts), Flow.swift:342, 1116, 1578, 2405, 2451, 3224, 3227 (host, test mode, teardown, commit and request contracts), and TurnDiagnostics.swift:106 (configured specialization diagnostic). This inventory counts source sites, including conditional and test code.

For a failed land, SwiftStateTree/Runtime/KeeperMachine.swift:1263–1286 notes the first failure or queues its input, :894–896 applies the input and :3340–3356 requests teardown once. SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift:116–126 closes that land's sessions with 4016. The host detaches it and skips user OnLeave for a failed land. Other lands continue. This is the precedent for any limit a supported user workload can trigger.

### Reachability from a land

Scope this conclusion to ordinary Rules, handlers and resolvers on the live keeper. A custom TurnMachine, transport implementation or arbitrary code that blocks inside a callback is outside that boundary. Locations below are under Sources/SwiftStateTree.

| Shape | Necessary edge and where it ends |
|---|---|
| selfSend | Runtime/KeeperMachine.swift:683–693 defines the output vocabulary. Runtime/LiveLandTurns.swift:611–658 sends synchronously only for `.drainStarting` without a hold. Runtime/KeeperMachine.swift:3253–3267 and :3295–3297 guard and set `drainRequested` before emitting it. The successor at :1132–1146 starts the drain once. Failure teardown uses a task instead. There is a self-send, but no repeatable edge. |
| selfQuery | The same flush never calls query. The sync facade checks for reentry before calling query (Runtime/KeeperOwner.swift:48–71, 103–132). The typed answers in Runtime/KeeperMachine.swift:1860–1985 cannot install a new flush callback. Land/LandContext.swift:232–253 emits events or requests sync through a scoped output handler. Neither is a KeeperOutput asking another question. |
| abandonLoop | Runtime/KeeperMachine.swift:1340–1364 gives a flow first refusal, otherwise ends a tracked sync follow-up or returns. It removes that record at :2305–2306. SwiftStateTurns/Flow.swift:1927–1976 retires a closed request or routes failure through a framework definition. Runtime/KeeperFlows.swift:87–99 selects those definitions (KeeperJoinFlow.swift:12–14, KeeperLeaveFlow.swift:16–19, KeeperDrainFlow.swift:19–20, KeeperInitializationFlow.swift:28–29). A resolver supplies data, never a Turn, request key or handleAbandoned override. It cannot install the probe's restart, arm and end cycle. |

The apparent escape through `LandContext.serverInputs` is asynchronous (Land/ServerInput.swift:79, Runtime/LandKeeper.swift:1131–1134, Runtime/KeeperOwner.swift:411–424). A result enters via the owner's admission query or a call, outside the synchronous handler. Resolver execution similarly leaves the step (Runtime/LiveLandTurns.swift:662–675). A user can generate more **entries** this way, which is #1076 territory. This analysis excludes the three specific loops, not every conceivable source of many steps. The supported API supplies no universal bound on valid work. Measure it before choosing the limit, and repeat that measurement when workload limits or machine behavior change.

## What to count

Use 1,048,576 machine steps as a measurement reference only. Choose the inclusive enforcement limit N after Phase 0. Completing exactly N with no successor is legal. Refuse the attempted N+1 before it changes the machine. Count work, never elapsed time. A dispatch ordinal is unsuitable because an entry boundary can increment it without a step and mail can step without incrementing it.

Paths below are relative to Sources/SwiftStateTurns unless qualified.

The existing caps cover specific work. `mailBudget` takes mailbox capacity per live entry (TurnActor.swift:145, 296–297). `maxReleasesPerBatch` limits parked releases per segment (:1005, 1034–1055). `maxFiresPerWake` admits 64 live deadlines per wake (TurnCore.swift:506 and TurnActor.swift:614–617). None bounds repeated deferred sends, nested answers or abandonment. The proposed step count spans those paths as well as capped work.

- Put a remaining count next to `inSegment` in TurnCore.swift:158. Select the logical root in TurnActor.swift:135–146 before taking mail. Initialize its count only on the first admission. A slicing continuation restores the inherited count. Only the full recording option below restores counts in replay. A single entry can run a products-first segment at :265–283 and then its own work. Resetting at runSegment would buy another allowance. Audit timer wake collection (:614–634) and deadline firing (:679–734) separately. Repeated beginEntry calls inside a synchronous host loop are separate logical entries, not a bound on that host loop.
- Charge the common step prologue at TurnCore.swift:676–683 before the write borrow. It covers normal, stale, abandoned, mail and answer steps (:710–750) and Barrier.swift:441–444. For a recoverable refusal reserve the step **before** taking ownership of its input or advancing its ordinal. A check in enterStep alone is too late for recovery. Keep the charge in one place, with an assertion that the reservation is consumed exactly once. Count a parked input on execution, never on enqueue.
- The driver is TurnActor.swift:991–1068. After products, it takes mail, abandonment, wait endings, deferred sends, parked releases and due follow-ups in that order. A flush self-send queues at :399–406 and runs at :1027–1032. An abandonment steps at :1015–1021. The release cap at :1034 only governs parked releases.
- A flush self-query at :121–126 takes an answer synchronously. It skips beginEntry inside the segment and can emit the next output on every pass through drainProducts (:1113–1122). The outer loop may never regain control. Check the query itself, including multiple calls in one flush. Mail also drains products at :296–303. Never suspend a write borrow, split validate from apply, or separate a commit from effects and reply (handler principles 2, 6 and 7).
- Across cores sharing an executor (TurnDomain.swift:4–11), distinguish an external root from a nested synchronous call. Propagate a scoped root budget through synchronous host calls and restore the previous context on return. A fresh counter on each A → B → A hop cannot bound recursion. Do not let a child task inherit a live mutable counter. A very deep native call stack can still exhaust before N. Use a separate small nesting guard or reject unsupported cycles at the call boundary.

## Replay and the reset point

**Step counting is deterministic given the same charged steps, reset points and N. Today's replay does not preserve all three.** In TurnActor.swift:241–251 a physical wake calls beginEntry live but returns early in replay. Live mail consumes the entry allowance at :290–303. The record stores `.before(step:index:)` and served time. Replay at :317–331 consumes every matching staged item without charging mailBudget. The final :338–346 call begins one more entry. Submission (:399–417), query (:121–126) and continuation (:805–831) can create entries independently of these keys.

P4 recorded a 20-mail chain with capacity eight. Live steps per entry were **[1, 9, 8, 4]** and replay's were **[1, 21, 0]**. The machine logs and step totals agreed. A naive physical reset with N = 10 would accept the live run and trip only in replay. This is a counterexample to identical grouping, not a proposal to limit self-mail (#1076).

### What belongs to one request?

A logical root is the request that started a chain of work. Assign it at external admission. Synchronous sends, answers, abandonment and their descendants inherit the current root. A continuation created solely by slicing keeps it too. A distinct external admission, worker return, scheduled timer or normal #1076 job starts fresh. When different roots share an entry, restore each count on return and retire it after its last descendant. A single counter reset at beginEntry cannot do this.

**Mail posted by the root's own flush starts a fresh root at hand-out**, even if the current entry takes it immediately (TurnActor.swift:174–185, 296–303, 320–328). The post crosses the mailbox boundary. Its live chain already spends mailBudget and hands back the executor when that runs out. This keeps self-mail in #1076 path D and synchronous self-send in #1088 path E. Synchronous work generated by a mail handler counts against that mail's root. With N = 10, P4's 20 separate mail deliveries should not trip the limit under either grouping.

### Two recording options

The measurement rounds freeze the record format. Sources/SwiftStateTree/Runtime/ReevaluationRecordLog.swift:23–29 defines the 3.5 preamble, :57–95 defines the header, turn and footer fields and :275–282 checks reader compatibility.

**Live only (recommended for PR 1).** Count in memory, keeping ownership on deferred work. Phase 0 logs observations only. In Phase 1 write a best-effort terminal marker to the host diagnostic log before stopping, with recording correlation ID, limit, root, count and step kind. Keep it outside the frozen file. No new header, per-step bytes or reader migration. Replay can verify the surviving state prefix and display the marker if available, but must report the budget verdict as **unverifiable** even when the marker exists. A lost marker is not evidence of success.

**Full replay (after the freeze).** This is a record-format change. Version the format, save N, counting-rule version and policy in the header, and persist the root ID for every charged item and mail hand-out. Record enough step and terminal ordering to compare the attempted N+1 under different job schedules. This adds recording work and storage proportional to charged items, reader and writer changes, migration tests and a new measurement baseline. Include these in PR 1 only if independent verification is required and the freeze is lifted. Replay derives the trip from the complete charged sequence and assignments. For missing inputs, truncated traces or older records without assignments, return **unverifiable**.

Core mail replay differs from land reevaluation. SwiftStateTree/Runtime/LandKeeper+ReplayLegacy.swift:311–345 groups by input sequence and pass ordinal, and :782–810 processes pending actions or recorded passes and honors replayFailureEnd. It does not run every live driver step. Until the record reproduces those steps, use an explicit terminal marker for the land failure and verify the available state prefix separately. A process stop cannot guarantee that marker reaches storage.

## Options

### a1. Halt the offending core and fail its land

Add an absorbing halted state, first reason, root context and a host failure callback. Check before dispatch at TurnActor.swift:1013–1064, :296 and :320 (live and staged mail), :124 (query) and the direct admission and completion sites. Stop scheduling successors. At the first safe unwind, cancel owned workers and sleepers, discard unstarted work, close mailbox wake ownership (:1079–1103), and complete outstanding calls and settle waiters exactly once. All later submissions and wakes must observe the halt. Do not drive the offending machine's abandonment or wait hooks to clean it up.

A synchronous query returns an arbitrary `M.Answer`. There is no universal refusal value. Add a fallible internal query boundary and migrate cross-core hosts before enabling a1. If B fails while A holds a keeper frame, report through A's out-of-borrow sentinel, even if B is an adapter. Preserve the first reason, increment the violation count and close the attached gate once (SwiftStateTree/Runtime/KeeperModel.swift:403–445). Give budget exhaustion its own reason. The host must abort the pending decision, then use the late check in KeeperTurnFrame.swift:22–55 and LandKeeper.swift:5573 to apply failure after the borrow. A bare return from B leaves A able to commit. An already halted keeper needs an external owner to end the land and signal drain completion.

Preserve fixed answers before failing unresolved callers. Reuse the publication order at TurnActor.swift:1123–1147 and take the first fixed barrier answers from settling, releasing and released (:1217–1243). Deduplicate by caller, remove the waiter before resuming, and never overwrite success with a generic closed error. Normal barrier publication owes a hook. Define a terminal path that publishes fixed results without running arbitrary hooks, and prevent new output from restarting the loop.

If only a helper halted, a healthy keeper can attempt its normal failure drain. If the keeper halted, it cannot run leave, destroy or finalize steps (LandKeeper.swift:6955–7010). Treat the record as an incomplete prefix, never promise a final record. Apply the selected recording option above. A complete root trace reproduces the cutoff. If only the land prefix survives, use the terminal marker when available.

### a2. Stop the process at the first over-budget step

Use the same counter with a package-internal policy switch and a nonreturning failure branch immediately before the borrow at TurnCore.swift:676–679. Include machine type, entry, step kind and limit in a bounded diagnostic. No new public API. Avoid calling the machine to describe its state. Do not compile the guard out of optimized builds.

This works inside a nested query without synthesizing an answer. No sentinel unwind, staged reply delivery or cleanup is guaranteed. The process loses unrelated lands as well as the offender. Only previously durable record prefixes survive. Only the full recording option with a complete trace can reproduce the cutoff, but a final record and leave or destroy hooks cannot be promised. A supervisor can restart a process but cannot reconstruct missing commits. Choose this only with explicit approval of that failure domain. No process-stop experiment is part of this plan.

### c. Resume the remainder at the head

After a small quantum Q, keep the next item at the head of its existing queue, coalesce a continuation via TurnActor.swift:835–840 and leave through :1069–1110. Resume through ownJob (:217–230) and continueBatch (:805–832). Preserve FIFO within each class and the driver's ordering across classes. No second list of displaced inputs. The code has multiple work lists, not one universal FIFO. A Swift actor job cannot be inserted at the head of the executor. External calls can arrive first and submit currently admits them directly (:408–417). A production version must route new normal submissions behind older work, retain scope stamps, and admit bounded control work including close. Strict priority for an infinite remainder otherwise starves the very close we want to run.

Keep the continuation counted as busy through settlement. Carry the release allowance, follow-up snapshot, mailbox close obligation and logical clock across a split. A fresh job must not promote afterBatch work ahead of the old tail. Flush committed effects and publish staged replies before yielding. A generic synchronous query cannot yield halfway through its caller. Finish it and defer only a subsequent explicitly resumable command. For selfQuery this requires representing the next flush-driven query as work, or an API change. Never defer arbitrary committed output behind another admission. A nested caller must still receive its answer synchronously or use a negotiated failure path and the sentinel from a1.

A yield changes observable order when a deadline, cancellation or mail arrives. Existing mail keys and served times (:150–162, :296–303, :317–331) do not encode a scheduler choice. Either isolate the logical entry from new decisions or record boundary, served time and admitted control order, then replay those choices independent of job timing. With a finite chain and a serviced close, normal record finalization and leave/destroy remain available. A nonterminating chain keeps consuming CPU and may never drain.

### c plus a tripwire

Combine the slice check above with a separate logical count at TurnCore.swift:676. Carry the root identity and cumulative charge across continuation jobs, including work consumed by an intervening entry. Reset only when the root's descendants are exhausted. Keep unrelated work on its own account. A per-job reset makes a tripwire with N greater than Q unreachable. Tag queued work if roots mix. Check the hard limit before the next slice dispatch or nested query, even when Q divides N exactly.

Before a trip, use c's reply, scheduling and replay rules. On a trip use a1's sentinel and fixed-answer path or a2's process policy, with the same hook and record losses. Record the root and slice boundaries for replay. A counting-only hit is diagnostic, never containment. This combination adds both policy costs and is justified only if legitimate long chains need responsiveness below N.

## Phase 0 measurement plan

Count and log only. No refusal, termination, scheduling change or record-format edit. Instrument the common prologue in TurnCore.swift:676 and the root boundaries above. Keep a per-core high-water mark and a histogram by workload, machine and step kind. Capture the largest root's initiating operation, total steps, breakdown by kind, peak pending work, configuration, load size and run ID. Sample a still-running root at increasing milestones so a stuck chain need not finish to be visible. Export summaries outside the step. Separate bounded synthetic loops from the valid workload maximum.

| Workload | Where to measure | Largest valid cases to include |
|---|---|---|
| Initialization | KeeperMachine.swift:2077–2134 and KeeperInitializationFlow.swift | Cold start, full resolver sets, queued joins, initialization refusal and cleanup |
| Teardown | KeeperMachine.swift:3253–3297, 3340–3356 and KeeperDrainFlow.swift | Populated land with outstanding actions, joins, timers and waits, normal shutdown and failure drain |
| Barrier releases | Barrier.swift:324–391, 441–444 and TurnActor.swift:1023–1057 | Largest supported simultaneous release, cancellation and expiry batches, including work generated by each hook |
| Benchmarks | Sources/KeeperStepBench, TurnsBench, TurnsMailboxBench and SwiftStateTreeBenchmarks | Highest supported player and queue sizes, mailbox on and off, largest valid batches. Report count and instrumentation cost separately. |
| End to end | Tools/CLI/test-e2e-ci.sh and the game-inclusive CLI suite | All four encodings, joins, takeover, reconnect, disconnect, sync and shutdown on Demo and GameDemo |

Repeat at supported load limits. Publish the maximum completed valid root per workload and the overall maximum M, with any incomplete run called out. Investigate outliers and incomplete runs before enabling enforcement. A sample maximum is not a proof of an upper bound.

## Ranked options after measurement

1. **Phase 1 — a2.** Use a pre-borrow process stop with N well above M. Document the margin and growth assumptions, rerun the workload matrix with the proposed threshold and require zero valid trips. The three loops are machine faults, and a process stop avoids manufacturing a synchronous answer. The remaining cost is that a false positive stops every land. Require a restart plan.
2. **a1 only if isolation is required.** Budget PR 2's fallible query migration, external teardown and terminal reply handling before enforcement. Keep Phase 0 observation in place until this work is ready.
3. **c plus a tripwire** only for a measured need to interleave long but valid chains. Budget by logical root, specify the replay protocol first and retain the hard ceiling.
4. **c alone** can share executor time. It does not establish termination or protect the cost of unbounded work.

## Testing the policy

1. Add a package-only DEBUG observer configured on the test core, with a small injectable positive N (for example 3). On an attempted overrun record root, kind, ordinal, limit and first reason. In finite fixtures allow the attempt to continue solely to inspect the observation. Assert no hit at N−1 or N, one hit on N+1 and no duplicate report. Keep this override out of release and isolate it per test. This checks detection, not enforcement.
2. In Linux cloud jobs run one isolated Swift Testing exit case per supported enforcement policy using `#expect(processExitsWith:)`. For a2 run the real stopping action in the child and check abnormal termination plus the budget diagnostic. Do not put a post-trip assertion in the child. For a1 require a normal child exit after checking that only the failed land stops and a sibling still answers. Exercise debug and optimized production paths. No local exit probes.
3. On the measurement host use the release perf-instructions gate against the parent, identical toolchain, inputs and warmup. Compare retired user instructions per operation for ordinary emit and call, mailbox on and off, including machines that never approach N. Apply the gate's existing thresholds and report time separately. P1–P3 are debug observations only.

## Acceptance before shipping

- Test N−1, N and attempted N+1 for every step kind. Exact N must drain a staged final reply without tripping. Verify each mail starts fresh and its synchronous children inherit its count. At N = 10 require no live trip on P4, an unverifiable verdict for live-only replay and no trip with full replay. Verify a query-only flush cannot skip the check. Never charge an empty wake or a read.
- Exercise two cores sharing a domain. Hold the keeper frame, exhaust the callee and require either the approved terminal action or exactly one sentinel failure, gate closure and no subsequent commit. Exercise fallback failure while already draining.
- For a1, arrange a normal reply, a fixed barrier answer, an unanswered waiter and a late completion. Require exactly one publication of each fixed result, one failure of the unresolved waiter, no resurrected worker and an explicit incomplete record when the keeper is lost.
- For c, assert FIFO and close eligibility with a queued competitor, concurrent mail and scoped cancellation. Compare replay with a different scheduling order and verify the same terminal ordinal, clock and outputs. Include completion of a finite chain at Q and Q+1.
- Run the Phase 0 matrix before fixing N. At a slice boundary, prove every retained class still has a wake, including due follow-ups behind a capped release. Keep diagnostic and specialization checks in the normal performance gate. The debug probe below cannot set a regression threshold.

## Pull requests

| PR | One commit | Reason for grouping |
|---|---|---|
| 0 | Count and log live roots, exercise the Phase 0 matrix and publish the maximum and cost. | Measurement blocks setting N. No recording changes. |
| 1 | Enforce the measured limit with E/E2/E3, boundary, nested-call and performance tests and package documentation. Default to a live diagnostic marker and unverifiable replay. | Policy decision after PR 0. Full replay would expand this commit to include the versioned format, root trace and compatibility tests after the freeze. |
| 2, only if isolation replaces a2 | Migrate synchronous host queries and implement sentinel propagation, terminal waiter publication, external drain and incomplete-record assertions together. | Large cross-module change. Required before enabling a1. If a2 is declined, land this prerequisite before activating the guard in PR 1. |
| 3, only if scheduling is requested | Implement slice-aware ordering, continuation accounting and versioned replay with differential tests. | Separately reviewable change to scheduling and the record contract. |

## Probes

The commands and raw test and benchmark output are in the paired files below. Each run used a debug build of the same base. P1–P3 describe cumulative throwaway modifications. P4 starts independently from the unmodified driver. No stop, signal or crash experiment was run.

Probes: none — status update (rev 0.3 deferred).

- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P1-baseline.md — all three shapes exhaust the fixture cap on main. See [raw output](probes/2026-12-16-1088-entry-step-budget/P1-baseline.out).
- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P2-slices.md — another actor job runs in all three cases and the original final-count assertion stays red. See [raw output](probes/2026-12-16-1088-entry-step-budget/P2-slices.out).
- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P3-count.md — carrying the count across slices detects each overrun once without stopping it. See [raw output](probes/2026-12-16-1088-entry-step-budget/P3-count.out).
- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P4-replay.md — the same 22 steps have different entry boundaries live and in replay. See [raw output](probes/2026-12-16-1088-entry-step-budget/P4-replay.out).

Revision 0.3 uses Notes/plans/probes/2026-12-16-1088-entry-step-budget/P4-replay.out to distinguish physical grouping from attribution. The N = 10 verdict above is a proposed acceptance criterion. P4 measured grouping only.

### Reading the experiment

The original test waits for the start reply, then reads the **final** count. It never submits competing work. On main that count is one entry's work. After slicing, its diagnostic still says “one entry” but the number spans 268 continuations and the original entry. The 1,100,000 total remains above N for both variants. The counting probe records a hit on attempted step 1,048,577 and deliberately continues.

A separate observer waits for the first output, then reads the same actor before the 150,000-step control chain replies. It neither cancels nor stops the chain. A read strictly between zero and the cap proves a competing job ran. It does not prove bounded latency, progress for a queued input or the ability to destroy the land.

| Shape | Main total | c observer | c + count observer | Hits on long chain |
|---|---:|---:|---:|---:|
| selfSend | 1,100,000 | 4096 | 4096 | 1 |
| selfQuery | 1,100,000 | 4096 | 4096 | 1 |
| abandonLoop | 1,100,000 | 4096 | 4096 | 1 |

The probe leaves a queued input, an abandonment or the next flush output at the head of its original buffer. It schedules the existing continuation and reaches the normal epilogue. In this fixture a pending output is only the next chain command. Returning early from an arbitrary production flush could delay a committed effect or a reply. The counting variant infers an unfinished root from nonempty buffers, valid only for these isolated chains. Neither shortcut is a general scheduler.

### Debug cost

Each command ran `swift run TurnsMailboxBench all both 100000`. Each measured operation enters one machine step (MailboxBenchMachines.swift:25–34, 60–63 and the mailbox-off twin). Times include the surrounding send or async call. The benchmark truncates mailboxoff to mailboxo. Values are ns per operation, one sample per cell. Deltas are relative to main.

| Cell | Main | c | Δ c | c + count | Δ combined |
|---|---:|---:|---:|---:|---:|
| Emit with mailbox | 3134.3 | 3005.3 | -129.0 | 3158.4 | +24.1 |
| Emit without mailbox | 2665.6 | 2773.8 | +108.2 | 2809.0 | +143.4 |
| Call with mailbox | 3750.4 | 3946.1 | +195.7 | 3985.2 | +234.8 |
| Call without mailbox | 3477.3 | 3716.1 | +238.8 | 3714.6 | +237.3 |

These are short entries. They exercise bookkeeping without a spill, excluding continuation scheduling cost. The debug harness explicitly warns against comparing these numbers as performance gates. Noise, actor hops and debug checks are included. No inference about release overhead or a safe production threshold follows.

## Sources read

| Path or ref | What it says | How it changed this revision |
|---|---|---|
| Notes/solutions/README.md and the search for turn-core loops, budgets, fairness, #1076, #1093 and #1088 | The index connects scheduling, cost and failure cases. | Used the specific lessons below to check the proposed stopping point. |
| Notes/solutions/2026-11-20-a-budget-break-strands-the-work-kinds-after-it.md and 2026-12-14-mail-step-input-overtakes-the-entry.md | A break can lose later work classes. Mail can produce work before the entry's own input. | Account for the full driver order and test that each retained class wakes. |
| Notes/solutions/2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md | Repeated work can consume a pool thread even when each worker returns. | Separate worker fairness from synchronous containment. |
| Notes/solutions/2026-11-18-a-fatalerror-in-a-casts-fallback-is-reachable-from-type-erased-data.md | A supposed invariant failure can be reached through a payload. | Require the fan-out check before a process policy. |
| Notes/solutions/2026-11-21-a-feature-path-in-the-driver-costs-machines-that-do-not-use-it.md and Notes/plans/2026-11-13-off-path-instruction-gate.md | Even an idle check can add instructions to ordinary steps. | Require release instruction counts on unaffected cells. |
| Notes/design/handler-principles.md §§2, 3, 6–7 | Validation, apply and committed effects stay together. Resolution runs outside. | Do not cut inside a handler or defer committed output. |
| Notes/design/cross-actor-turn-principles.md §§3–8 | Preserve generations, ordering, cleanup ownership, wakeups and first failure. | Keep a single terminal owner and protect fixed replies across a nested failure. |
| #1076, #1086 and Notes/plans/2026-12-05-core-fairness-beyond-workers.md §§2–3 | Job yields cover A–D. E loops inside the driver. | Charge the common step and the inner answer path. Keep scheduled jobs separate. |
| #1093 and Notes/plans/2026-12-05-mailbox-scheduled-state.md | A live consumer owns the closing check. Replay does not schedule the same wakes. | Reused the existing replay chain for P4 and required recorded reset points. |
| #1088 and #1620 review S1–S3, N1–N2 | The halt must respect the sentinel and fixed answers. Policy depends on who can trigger it. | Moved the decisions first, corrected replay and separated diagnostic and exit tests. |
| Issue history via git log, eefa474a7, 439dd4cf7, 4a40bfb33, 1ef748cbe | The fairness and mailbox plans shipped as distinct scheduling changes. | Do not use the job-yield counter as the entry limit. |
| TurnActor.swift driver history via git log -L, 546db40e8, 63f3db182, 76e550dfe, 3ab0e0202, 241eef121, b2cc440d3, 5b413d507 | The driver gained follow-ups, a shared continuation, mail, barriers, worker cancellation and admission stamps. | Preserve the existing continuation and require cancellation and stamp tests for slicing. |
| Erlang reductions, Akka throughput and Tokio cooperative budgets (general knowledge) | Each gives other work an opportunity to run at a scheduling boundary. | Test competing progress separately from termination. |
| Roblox script timeout, Redis lua-time-limit and SCRIPT KILL, PostgreSQL statement timeout (general knowledge) | A script or statement can be the unit of containment. Redis distinguishes a busy script from a safe kill. | Treat detection, permission to stop and failure scope as separate decisions. |
| #1620 review of revision 0.2, T1 and T2 | Measurement freezes the current recording format. Valid work has no established maximum. | Split observation from enforcement and price independent verification separately. |
| #1076 maintainer scope comment and #1620 U1 | Flush-posted mail is path D. Synchronous send, query and abandonment are path E. | Start a new root on mail delivery, including mail taken before the current entry returns. |
| Sources/SwiftStateTree/Runtime/ReevaluationRecordLog.swift:23–29, 57–95, 275–282 | The 3.5 framing and reader checks lack a per-step attribution field. | Place the live marker in diagnostics and defer new record bytes until the freeze ends. |
