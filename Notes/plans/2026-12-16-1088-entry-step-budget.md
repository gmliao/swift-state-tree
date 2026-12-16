# Bound work inside one turn-core entry (#1088)

Open decision, 2026-12-16. Source locations refer to ca33e7d64. The failure is a machine producing an unbounded chain of **completed** steps in one synchronous entry. A timer, cancellation or close waiting on that executor cannot interrupt it. A step that never returns needs separate supervision. The job-to-job paths of #1076 are outside this change.

## What to count

Use a draft inclusive limit of 1,048,576 machine steps. Completing exactly N with no successor is legal. Refuse the attempted N+1 before it changes the machine. Count work, never elapsed time. A dispatch ordinal is unsuitable because an entry boundary can increment it without a step and mail can step without incrementing it.

Paths below are relative to Sources/SwiftStateTurns unless qualified.

- Put a remaining count next to `inSegment` in TurnCore.swift:158. Initialize it in TurnActor.swift:135–146 before taking mail. A single entry can run a products-first segment at :265–283 and then its own work. Resetting at runSegment would buy another allowance. Audit timer wake collection (:614–634) and deadline firing (:679–734) separately. Repeated beginEntry calls inside a synchronous host loop are separate logical entries, not a bound on that host loop.
- Charge the common step prologue at TurnCore.swift:676–683 before the write borrow. It covers normal, stale, abandoned, mail and answer steps (:710–750) and Barrier.swift:441–444. For a recoverable refusal reserve the step **before** taking ownership of its input or advancing its ordinal. A check in enterStep alone is too late for recovery. Keep the charge in one place, with an assertion that the reservation is consumed exactly once. Count a parked input on execution, never on enqueue.
- The driver is TurnActor.swift:991–1068. After products, it takes mail, abandonment, wait endings, deferred sends, parked releases and due follow-ups in that order. A flush self-send queues at :399–406 and runs at :1027–1032. An abandonment steps at :1015–1021. The release cap at :1034 only governs parked releases.
- A flush self-query at :121–126 takes an answer synchronously. It skips beginEntry inside the segment and can emit the next output on every pass through drainProducts (:1113–1122). The outer loop may never regain control. Check the query itself, including multiple calls in one flush. Mail also drains products at :296–303. Never suspend a write borrow, split validate from apply, or separate a commit from effects and reply (handler principles 2, 6 and 7).
- Across cores sharing an executor (TurnDomain.swift:4–11), distinguish an external root from a nested synchronous call. Propagate a scoped root budget through synchronous host calls and restore the previous context on return. A fresh counter on each A → B → A hop cannot bound recursion. Do not let a child task inherit a live mutable counter. A very deep native call stack can still exhaust before N. Use a separate small nesting guard or reject unsupported cycles at the call boundary.

## Options

### a1. Halt the offending core and fail its land

Add an absorbing halted state, first reason, root context and a host failure callback. Check before dispatch at TurnActor.swift:1013–1064, :296 and :320 (live and staged mail), :124 (query) and the direct admission and completion sites. Stop scheduling successors. At the first safe unwind, cancel owned workers and sleepers, discard unstarted work, close mailbox wake ownership (:1079–1103), and complete outstanding calls and settle waiters exactly once. All later submissions and wakes must observe the halt. Do not drive the offending machine's abandonment or wait hooks to clean it up.

A synchronous query returns an arbitrary `M.Answer`. There is no universal refusal value. Add a fallible internal query boundary and migrate cross-core hosts before enabling a1. If B fails while A holds a keeper frame, report through A's out-of-borrow sentinel, even if B is an adapter. Preserve the first reason, increment the violation count and close the attached gate once (SwiftStateTree/Runtime/KeeperModel.swift:403–445). Give budget exhaustion its own reason. The host must abort the pending decision, then use the late check in KeeperTurnFrame.swift:22–55 and LandKeeper.swift:5573 to apply failure after the borrow. A bare return from B leaves A able to commit. An already halted keeper needs an external owner to end the land and signal drain completion.

