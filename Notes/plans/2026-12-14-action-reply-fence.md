# Plan: the owner of the action reply's stale-session fence (#1312, B2 row A18)

Rev 0.1, plan only. Rev 0.1 folds in Review's GO on rev 0 (aa2f01ae3): the should on q1's shape and its mutant M5; the nits on who ends the ticket, the in-flight reuse order and the `CLAUDE.md` line. Rev 0 was the first draft. Base: main at 95d81b1d. Inputs:
- #1312;
- the B2 inventory (`2026-12-09-b2-adapter-chains.md`, row A18, class W) and its §1 answer;
- B3-2's out-of-scope note (`2026-12-11-b3-2-join-chains.md:104`);
- the SessionID reuse plan (`2026-12-14-sessionid-reuse-refusal.md`, #652);
- the B3-3d plan's PR 1c (`2026-12-13-b3-3d-one-join-chain.md`, § Pull requests).

**TA** is `Sources/SwiftStateTreeTransport/TransportAdapter.swift`. The line numbers are main's at 95d81b1d (P1, P3).

## 1. Decision

**Recommendation: (b).** Keep the ticket as the owner, and write down why in a comment at the table (rev 0.1: no `CLAUDE.md` line; the rule already prescribes this shape outside turns, and a per-site entry there would go stale). Revisit it as (a) only when an action's dispatch itself moves onto the adapter's core.

Reasons:

1. **The fence guards a send, not a state change.**
   - The answer's only adapter-side writes after the await are:
     - the enqueue, made under `ifCurrent` in the same segment;
     - the bookkeeping of `actionResponseTasks`, made under `isCurrent` in the same segment.
   - Both write in one synchronous segment, with no await between the check and the act. That is the shape `CLAUDE.md`'s rule prescribes outside turns: "a `GenerationTable` ticket captured before the `await` and checked with `ifCurrent` … in the same segment as the act".
   - Verified by P1: the checks are at TA:7173, 7193, 7326 and 7433, and each enqueue sits inside its `ifCurrent` (TA:7327, 7434).
2. **B2 already answered this class.** Its §1 found about 54 "who wins" sites. It put them on the existing tools (ticket, epoch, generation), not on lanes or chains. A18 is one of them. (a) would be the first W row moved onto a chain, without the reason that moved the M rows: a queue held across a resolver.
3. **(a) costs the hot path.**
   - Every action would become a flow instance on the adapter's core, with a submit and a result input.
   - Today an action is a direct `keeper.submitAction` from the inbound chain (TA:7092).
   - The cost is unmeasured. Under the A/B rule it would need a measurement-host run before merge, as a Question, or after it. That buys no behavior: the behavior is correct today (#1312: "a tracking item, not a bug").
4. **(a) does pay off once an action's dispatch is a core input.** At that point the answer step is the flow's own last link, and the ticket goes away for free. B3-2 put inbound dispatch out of its scope. Whichever slice moves `handlePlayerMessage` onto the core takes A18 with it; §6 records that trigger.

## 2. What an action's await spans (P1)

| Path | From the ticket's capture (TA:7082) | Awaits before the answer |
|---|---|---|
| Completed (the ACK: `submitAction` returned `.completed`) | `handleActionRequest` | `keeper.submitAction` (TA:7092), then `recordProfiling` (TA:7115) |
| Pending (resolvers on a tick land) | `handleActionRequest` → `trackActionResponse` | `submitAction`. Then, in the tracked Task: `keeper.awaitActionResult` (TA:7158), the hop into `finishActionResponse` (TA:7162), the test hold `.actionResponse` (TA:7191) and `recordProfiling` (TA:7202) |
| Error (thrown by `submitAction`, or the pending job's failure) | either of the above | the same awaits as its path |

After the answer, `submitNotedFailure` (TA:7125, 7136, 7212, 7223) awaits only on an encode failure. The output gate is already closed in the send's segment, so nothing after that await sends.

## 3. Every path that sends an answer (P1)

| Answer | Helper | Fence, in the enqueue's segment |
|---|---|---|
| ACK / completed response | `sendActionResponse` from TA:7117 | `ifCurrent(ticket)`, TA:7326 |
| Pending job's response | `sendActionResponse` from TA:7204 | `isCurrent` at TA:7193 (also guards the task bookkeeping), then `ifCurrent` at TA:7326 again after the `recordProfiling` await |
| Error reply, either path | `handleActionError` from TA:7128 / 7215 | `ifCurrent(ticket)`, TA:7433 |
| Pending task never tracked (disconnect during `submitAction`) | `trackActionResponse` | `isCurrent` at TA:7173: the Task is cancelled; it still reads the job's slot, then finds the ticket stale at TA:7193 |

Two replies are not action answers, and are not part of A18:
- the decode error, TA:3941: before any route call, with no handler await;
- the client event's error reply, TA:4148: fenced by the membership stamp (#1039, TA:4128–4129, P3).

That second difference is deliberate, and this plan doesn't change it:
- an action's answer belongs to the **connection**. Rev 0.1: the ticket is ended only by `endSessionOwnState` (TA:1574–1596), and both its callers are connection-scoped. They are the disconnect (`disconnectDetach`, TA:1652) and a join's end that finds its connection closed (`joinEndUndoClosed`, TA:3696, #1097 I1). P4 lists them;
- an event's error reply belongs to the **membership**: a same-connection rejoin drops it.

Row q1 (§5) pins the action side.

## 4. SessionID reuse after a disconnect

**Today:**
- The disconnect's `endSessionOwnState` ends the session's ticket and cancels its tracked tasks (TA:1594–1595, P3; reached from `disconnectDetach`, TA:1652).
- A later connection under the same ID issues a fresh ticket at its first action (TA:7082, `ticket(for:) ?? issue`), **once the old connection's disconnect has run**. In that order, no answer captured under the old ticket is sent.
- **Rev 0.1 (Review's nit): the in-flight order the SessionID contract excludes.**
  1. The old connection's action is pending under ticket T.
  2. The old connection closes, and a new connection under the same ID registers before the old disconnect's item runs.
  3. That item then reaches `disconnectDetach`, finds `connectionGenerations[sessionID]` ≠ its generation, and returns before `endSessionOwnState` (TA:1622, #911; P4). T is never ended.
  4. The new connection's first action takes T, and the old job's answer is sent to the new connection.

  `handleConnection`'s contract requires a fresh ID per connection: the NIO server mints one per upgrade, and #652's C and E refuse a held ID at connect. So this is a reuse the contract excludes, not a gap in the stock path. (b)'s PR closes it cheaply anyway, so the answer belongs to the connection, not to the ID. The send captures `connectionGenerations[sessionID]` with the ticket at TA:7082, and compares it inside the same `ifCurrent` closure (TA:7326, 7433). A different generation drops the answer as a stale ticket would. Row q2 pins it.
- A frame admitted under the old membership and routed after the disconnect never reaches `handleActionRequest`. Its stamp check drops it first (TA:3986, #1039).

**Under (a):** the answer would be the flow's last link, and the fence would be the flow's key generation, ended by the same `endSessionOwnState`. Two consequences:
- **The same guarantee, through a different object.** The link must still compare a value captured at the request: the flow's generation, or `sessionTickets`' ticket. A plain re-read of "is this session connected" is not enough, because a reused ID reads as connected. So (a) doesn't remove the generation; it moves it.
- **The re-read must be the connection, not the membership.** Re-reading the membership stamp would drop answers across a same-connection rejoin, which today are delivered (row q1).

**With #652 (`2026-12-14-sessionid-reuse-refusal.md`, open):** its C and E refuse a reused ID at the adapter's connect while the ID is held or retained in `endedSessions`. The reconnect in the rows below then stops being reachable through the stock path while the ID is retained. The ticket still covers an ID evicted from `endedSessions` (that plan's N13) and a direct caller of `onConnect`. So #652 doesn't make A18 removable, under (a) or (b).

## 5. Rows that pin it

Existing rows (P2), all in `TransportAdapterActionJobTests.swift`:

| Row | Covers |
|---|---|
| :260 "A disconnect with held actions: nothing is sent…" | pending, the disconnect's rejection, error replies dropped |
| :283 "An old connection's pending answer, held until the SessionID reconnected with a new pending action, is dropped" | pending answer across a reuse; hold `.actionResponse` |
| :325 "A disconnect while submitAction returns a pending job…" | TA:7173's untracked task |
| :347 "An ACK or an intake error held on its way back from the keeper across a disconnect and a reconnect is dropped" (×2) | completed and error answers across a reuse; hold `.actionSubmitted` |

New, in (b)'s PR:
- **q1, assumption until its run (rev 0.1: Review's shape).** On the ACK path:
  1. Submit an action whose answer is `.completed` (`AdapterJobPlainAction`).
  2. Hold it on its way back at the keeper's `.actionSubmitted`, the hold :347 uses.
  3. Run a keeper-only leave and a rejoin on the same connection: no `onDisconnect`, no `onConnect`.
  4. Release the hold.

  The ACK is delivered. The ACK path isolates the fence's subject. A pending job across a keeper-only leave can come back as an error, because the leave may end or refuse the player's job, and then the row would test the keeper's job rule instead. q1 pins the connection, not the membership, as the fence's subject, which is §3's difference from the event reply. If q1 is red on its first run, today's behavior differs from what this plan reads, and the plan comes back for a revision before any comment is written.
- **The pending-response path across a same-connection rejoin has no row**, today or here, for the reason above. Its answer is the keeper's job rule's, and the fence adds nothing there that :283 doesn't pin.
- **q2, assumption until its run (rev 0.1):** §4's in-flight order. A pending answer under the old connection's generation, then a registration under a new generation before the old disconnect's item runs: the old answer isn't sent to the new connection. If the adapter's direct API can't produce the order without a transport, q2 is written against the generation compare alone, and the PR says so.

Mutants for (b)'s PR. They are listed for the cloud, not run here, so each "goes red" is an **assumption** until its run:

| Mutant | Expected red row |
|---|---|
| M1: delete TA:1594 (`actionResponseTickets.end`) | :283; :347 ×2 |
| M2: TA:7326's `ifCurrent` → unconditional enqueue | :347 (`false`); :283 |
| M3: TA:7433's `ifCurrent` → unconditional enqueue | :347 (`true`, the unregistered action's error) |
| M4: TA:7082 always `issue`s a new ticket. A fresh issue doesn't end the old one, so this mutant should **survive** | none, and that's expected: it shows the fence is ended only by the disconnect, not by a new request |
| M5 (rev 0.1): the ticket ended on a membership change. The adapter actor sees no keeper-only leave synchronously (the leave reaches the adapter's core only as `.entryRemoved` mail), so the mutant ends `actionResponseTickets` at the same-connection rejoin's in-turn admission, next to its `registerPlayer`: a membership-scoped fence | q1 (it tells connection from membership) |
| M6 (rev 0.1): the generation compare inside `ifCurrent` removed | q2 |

## 6. B3-3d PR 1c next door

1c (Code-1) edits the disconnect segment of `endSessionOwnState` (TA:1574–1596; called from `disconnectDetach` and `joinEndUndoClosed`, P4). That segment is:
- `routerAnswerOwed.removeValue` (TA:1581), from 1b;
- `failInTurnJoin` (TA:1582);
- the attempt lifecycle's cancel setter, which the B3-3d plan moves to `JoinAttemptEnd.markEnded()`.

It also edits `AdapterMachine`'s inputs (the owed command and the answer step). A18's lines (TA:1594–1595) sit in the same function, a dozen lines below.

- **Under (b):** the change is a comment at TA:608–613 and a test row. It doesn't touch `endSessionOwnState`'s body or `AdapterMachine`, so it can land before, during or after 1c. A rebase over 1c is at most a context shift.
- **Under (a):** the action flow would add an input to `AdapterMachine`, which P3 shows has none for actions today, and an end in `endSessionOwnState`. Both are 1c's files and segment. (a) would therefore wait until 1c merged, and sit behind it.

**The trigger for (a):** a plan that moves `handlePlayerMessage` (TA:3977) onto the adapter's core. That plan owns A18 and names this section.

## Probes

- `Notes/plans/probes/2026-12-14-action-reply-fence/P1-answer-sites.sh` (`.out`):
  - every `actionResponseTickets` site;
  - every await between the capture and the answer;
  - the two guarded enqueues;
  - the disconnect's end;
  - the frame's stamp check.

  Answers §2, §3 and the first half of §4.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P2-pinning-rows.sh` (`.out`): the four existing rows (five cases), their hold points, and the other files that read the fence's test diagnostics. Answers §5's table.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P3-neighbours.sh` (`.out`):
  - `endSessionOwnState`'s disconnect segment, 1c's neighbourhood (TA:1580–1596);
  - `AdapterMachine` has no action input today;
  - the client event reply's membership fence.

  Answers §3's second table and §6.

- `Notes/plans/probes/2026-12-14-action-reply-fence/P4-connection-scope.sh` (`.out`), rev 0.1:
  - `endSessionOwnState` and its two callers;
  - the disconnect's older-connection return (TA:1622) that skips it;
  - where `connectionGenerations` is written;
  - the keeper hold `.actionSubmitted` that q1 uses.

  Answers §3's rev 0.1 line, §4's in-flight order and §6's function name.

The behavioral claims are **assumptions**, each with the step that settles it: q1 and q2 are checked by their first runs in (b)'s PR, and M1–M6 by the cloud's mutant run. No build ran for this plan (plan only, by dispatch).

## Pull requests

- **One PR, "Document the action reply's fence as a ticket on purpose, and pin its connection subject (#1312)".** It carries:
  - the comment at TA:608–613;
  - the generation compare inside the answer's `ifCurrent` (§4, rev 0.1);
  - rows q1 and q2;
  - mutants M1–M6 listed for the cloud.

  It closes #1312. It needs no trade-off or A/B.
- (a) has no PR here. The plan that moves inbound dispatch onto the adapter's core carries it (§6).
