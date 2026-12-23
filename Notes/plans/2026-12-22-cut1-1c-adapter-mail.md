# Cut 1, step 1c: the adapter sends an attempt's messages by mail, per land (#546)

Status: open · revision 0.2.6 (1c-3: the caller's cancel stays after the flip, so its rows do) · revision 0.2.5 (1c-2 part 2 as built: O3 reads the start's key instead of a `lastArrivedAttempt` table; a host's removal goes through `.endSession`; a server's close is an end; join-reply-disconnect decided; the abandoned land; C5 and state row 5a corrected) · revision 0.2.4 (Review's round on 1c-1 with the second model's: once E is out the end answers; the fallback needs no newer record; a member whose entry the keeper removed; every bound session has a start) · revision 0.2.3 (two rules for r1 from 1b-4's review) · revision 0.2.2 (what 1b-4's by-mail run showed: 1c-3's list, and r1's mapping of `landClosed`) · revision 0.2.1 (1c-3 takes the keeper's own join suites too, from 1b-4) · revision 0.2 (Main: one rule for an end that comes before the admission, the expiry's and the router's removal alike, kept by Review; the last arrived attempt and who removes it; the call's segment refuses an expiring attempt; the stop's and the shutdown's removals carry the number; C6 answered; Code-1's reply type; the second model's report: the answer's branches as a table, a second end of an attempt, the settle's words, C2, what stays of the disconnect and of the start, A2's ends, a third record, rows, the split) · revision 0.1 (Review's first read: `JoinAttemptEnd` stays as the mailbox, the expiry before the admission, a success answered at J's reply, the mode in 1c-2, the adapter's settle, sessions bound without a start, the router's clean-up after a stale admission) · revision 0 (Code-2; for Review before any code) · read at main `3a389f48` (#1760 merged; #1764, 1c-0's budget step, in CI). Base documents: `2026-12-22-authority-map-cut1.md` (#1746), §5.3 to §5.9, and `2026-12-22-cut1-1b-keeper-side.md` (1b's keeper half). This plan holds only what 1c adds: how a land chooses its mode, the adapter's half, the pull requests and their rows. Where they differ, this one holds for 1c.

`T/` is `Sources/SwiftStateTreeTransport/`. "Assumption" names the row or the probe that settles it.

## 0. Open points (for Review and Main)

- **O1. Where the mode is chosen** (agreed by Review, in 1c-2). A `package` parameter, `membershipChannel: .calls | .mail`, on `TransportAdapter.init` and on `LandManager`'s land creation (`T/LandManager.swift:631`). The default is `.calls`, and nothing public changes in 1c. 1c-flip changes the default; a public setting, if any, is 1c-flip's question.
- **O2. J's reply type before 1b-4** (Review: yes from its side; Code-1's call, asked). 1c-1 writes the adapter's attempt record against both replies' types. E's type comes with 1b-3. Can J's type also land in 1b-3 (the type only, no path), so that 1c-1 needn't wait for 1b-4? Code-1's call.
- **O3. What names the attempt for the router in mail mode** (agreed by Review). The router's attempt number (`routerAttempt`, #548): the router has it, and it is unique per router. The budget's query in mail mode is `.joinBudgetExpired(session, routerAttempt:)`.
  - **An end before the admission: one rule** (Review's must-fix 2, generalized at Main's question in rev 0.2). The router binds the adapter, awaits (`preparePlayerSession`, the encoding), checks `isCurrent` and calls `admitJoin` in that segment (`T/LandRouter.swift:1172`). Two ends can reach the adapter before that admission does:
    - the budget's expiry;
    - the session's removal (`removeSession`): its forward is a Task, and Swift's actor queue doesn't promise that the admission's first job runs before it.

    Today the synchronous `markEnded` covers both: `admitJoin` refuses an ended attempt before it queues a start (#242). In mail mode either end finds no record.
  - **The rule:** the router marks its attempt `admissionInFlight` in the segment that passes `isCurrent` and calls `admitJoin`, and clears it when `admitJoin` returns. An end while that mark is set carries the attempt number:
    - the expiry's query;
    - the removal's forward (`onDisconnect(…, endedAdmission: attempt)`);
    - for the removals by a land's stop and by the shutdown, `leaveAndClose`'s `disconnectRanToResult` (`T/LandRouter.swift:548`, `:630`), which carries it the same way (Review).
  - **That segment also refuses when the attempt is `expiring`** (Review, rev 0.2). Otherwise an expiry sent before the flag was set (its query carries no number, since nothing is in flight) can be waiting at the adapter while the handler returns from `preparePlayerSession`, finds its attempt still current, sets the flag and calls `admitJoin`: the adapter has answered "timed out" with no mark, and the join starts. `isCurrent` doesn't see it, since the phase is still `.joining` with only `expiring` set. With the refusal, the handler stops and leaves the answer to the expiry. So every end is either decided before the call, and the handler stops, or falls into the flight and leaves the mark. The adapter tells "arrived" by the attempt's start key (rev 0.2.5), which `admitJoin`'s first statement records in the attempt's shared end (`membershipItemKey`, A6's mailbox group). The end reads it on the adapter, in the segment that sends its input:
    - **a key:** the admission came. Its record may already be gone (refused, its denial on its way to the router), so "no record" doesn't mean "not yet": with neither a record nor a queued start, the end is left to the join's handler, as today's `leftToHandler`;
    - **no key:** the admission hasn't come. The step marks the attempt in `endedBeforeAdmission[session]` (a set since 1c-3: each admission takes its own mark, so a second ended attempt under a reused session ID, which the contract forbids, overwrites nothing).
    - `admitJoin`'s first statement (before its reserved-ID check, so no path out of it skips the read) records its key, then takes the mark. If the mark names this attempt, the admission is refused (`stale`): the mark is removed, and no start and no J are made. The key comes first, because the router can end the attempt once more before it sees that refusal, and that end must find an arrived admission, or its mark would never be read (Review).
    - Revisions 0.2 to 0.2.4 had a number per session here, `lastArrivedAttempt`, dropped at the session's disconnect. After a refusal or a timeout the router unbinds the session, so that disconnect never reaches the adapter, and each such session left an entry for the land's life.
    - A removal's mark is written in the segment that begins the disconnect. So an admission that arrives later is refused, and one that arrived has its start ahead of the disconnect on the session's lane: no start is ever queued behind the router's end.
    - Why the reader always comes (the second model, Review): `admitJoin` is an actor call, so a call that was made runs its first statement, also when the router's task is cancelled or the land stops. That first statement (find the mark, or record the key) precedes every check that can throw. The land's end for the adapter clears the marks and writes none after it.
    - An end while the mark isn't set needs no mark: the router hasn't called `admitJoin` and won't, because the attempt is no longer current at its check.
    - So every mark has exactly one reader, the admission already on its way, and there is at most one per session.
- **O4. Every end of a router's session reaches the adapter.** In mail mode the router's synchronous `markEnded` (B2) goes away, and an attempt's end reaches the adapter only through the forward. `removeSession` has four callers (`T/LandRouter.swift:389` disconnect, `:548` shutdown, `:630` a land's stop, `:1799` a refused handshake). Each forwards to the adapter of the instance the session was bound to (`forwardDisconnect`'s Task, or `leaveAndClose`'s `disconnectRanToResult`). A session that is still in its land lookup has no adapter, and no attempt there. Review reads the same. Census P1 checks it at 1c-2's base, including that no caller removes a session with an attempt but no `bound`. The other way a bound session ends its attempt, `endAttempt` (`T/LandRouter.swift:1423`, sixteen calls), runs only before the binding or after the adapter answered the admission (the handler's outcome, or the budget's decision), so the adapter's attempt has already settled there. From the source; P1 lists each call.
- **O5. Bug #1763's rule: decided by the maintainer** (2026-12-22): "when a land fails, the adapter ends its membership in the step that learns of the failure; from then on nothing in the adapter waits for an answer from that keeper", and nothing waits for a running OnLeave. #1746 §5.3.1's exception becomes **"the land's permanent end, or its failure, whichever the adapter learns first"**; that line goes into #1746's file with 1c-1's pull request (here it would conflict with #1765). The calls-mode fix is its own pull request (7600x-code-3). 1c owes the mail-mode part: rows D1–D4 in 1c-2, D3 above all.

## 1. Scope

1c gives the adapter a second way to run a join attempt: by mail, through 1b's keeper entrance. A land is created in one mode for its whole life (#1746 §5.9):
- **Calls** (the default in 1c): today's path, unchanged. `makeJoin` with its `attemptEnded` and `inserted` closures, `JoinAttemptEnd` and its lock, the router's `markEnded`, the void's wake, the `.membership` lane and its hand-off, the disconnect's Task, and S4's leave calls.
- **Mail:** none of the closures, the stage or `ended` of `JoinAttemptEnd`, the router's `markEnded`, the void's wake, the `.membership` lane or the disconnect's Task (A6 lists them). `JoinAttemptEnd` itself stays, as the router's and the adapter's mailbox (A6). Every adapter-made message about an attempt is J or E, posted as an owed command of the step that decided it. Its replies come back as adapter inputs.

So "no two channels side by side" holds per land, and the default's behaviour doesn't change in any of 1c's pull requests.

## 2. What the adapter has to change (mail mode)

**A1. The attempt's record** (#1746 §5.3.1). It begins at the start's commit; before that the queued start is named by its key, as today (`joinStarts`). A plain record in `AdapterSessions`, by session and start key: the stage, "end posted", J's reply, E's reply, and g once inserted. After a success it becomes the member's record and stays until the member's E settles. Today's code drops the record at the first answer (`.dropJoinAttempt` in `decideJoinAnswer`), so in mail mode the drop moves to "settled". This is the attempt's one writer (B2, B4): its stage, `ended` and start key are written only in the adapter's steps.

**A2. Posting J and E.** J is posted by the start's step, once the start's checks pass. E is posted by the step that decides the end: a disconnect, a supersede, the budget's expiry past `ledgerRead`, the router's end, S4's `refusedAtAnswer`, the lag close, the writer's drop, or the final frame (#1746 §5.4).
- **A second end of an attempt is normal** (the budget posts E, then the connection closes, and the disconnect ends the same attempt). Deciding twice is allowed; **posting twice** is the DEBUG assert (release counts it). The later end posts nothing and waits for the first E's reply.
  - Who waits: the disconnect (`onDisconnect` returns when the reply settles), and the stop's and the shutdown's `leaveAndClose` through `disconnectRanToResult`.
  - A disconnect of a session with two records (a member and its rejoin) waits for both replies.
  - For the shutdown, "ran to its result" is E's `voided`, `leftEntry(g)` or `nothing`. `landClosed` and `replierEnded` read as cut.
- **A new attempt while an older one's end is out: post J, and the keeper decides** (Code-2's probe, Review and Main; replacing rev 0.2's refusal). The adapter neither refuses nor queues it: the keeper is the only owner of membership. E was posted before J, and the mailbox keeps the order, so when J's intake runs the keeper has the old leave in flight and J waits at the takeover gate (`.awaitLeave`, `R/KeeperJoinFlow.swift:407`), to be admitted after OnLeave.
  - Calls mode today: after a disconnect, the start waits on the session's lane (`.leaving`). After a refused admission, the outcome depends on timing: `alreadyJoined` (`:409–413`, #1188) if the adapter's owed leave hasn't reached the keeper (the probe below), a wait if it has. In mail mode it is always the wait: better defined than today. No client can reach it, because the router refuses a second join on a joining or bound session (`T/LandRouter.swift:931`, `:943`); only a host's direct `admitJoin` can.
  - **The bound:** per session, one record waiting on its end plus one live attempt. It isn't the ledger's own rule. It holds because the live one waits at the keeper behind that end, so its J has no reply until the end is done, and because j9 refuses another start while a J is unanswered, also when that attempt's E is already out (as calls mode does). So each has one J and one E, four messages at most. Rows r8 and j9.
- **What stays of the start:** its place on the session's lane, the ledger read (`validateStart`'s `connectionLive`), and a direct join's deadline (#1295 R2). Only `makeJoin`'s call becomes J. Both are owed commands, so an end can't overtake its join (§5.3, "Order").
- **Every bound session has a start** (Review, Q5): the only bind is the admission of a live attempt, so a member's record always has a start key. Rev 0.2's row r6 is gone.
- **A member whose entry the keeper removed** (a takeover's kick, a host's removal; rev 0.2.4). The kick reaches the adapter's `.endSuperseded` step, the host's removal its `.endSession` step with an entry guard (rev 0.2.5); in mail mode each ends the record like any other end: one E, and the keeper's `nothing` settles it. That E names the generation alone. The call from the step is 1c-2's, with a row for each of the two ways.
- **The fallback to the session's own IDs** is a member's only, and only while the session has no newer record at all. A newer one that waits on its own E still has its entry, under the same IDs.

- **A close the server makes is an end too** (rev 0.2.5; Review's table of the ends): a final frame, a lag close, a writer's drop. In calls mode it cancels the join's handle. By mail its step posts E for an attempt the keeper hasn't admitted. Without it, a join parked in the keeper stays there when no disconnect follows. An admitted one is undone by J's reply; a member ends with its disconnect.
- **A connection that ended before J's reply** (join-reply-disconnect; the maintainer, 2026-12-23): the reply's step doesn't ask. The join is bound like any other, and its disconnect, which always arrives, ends the member. The admission's own read stays.
- **An abandoned land** (rev 0.2.5): its keeper answers nobody. The step that drops the records also answers every disconnect that waits for a reply, as cut, and ends the membership, in both teardown forms and at the land's failure.

**A3. The replies as inputs.** The adapter issues both conversations, and the keeper replies. Both replies are one type, `KeeperAttemptReply` (1b-3, Code-1): `.join(Join)`, `.end(End)`, or `.replierEnded(ConversationEnd)`. A `replierEnded` doesn't say which message it answers, so A1's record keeps each token's kind. The attempt is named `KeeperAttemptID(sessionID:startKey:)`. J's reply and E's reply are inputs whose step writes A1's record, and answers the router when the attempt settles (§5.3.1). A late reply after the land's end is dropped and counted.

**A4. The router's answer, by branch** (Review's must-fix 3; the second model's must-fix 1). Today's decision is `decideJoinAnswer` (`T/TransportAdapter.swift:3574` at `8084693d`) and its cells (`T/JoinAnswerDecision.swift`). Its flags stay the adapter's own reads in J's reply step: T (the admission's ticket is current), C (closed outside the lanes), W (the flip's waiter failed), L (the disconnect cleaned the connection), and the flipped slot. Only I and A come from J's reply (`inserted(g, admitted:)`) instead of the keeper's outcome.

| Today's branch | Today's answer | Mail mode: E | Mail mode: answer, and when |
|---|---|---|---|
| a failure, nothing inserted (`decideFailedJoin`) | the error; stale if the connection left and it was a cancellation | none (nothing to leave) | at J's reply |
| 1, not inserted: deny, stale at CanJoin, or the connection left | `nil` (deny) or stale | none, unless an ender posted one | at J's reply; if an ender's E is out, after its reply (`voided`) |
| 2, retired: inserted, admitted, the binding ended by its ender | the flipped success if it flipped, else the waiter's failure or stale | the ender's E if one is out; otherwise this step posts one (a takeover's kick, a host's removal and an epoch-only teardown post none) | flipped: success at J's reply. Else after E's reply (H1) |
| 3, terminal admitted: closed or the ledger ended after the admission | the flipped success if flipped; else the waiter's failure; else answered by close (stale) or `nil` | the disconnect's E, or `refusedAtAnswer` if none is out | flipped: success at J's reply. Else after E's reply |
| 4a, the waiter failed (timeout, overflow, the session's close) | that failure | `refusedAtAnswer`, unless out | the failure, after E's reply |
| 4b, failed after the admission (only a failing land) | as 2 | none: the land's end removes every entry | `failedAfterAdmission`'s reason, at J's reply; after E's reply if an E is out (#1746's row 5c) |
| 5, bound | success | none | success at J's reply; the record becomes the member's |
| 6, 7, 8: inserted, not admitted (detached, terminal, retryable) | stale; `nil` after the admission's ledger refusal; or `notAttached` when the keeper had no transport to admit through | the ender's E, or `refusedAtAnswer` (S4's owed leave, 5b) | after E's reply |

- **Once E is out, the end answers, whatever J's reply says** (Review, rev 0.2.4): the success of a join that flipped, the waiter's failure, otherwise stale. That covers J's `landClosed` too, which the keeper also says to a join its own end voided on a land that lives; a land that ends answers by the ledger's land end. Two replies stay themselves, because there the land does end: `failedAfterAdmission` and `replierEnded`.
- **One rule for E** (Review, on rev 0.2): every inserted join that isn't bound (cells 2, 3, 4a, 6, 7, 8) ends with exactly one E. If none is out when J's reply steps, this step posts one (`refusedAtAnswer`); if one is out, it waits for that one's reply.
- **A flipped join stays a success** (cells 2 and 3, the second model's 1a). Its commit's tick flipped it before J's reply came, so the client already has its JoinResponse, whatever ended the session meanwhile. The state table's 5a′ is the not-flipped case only.
- **A waiter that failed** (4a, the second model's 1b) gets that failure as its answer, and the attempt gets its end.
- **Today's H1 rule stays:** a refusal whose entry is left waits for that leave (`cell != .bound`, a leave owed, and the answer a refusal); in mail mode the leave is E, so the answer waits for E's reply.
- **What replaces `isInserted` in the router.** The router reads the shared end's `isInserted` in `cancelVoidedBeforeInsert` (`T/LandRouter.swift:1558`), which feeds `expiring`, `unanswered.voided` and `budgetCancelled`. In mail mode the adapter's answer to `admitJoin` carries `inserted: Bool` from A1's record (g known). "Voided before the insert" is E's `voided` reply, or J's drain exit with no insert. The router's branches read that, not the shared end.
- The router's shutdown reads E's reply for `disconnectRanToResult` (`T/LandRouter.swift:596`), as in A2.
- **What stays in the router after the admission** (Review's should). When the attempt is no longer current after `admitJoin` returns (`T/LandRouter.swift:1206`, after `.afterAdmit`), the router calls the adapter's disconnect for this connection, as today. In mail mode O3's rule already refused the admission when the removal came first, so this clean-up finds nothing. It stays for the order where the admission came first: then the forward found the record and posted E behind J.
- **Can OnJoin and OnLeave run for somebody already gone?** (Main, rev 0.2.) Without O3's rule, yes:
  - the router removes the session after its `isCurrent` check, and the forward reaches the adapter before the admission;
  - and the start's connection read still finds the connection live. That holds for the router's own removals (a refused handshake, a land's stop, the shutdown), where the connection is closed only after the removal. A client's own disconnect is refused at the start's read in both modes (`validateStart`, `connectionLive == false`, `T/AdapterMachine+Sessions.swift:327`), an **assumption** pinned by C6's second half.

  Then J's begin can insert in its first step (no CanJoin resolvers), before E is taken, and the other players see a join and a leave. Calls mode voids it, because the keeper reads the synchronous flag at each step. O3's rule makes mail mode the same as calls: no J is posted. One rule, not two.

**A5. The budget in mail mode** (1c-0's step, B1). The same step reads A1's stage instead of `JoinAttemptEnd`'s:
- at `ledgerRead` it ends the queued start, as today;
- past it, it posts E with `timedOut`, and the router's answer is the timeout;
- after the admission, it leaves the join alone.

The void's wake goes away: E's input ends the parked join (1b's k3). Before the admission, the mark of O3.

**A6. `JoinAttemptEnd` in mail mode: what stays, what mail mode doesn't touch** (Review's must-fix 1; #1746 §5.4 keeps the mailbox part: "`JoinAttemptEnd` keeps those fields and loses its two closures").
- **Stays (the router's and the adapter's mailbox), read after the join's end is decided:**
  - the flip, `isFlipped` (`T/LandRouter.swift:931`) and the answer armed for its end (`armFlipEnd`);
  - the two prebuilt frames, for a supersede (4017) and a removal (4018);
  - `isAnsweredByClose`;
  - the start key, which `takeRouterAnswer`, `forgetFlipWaiter` and the final frame compare.
- **Mail mode doesn't touch:** `ended` (`markEnded`, `isEnded`), the stage (`advance(to:)`, `stage`), `expire()`, `markInserted`/`isInserted`, and the two closures (`attemptEnded`, `inserted`). The attempt's stage and its end live in A1's record instead.
- **Nor the old disconnect's keeper leave.** What stays of the disconnect: the session's end in the model, the flip timer, the actions, the lag state, the host's clean-up and the failed waiter's notice. Only the keeper's leave and the Task that awaits it become E, so a mail-mode disconnect takes no place on the land-wide lane.
- **Nor the rest of the old path:** no `wakeVoidedJoins`, no `.membership` lane item for a join, no Task that posts J or E.

C2 pins that no mail-mode path reads or writes the second group, and that a mail-mode disconnect takes no land-lane place.

**A7. What the adapter's settle reads in mail mode** (Review's should; worded by the second model's must-fix 3). An accepted request is the keeper's to settle (#1746 G2). So the adapter's harness settle of a mail-mode land isn't settled while:
- a credit is in transit: J or E posted, not yet taken by the keeper's mailbox;
- a reply is posted to the adapter and not yet taken by its core;
- an input of the adapter's core is released but not yet stepped, behind a full release batch (64 waits per batch). #1765 gives the keeper that check; Code-1's probe showed the keeper's settle answered too early with more than 64 released joins. The adapter's half is 1c's.

**Two cores and a reply that crosses between the reads.** The fixture settle (`Notes/plans/2026-12-16-settle-helper.md`, "One pass") waits for each executor in a fixed order, keeper core then adapter core, and then reads every one again without waiting. It is settled only if none has moved. In mail mode that re-read includes both credit tables (in transit, and posted but not taken), so a reply posted after the keeper's read and before the adapter's is seen on the second read. That is the rule; row r7 pins it.

## 3. Pull requests

Each leaves the default (calls) behaviour unchanged. Each adds rows in mail mode, and the calls-mode suites stay green as they are.

| # | Content | Needs |
|---|---|---|
| 1c-1 | A1's record and A3's reply inputs as pure adapter-machine steps, driven directly the way 1b drives the keeper: the state table's adapter half. No mode yet: nothing selects these steps outside the rows (Review's should). | 1b-3 (E's reply type, the credit), and J's reply type (O2) |
| 1c-2 | The mode (O1), with the path it selects: A2's posts, A4's router answer, A5's budget, O3's attempt name and its mark, A7's settle, B2 and B4 in mail mode. The smallest two-mode fixture its own rows need. #1763's mail rows (D1–D4, O5) come with it, so that no mail land exists without them. Mail mode is open to tests and opted-in lands. | 1b-4 (J by mail), 1c-1, #1764, #1765, census P1, P6 |
| 1c-3 | The test fixtures run both modes (a parameter on the shared fixtures), and so do the keeper's own join suites, listed in the 1b plan (`2026-12-22-cut1-1b-keeper-side.md`, G8); 1c-flip waits until those ran green through both entrances. The c1 rows, G1, G2, B6's held-reply row, Q3's real-path row and lint S1–S4 run in mail mode. What a by-mail run turned red is below the table. | 1c-2 |

**What 1c-3 meets in the join suites** (the 1b plan's P2: every facade join of both modules sent as mail once; 24 rows red in the keeper's, 16 in the transport's). The rows were sorted by their first failure's message, two of them by reading the test.
- 23 rows pin the caller's cancel, which a mailed join doesn't have: its end is a message.
- 16 pin the type of the error thrown, where the reply carries a reason.
- 1 waits for an input named `join`.
- `PrologueR2RowsTests` and `PrologueR3RowsTests` were left out: their helpers (`fireAndReadPruningStep`, `observeStep`) step the core outside an entry, so a mailed join's reply is never handed off and the next entry's check stops the process. The helpers need an entry first.
- Not reached: `join(playerID:)`, and rows that send the core's input themselves.

**1c-flip's gate.** It doesn't merge until each is settled, with the answer written here:
- The keeper's own join suites ran green through both entrances (1c-3).
- The type of the error a failed join throws changes for direct callers of the adapter's `performJoin` and `admitJoin`: a `JoinError`, a cancellation or text, instead of the error object. **Accepted, no changelog entry:** `TransportAdapter` is a `package actor`, so its `public` functions aren't reachable from outside the package. The one public way in is `TransportAdapterBenchmarkHandle.performJoin`, which is benchmark and test support, not an integration surface. Its comment ("throws `JoinFlipError` when the flip failed") stays true by mail, since the adapter makes that error itself; 1c-flip rereads it.
- **Visible differences of mail mode, for 1c-flip's pull request.** One so far, approved by Review (2026-12-23): a client whose join is dropped with the land's pending inputs is told "Land is shutting down, retry the join" instead of the bare text `landClosed`, still under `JOIN_DENIED`, and the refusal no longer counts against its session's refused frames (`unlessServerCaused`). Calls mode keeps today's text. Row r1's `landClosed` case pins the text and the count, through the router, in mail mode (1c-2).

**The caller's cancel stays** (1c-3; Review). A host can still cancel a `keeper.join` it called itself, after the flip too: only the adapter's joins go by mail. So the seven rows about the caller's cancel (`KeeperCoreDifferentialTests`' MF2 (b), MF2 (c) and the cancel contract's three, `KeeperJoinFlowTests`' c1, `ResolverDeadlineTests`' "A caller cancelled before its resolvers start") keep running by calls, and 1d keeps them. The void's wake rows, v1 to v6, go with it.

1c-flip (the default becomes mail) and 1d (the old path's deletion) are their own pull requests (§5.9). §5.7's W1–W5 gate 1c-flip, not 1c (agreed by Review, since calls stay the default). #1746 §5.7 still says "before 1c merges" (`2026-12-22-authority-map-cut1.md:332`); that line changes to 1c-flip in the next pull request that edits that file (#1765 or a later one), not here, to keep this one free of the conflict on it.

## 4. Rows

One mutant per rule; the mutant must turn the row red for its own reason. "Both" means the row runs in both modes.

**1c-1, the record, driven directly (mail):**
- r1: the no-E table. `inserted(g, true)` → bound, success, member's record; `inserted(g, false)` → E posted `refusedAtAnswer`, answer after E; `denied`/`stale`/`refused` → settled with the reason; `failedAfterAdmission` → the admission undone; `landClosed` → `JoinError.landShuttingDown`, not `LandInputRejection.landClosed`: the drain exit throws `landShuttingDown` today, which tells the client to retry and isn't counted against its session's refused frames. The reply is one for both errors, so a join whose pending input the land's end dropped, today told the bare text `landClosed`, is told to retry too.
  - `.join(.landClosed)` answers one client. A land's own `CanJoin` may throw it on a land that lives, so the adapter doesn't read it as the land's end.
  - A J reply that names no entry can reach an attempt whose record is already admitted (the port re-entered during the admission, and its answer was lost). The adapter decides by its record, not by the reply's name, and undoes that entry.
  - Mutant: drop the record at J's reply, as today.
- r2: the state table's rows 2 to 7, in both reply orders. One answer to the router, the record kept until both replies settle.
  - Mutant: answer at the first reply.
- r3: J's reply is ignored once E is posted, whichever it is, in both orders (the keeper's `landClosed` for a voided join among them); `failedAfterAdmission` and `replierEnded` stay.
  - Mutant: answer with J's reason.
- A4's table, whole: every cell, flipped and not, with the answer, its moment and whether E is posted.
  - Mutant: a cell posts no E.
- r4: a late reply after the land's end is dropped and counted.
  - Mutant: apply it.
- r5: a member with a rejoin in flight, and a rejoin twice then a disconnect. One member record, at most one waiting on an end, one end posted for the newest attempt.
  - Mutant: keep A1's record after A2's admission.

**1c-2, the whole path (mail), from #1746 §5.6:**
- j1, j2, j4, j5, j6, j7, j8, j9 and G-J, end to end.
- The state table's rows with real timing holds: 2 (g0's leave held), 5a (E untaken past 8 mails) (rev 0.2.5: through a real keeper the end still comes before the insert with 200 mails ahead of it, so the row pins that, and the admission's refusal of an ended attempt is pinned on the model), 5a′, 5b, 5c, 5d, 7, the late success, J's reply held while the budget fires, and more than 64 requests.
- C1–C4, the attempt's one writer:
  - **C1 (both):** a disconnect lands between J's start and its `keeperStarted`/`admitted`. Never admitted after the end, one answer, no player left with no session.
    - Mutant, calls: drop `markEnded` in `removeSession`.
    - Mutant, mail: post E from a Task, with a hold on that Task so the post lands after J's insert (the order the mutant allows, forced).
  - **C2 (mail, lint or structural):** in a mail-mode land, no path reads or writes `JoinAttemptEnd`'s end and stage group (A6: `ended`, the stage, `expire()`, the inserted mark, the two closures), and there is no void wake and no lane item for a join. The mailbox group (the flip, the frames, answered-by-close, the start key) is still used.
    - Mutant: a mail-mode path calls `markEnded` (or `advance`).
  - **C3 (both):** the budget against J's progress in A5's three windows. One answer each, and past `ledgerRead` the router gets the timeout.
    - Mutant, mail: the stage written outside the reply's step.
  - **C4a (mail):** J's reply is a refusal or a not-admitted insert, and the budget's expiry lands in the same window, both orders. The first step decides; the router gets one answer.
    - Mutant: decide `outcomeReceived` outside the reply's step.
  - **C4b (mail):** an admitted success. The budget doesn't decide it at all, in either order: the success is the answer.
    - Mutant: the expiry posts E for an admitted attempt.
  - **C5 (mail):** the budget expires while the admission is in flight (held at `.admitJoinEntry`): one timeout, no start and no J, the mark gone after the refused admission. And the budget expires before the router's `isCurrent` check: no mark is written.
    - Third case: the admission arrives and is refused (CanJoin denies), its record dropped, and the budget expires before `admitJoin` returns to the router. The expiry finds no record and leaves the join to its handler, so the denial is the one answer, not a timeout.
    - Mutant: the key recorded only at the start (that expiry answers a timeout and closes).
    - Fourth case: the expiry's query is held at the adapter while the handler reaches the call. One timeout, no J.
    - Mutant: the call's segment checks only `isCurrent`, not `expiring`.
    - Every case ends with no `endedBeforeAdmission` left for the session.
    - Mutant: a marked admission leaves its mark.
    - Mutant: no mark (the late admission posts J).
    - Mutant: a mark without `admissionInFlight` (an end before the check leaves a mark nobody reads; the row reads the table empty).
  - **C6 (both):** the router refuses the handshake of a session whose admission is in flight, and the forward reaches the adapter first (the admission held at `.admitJoinEntry`). No OnJoin, no OnLeave, one answer. The same through a land's stop (`leaveAndClose`). Second half: the same with the client's own disconnect, refused at the start's connection read.
    - Mutant, mail: the forward carries no attempt number.
    - Mutant, calls: drop `markEnded` in `removeSession` (this is C1's).
  - **C2 also:** a mail-mode disconnect takes no land-lane place and starts no Task awaiting the keeper's leave.
    - Mutant: queue the disconnect on the land lane.
- **r7 (mail), the adapter's settle:** 100 bound sessions end at once (Q3's real-path row, more than 64 released inputs). The harness settle returns only after every E's reply has arrived and every released input has stepped; every player leaves once. Two held states besides:
  - only a released input behind a full batch keeps the settle open (every credit taken). Mutant: the settle ignores released inputs;
  - only a credit in transit, or a reply posted but not taken, keeps it open (no input released). Mutant: the settle ignores the credit tables;
  - a reply that crosses between the keeper's read and the adapter's: the second read sees it. Mutant: one read, no re-read.
- **r8 (mail), a second attempt while the first one's end is held in OnLeave:** it waits at the keeper and is admitted after the end's reply; the land's log shows the leave, then the join.
  - Mutant: J posted before E (or E from a Task): the keeper answers `alreadyJoined`.
- **r9 (mail), a second end:** the budget posts E, then the session disconnects. One E is posted, the disconnect waits for its reply, and the shutdown reads `ran to result` from it.
  - Mutant: assert on deciding twice instead of posting twice (the DEBUG assert fires on a normal order: cloud).
- The budget rows of #1764 (`JoinBudgetStepTests`, R1-b among `JoinStartEndTests`) in both modes.

**With 1c-2, #1763's rule (O5, decided; both modes, D3 mail only):**
- **D1:** the land fails while an OnLeave resolver is held. The others are closed with 4016, finalize and destroy run, and the land ID can be joined again.
  - Mutant: membership ends after the held leave.
- **D2:** a join in flight at the failure is answered once, `landClosed`. Its late reply is counted.
  - Mutant: wait for J's reply.
- **D3:** E posted before the failure. The record drops at the failure without waiting for E's reply; a late reply is counted.
  - Mutant: keep the record until E's reply.
- **D4:** a stop while a leave is held, then the failure. Destroyed once.
  - Mutant: the stop's held leave keeps the land's end waiting after the failure.

## 5. What waits for 1b-3 and 1b-4

- **1b-3** (E by mail, the credit table and its teardowns, the match rule): 1c-1's record needs E's reply type and the credit. 1c-2's E posts need the whole of it.
- **1b-4** (J by mail, its begin, its accept): 1c-2's J post and the end-to-end rows j1, j2, j9 and G-J need it. 1c-1 needs only J's reply type (O2).
- **Neither:** census P1, and this plan's review. 1c-1 can start on the record's steps once 1b-3's reply types are there (Review).

## Probes

- [`Notes/plans/probes/2026-12-22-cut1-1c-adapter-mail/P1-r8-calls-mode.md`](probes/2026-12-22-cut1-1c-adapter-mail/P1-r8-calls-mode.md) and [output](probes/2026-12-22-cut1-1c-adapter-mail/P1-r8-calls-mode.out), r8's calls-mode side, run once at `dee48e603` (macOS, debug): a same-session direct rejoin inside a refused attempt's held owed leave was refused at once with `alreadyJoined` (the keeper's #1188 rule; the entry was still there), with no wait on the lane.

- To run before 1c-2 (not run yet):
  - P1, the census for O4: every `removeSession` caller at 1c-2's base, whether it forwards an end to the adapter, and whether any removes a session that has an attempt but no `bound`; and the lookup that finds no live adapter (`liveAdapter(of:)` nil, `T/LandRouter.swift:92`) while an attempt exists.
  - #1746's P6: the copies of the start key after a record settles.
  - #1746's P7: the rows that need an end not yet taken.

Probes: none — the note on the caller's cancel (1c-3) restates what the seven rows named there check and who calls `keeper.join`; it changes no design.

Probes: none — the early-end marks as a set (1c-3, #1787) rest on a row and mutants, not on probe files: the row "O3: two ended attempts of one session ID are both refused, in either order" is red with one mark per session (attempt 1 was let in, in both orders) and when a session's empty set isn't removed after its last mark (the table isn't empty; five more rows are red there). Both mutants, and 30 of 30 loaded runs of the mail suites, ran on Linux in debug at 51278048f. A reused session ID is outside the contract: `docs/transport/README.md`, "One `SessionID` per connection" (#652).

Probes: none — revision 0.2.5's claims rest on 1c-2 part 2's rows and mutants, run on macOS in debug, and on source reading, not on probe files. The start's key instead of `lastArrivedAttempt`: a row of the first form failed because the number was still there after the session's disconnect, and that the router unbinds such a session is source reading (`LandRouter.endAttempt`); C5's rows pin the new form, and the mutants `nomark`, `markstays` and `keyifletin` are red. That no start is queued behind the router's end is source reading (no await between the mark and the disconnect's begin). A server's close as an end: rows 7a and 7b, mutant `closeonlymarks` red. The abandoned land: the row for a disconnect that waits when the land ends, in its three forms, mutant `abandonwaits` red. The host's removal through `.endSession`: source reading, row 3a, mutant `noremovalend` red. The connection that ended before the reply is the maintainer's decision; rows r2, r2h, r2b, r3 and r1s by mail pin it. Row 5a: a real keeper with 200 mails ahead of the end voided the join before the insert, as the row pins; without a resolver the same was seen in one run, which no row keeps.

Probes: none — apart from P1 above, revision 0.2 is source reading at `3a389f48` and `8084693d` (`decideJoinAnswer` and its cells for A4's table; the settle helper's one pass for A7) (the router's segment from `isCurrent` to `admitJoin`, `validateStart`'s connection read); its rule is pinned by C5 and C6 with their mutants, and C6's second half pins the one assumption.

Probes: none — revision 0.1 folds Review's first read, from the source at `d48353483`'s base; its new claims (O3's mark, A4's cases, A6's split, A7's settle) are each pinned by a row with a mutant (C5, C6, C2, r6, r7), and P1 remains before 1c-2.

Probes: none — revision 0 is a plan from source reading at `3a389f48` and the two base documents; its load-bearing assumptions (O4, A4's settle order) are named with the census or row that settles them before code.

Probes: none — revision 0.2.4's three corrections are 1c-1's rows, each red on the ledger before its fix.

Probes: none — revision 0.2.3's two rules for r1 come from 1b-4's review: that a land's own `landClosed` reaches the reply was run there (row `theLandRefuses`), and the lost admission answer is source reading (`callOutReporting` drops it on a re-entry); r1 pins both in 1c-2.

Probes: none — revision 0.2.2 reports the 1b plan's P2; r1's mapping is source reading (`LandRouter`'s failure branch, `AdapterErrorMapping.joinErrorResponse`).

Probes: none — rev 0.2.1 moves a test obligation from 1b-4 to 1c-3; no new claim.