Preserve fixed answers before failing unresolved callers. Reuse the publication order at TurnActor.swift:1123–1147 and take the first fixed barrier answers from settling, releasing and released (:1217–1243). Deduplicate by caller, remove the waiter before resuming, and never overwrite success with a generic closed error. Normal barrier publication owes a hook. Define a terminal path that publishes fixed results without running arbitrary hooks, and prevent new output from restarting the loop.

If only a helper halted, a healthy keeper can attempt its normal failure drain. If the keeper halted, it cannot run leave, destroy or finalize steps (LandKeeper.swift:6955–7010). Treat the record as an incomplete prefix, never promise a final record. A replay of that prefix cannot infer the failure. Record the policy, limit, entry identity and terminal ordinal outside the failed core if reproducing the cutoff is required.

### a2. Stop the process at the first over-budget step

Use the same counter with a package-internal policy switch and a nonreturning failure branch immediately before the borrow at TurnCore.swift:676–679. Include machine type, entry, step kind and limit in a bounded diagnostic. No new public API. Avoid calling the machine to describe its state. Do not compile the guard out of optimized builds.

This works inside a nested query without synthesizing an answer. No sentinel unwind, staged reply delivery or cleanup is guaranteed. The process loses unrelated lands as well as the offender. Only previously durable record prefixes survive. Neither the exact failure nor any final record, leave or destroy hook can be promised. A supervisor can restart a process but cannot reconstruct missing commits. Choose this only with explicit approval of that failure domain. No process-stop experiment is part of this plan.

### c. Resume the remainder at the head

After a small quantum Q, keep the next item at the head of its existing queue, coalesce a continuation via TurnActor.swift:835–840 and leave through :1069–1110. Resume through ownJob (:217–230) and continueBatch (:805–832). Preserve FIFO within each class and the driver's ordering across classes. No second list of displaced inputs. The code has multiple work lists, not one universal FIFO. A Swift actor job cannot be inserted at the head of the executor. External calls can arrive first and submit currently admits them directly (:408–417). A production version must route new normal submissions behind older work, retain scope stamps, and admit bounded control work including close. Strict priority for an infinite remainder otherwise starves the very close we want to run.

Keep the continuation counted as busy through settlement. Carry the release allowance, follow-up snapshot, mailbox close obligation and logical clock across a split. A fresh job must not promote afterBatch work ahead of the old tail. Flush committed effects and publish staged replies before yielding. A generic synchronous query cannot yield halfway through its caller. Finish it and defer only a subsequent explicitly resumable command. For selfQuery this requires representing the next flush-driven query as work, or an API change. Never defer arbitrary committed output behind another admission. A nested caller must still receive its answer synchronously or use a negotiated failure path and the sentinel from a1.

A yield changes observable order when a deadline, cancellation or mail arrives. Existing mail keys and served times (:150–162, :296–303, :317–331) do not encode a scheduler choice. Either isolate the logical entry from new decisions or record boundary, served time and admitted control order, then replay those choices independent of job timing. With a finite chain and a serviced close, normal record finalization and leave/destroy remain available. A nonterminating chain keeps consuming CPU and may never drain.

### c plus a tripwire

Combine the slice check above with a separate logical count at TurnCore.swift:676. Carry the root identity and cumulative charge across continuation jobs, including work consumed by an intervening entry. Reset only when the root's descendants are exhausted. Keep unrelated work on its own account. A per-job reset makes a tripwire with N greater than Q unreachable. Tag queued work if roots mix. Check the hard limit before the next slice dispatch or nested query, even when Q divides N exactly.

Before a trip, use c's reply, scheduling and replay rules. On a trip use a1's sentinel and fixed-answer path or a2's process policy, with the same hook and record losses. Record the root and slice boundaries for replay. A counting-only hit is diagnostic, never containment. This combination adds both policy costs and is justified only if legitimate long chains need responsiveness below N.

## Decision requested

1. **a2 first, contingent on approval of process-wide failure.** An unreturning machine is a programming fault. A pre-borrow limit reaches all three shapes without exposing partially delivered output or manufacturing a generic answer. It bounds completed steps even on a single executor and leaves ordinary ordering intact. Keep the action internal so a future containment implementation need not change callers. Do not enable a process stop in a shared host without a restart and blast-radius decision.
2. **a1 for installations that require isolation.** If losing unrelated lands is unacceptable, do the query migration and external teardown first. Require an explicit incomplete-record marker and a policy for lost cleanup. A log-and-continue action buys neither isolation nor termination.
3. **c plus a tripwire** only for a measured need to interleave long but valid chains. Budget by logical root, specify the replay protocol first and retain the hard ceiling.
4. **c alone** can share executor time. It does not establish termination or protect the cost of unbounded work.

The maintainer needs to decide three things. May one broken land stop the process, or must the host isolate it even at the cost of a fallible query API and lost keeper cleanup? Is 1,048,576 a package-wide inclusive ceiling, and which supported workloads must fit below it? If slicing is required, may an external close overtake queued work and may the record format change to encode that ordering?

## Acceptance before shipping

- Test N−1, N and attempted N+1 for every step kind. Exact N must drain a staged final reply without tripping. Verify a posted mail followed by direct admission shares one allowance. Verify a query-only flush cannot skip the check. Never charge an empty wake or a read.
- Exercise two cores sharing a domain. Hold the keeper frame, exhaust the callee and require either the approved terminal action or exactly one sentinel failure, gate closure and no subsequent commit. Exercise fallback failure while already draining.
- For a1, arrange a normal reply, a fixed barrier answer, an unanswered waiter and a late completion. Require exactly one publication of each fixed result, one failure of the unresolved waiter, no resurrected worker and an explicit incomplete record when the keeper is lost.
- For c, assert FIFO and close eligibility with a queued competitor, concurrent mail and scoped cancellation. Compare replay with a different scheduling order and verify the same terminal ordinal, clock and outputs. Include completion of a finite chain at Q and Q+1.
- Characterize the largest valid initialization, teardown and mailbox batches before fixing N. Keep diagnostic and specialization checks in the normal performance gate. The debug probe below cannot set a regression threshold.

## Pull requests

| PR | One commit | Reason for grouping |
|---|---|---|
| 1 | Implement the approved counting and action policy with E/E2/E3, boundary, nested-call and performance tests. Include package documentation. | One driver change and its guards. Blocked on failure scope and limit. |
| 2, only if isolation replaces a2 | Migrate synchronous host queries and implement sentinel propagation, terminal waiter publication, external drain and incomplete-record assertions together. | Large cross-module change. Required before enabling a1. If a2 is declined, land this prerequisite before activating the guard in PR 1. |
| 3, only if scheduling is requested | Implement slice-aware ordering, continuation accounting and versioned replay with differential tests. | Separately reviewable change to scheduling and the record contract. |

## Probes

The commands and raw test and benchmark output are in the paired files below. Each run used a debug build of the same base. The source files describe the throwaway modifications, applied cumulatively in a detached tree. No stop, signal or crash experiment was run.

- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P1-baseline.md — all three shapes exhaust the fixture cap on main. See [raw output](probes/2026-12-16-1088-entry-step-budget/P1-baseline.out).
- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P2-slices.md — another actor job runs in all three cases and the original final-count assertion stays red. See [raw output](probes/2026-12-16-1088-entry-step-budget/P2-slices.out).
- Notes/plans/probes/2026-12-16-1088-entry-step-budget/P3-count.md — carrying the count across slices detects each overrun once without stopping it. See [raw output](probes/2026-12-16-1088-entry-step-budget/P3-count.out).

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
