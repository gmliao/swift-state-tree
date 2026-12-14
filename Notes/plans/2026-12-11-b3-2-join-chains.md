# B3-2: the join's start and end as chains on the adapter's core (#546)

**Status:** rev 1 (2026-12-11): rev 0 plus two corrections from the code (§2.1's commit link, §2.2's window), each marked. Parent: `2026-12-10-b3-membership-on-the-core.md` (rev 4), its B3-2 slice, narrowed to the hand-written fences left after B3-1 (#1262, #1267, #1269) and #1295. Read at origin/main `fa30cb6e`, with #1305 (#1295) at `dbcbda13` not yet merged; the code lands after #1305 merges, and its line numbers move with it.

**Decisions this plan builds on:**

- 2026-12-11, Main: B3-2's scope is the adapter's hand-written fences around the join: the two past-commit epoch compares and `_registerSessionImpl`'s two `ifCurrent`. The router and the other `ifCurrent` sites are out of scope (§4).
- 2026-12-11, maintainer: review is tiered by risk. A pure deletion gets Review plus CI; a behavior change gets the full track. Delete commits stay apart from behavior commits.
- 2026-12-11, maintainer: every test wait is bounded (`within:`).

## 1. What is there

| Site | What it fences | Why it is by hand |
|---|---|---|
| TA:4249, `enqueueMembership`'s body task | a join start's grant whose epoch a teardown ended between the commit and the body (`.epochEnded`) | The start's body is a nonisolated `operation`, run by the item's last link (`wait`, the commit) through `MembershipItems.run` → `box.grant(epoch:)`. Past the commit, the stale sweep (`flowEndStale` → `staleGeneration`, which skips past-commit instances) no longer ends the instance. |
| TA:3065, `startJoinQueued`'s first check | the same, on the adapter, in the segment of the body's acts | The operation hops onto the adapter after the grant, and a teardown can run in that hop. |
| TA:2113, TA:2117, `_registerSessionImpl` | the `connectionGenerations` write after `await webSocketTransport.registerSession(_:for:)` | A disconnect, supersede or teardown during that await ends the session ticket, and the write must not bring back an entry (#531). |

`_registerSessionImpl` has one caller, `finishJoinQueued` (TA:3283): every admitted join's end registers through it. The public registration takes #1269's register chain and never reaches it. So it is rewritten, not deleted.

The keeper's flip and old-join deletion (`2026-12-11-flip-join-to-flow.md`, F1/F2) touch none of these sites: their deletions and stale checks are keeper-side.

## 2. The design

The template is #1269's register chain (`AdapterFlows.register`, TransportAdapter+Flows.swift:298): `laneLinks` (the session lane, `.membership`, the queued hold, the lane gate with #1295's deadline), then `.prepare` links whose workers make the port calls, and acts on the adapter's state only through the fenced `worker.act { access in … }`.

**The fence that makes the compares go.** `flowAct` (Flow.swift:2917) reads the instance's generation with `staleGeneration(…, pastCommitToo: true)`: an act is refused under a moved epoch at any link, past the commit too. `FlowGenerationTests.swift:218` pins it (`staleActIsRefusedInItsSegment`, `pastCommit: true`). Only the sweep skips a past-commit instance; the act doesn't. So a body that acts through `worker.act` needs no compare of its own.

### 2.1 B3-2b: the join start (the epoch compares)

The start becomes its own chain, `AdapterFlows.joinStart`, stamped with `.membershipEpoch` as today (#1266):

- `laneLinks`, unchanged: lanes, queue, the lane gate and R2's deadline.
- Rev 1 correction: the commit stays before the worker, as today. #1305's R1-b pins that a start held at `.joinStartEntry` is past its commit (the budget's expiry keeps it, and `isEnded` refuses it in the act); `start` as the commit would have the expiry end it instead. S1 still holds: the act is fenced past the commit (P1).
- `run`, the commit (a `.validate`, where the membership item's `run` commits today), then `start` (`.prepare`), the last link: its worker holds at `.joinStartEntry`, then runs **one fenced act** with today's synchronous part of `startJoinQueued`:
  - R1's `attemptEnd?.isEnded`, the #1159 reused-ID check, `staleJoinAttempt`, the one-attempt rule;
  - `memberJoinAttempts`, `markKeeperJoinStarted`, `keeper.makeJoin` (synchronous) and the `JoinAttemptRecord`;
  - the completion `Task`, created in the act as today.

  The act answers the handle, or nil when it refused or the act was refused. With a handle, the worker awaits `handle.waitForIntake()`, and the link's completion ends the chain and releases the lanes, as the body's `finish()` does today.

What a teardown does then:

- **Before the act:** the act is refused (nil). No keeper join, no record, nothing to compensate. Today's `.epochEnded` and `staleJoinAttemptsRefused` answers stay; the counter moves into the chain's refusal.
- **After the act:** the keeper join has started. The instance goes on past its commit, as today's body does: the intake wait, then the end chain, which finds the ended tickets and cleans up (`.ticketEnded`, `undoClosedAdmission`). Unchanged.

So the start needs no late-result compensation. B3's §3.0 row f (the void flag, `compensate`, `handleLateResult`) belongs to the later design where the keeper join is a `.prepare` request before the commit. That design is not this slice.

`admitJoin` then begins the chain with `sendAndWait`, as `_registerSessionQueued` does, and takes the completion from the chain's answer. TA:3065 and TA:4249 go.

### 2.2 B3-2a: the join end (the two `ifCurrent`)

The end becomes `AdapterFlows.joinEnd`, unstamped as today. Ends are never epoch-fenced: the teardown's `endSessionTicketsForTeardown` ends their tickets.

- `laneLinks`, unchanged. #1190's order: an end passes other sessions' starts.
- `decide` (`.prepare`): for a join the keeper didn't admit in its step, the worker reads `keeper.entrySession(for:)`. Then one fenced act runs today's checks up to the registration: the outcome's refusal and deny, the admission's ticket or `admitJoining`. The keeper's leave on a stale entry (`leaveEntryLogged`) stays in this worker, after the act, as it is today after the check.
- `transport` (`.prepare`): with a `WebSocketTransport`, its worker calls `mapSession(_:for:connectionGeneration:)` with the attempt's accepted generation. The transport compares the generation before it writes (§3.0 row e). The answer carries the mapped generation and whether this call inserted it.
- `bind` (`.prepare`, the commit): **one fenced act** with `_registerSessionImpl`'s writes and checks, in one segment:
  - the ticket's `resolve`, the `closed` read, the rebind's renewal;
  - `applySessionPerPlayerPolicy`, `registerPlayer`, `registerClient`, `endedSessions.remove`;
  - `connectionGenerations[sessionID]` = the transport's answer (or the accepted generation for another transport);
  - `transportRegistered`.

  The act answers `.registered`, `.closed` or `.ticketEnded`. After it, the worker makes the calls the answer needs:
  - `.closed`: `undoClosedAdmission`'s keeper leave;
  - a refused bind with an inserting mapping: `unregisterSession(…, connectionGeneration:)`, as the register chain does;
  - `.registered` in turn: `requestJoinSyncTurn`.

**Rev 1 correction (the code, 2026-12-11): there is no observable window.** The keeper's in-step admission (`admitJoining`) binds the player's session before the end runs, on main and with the chain, and the connect binds the client (`connectClient`); the bind's `registerClient` rewrites that value. The reorder moves nothing a reader sees, so E3 is dropped, and the leave-owner question (who leaves the entry when a disconnect during the transport link finds no member) goes away: the session is a member then, and the disconnect takes today's leave path (E1). The paragraph below is rev 0's premise, kept for the record.

**One behavior change, on purpose (rev 0, superseded above).** Today `_registerSessionImpl` binds membership (`registerPlayer`, `registerClient`) before the transport's await. With the chain, membership is bound after the transport maps the player, in the commit's act, as #1269's register chain does. Before the bind, the session isn't a member. That is already its state while the join is in flight: the inbound is deferred until the flip, and group targets come from the adapter's membership. The change shortens a window, nothing more. Case E3 checks it.

`_registerSessionImpl` and its two `ifCurrent` go. The old `registerSession(_:for:)` on `WebSocketTransport` stays: it is public API, and the public registration uses it.

### 2.3 B3-2c: the deletions (light track)

Once neither chain uses them:
- `MembershipItems`, `MembershipItemBox` and the `items.run` worker;
- the operation closure of `enqueueMembership`, and the `grantedEpoch` parameter.

If the disconnect and registration chains (B3-1) leave `enqueueMembership` with no caller, it goes too; otherwise the generic item stays for them. This is checked when B3-2c is cut. Each deletion gets a premise line in its commit.

## 3. Tests (red first, each wait bounded)

**B3-2b:**
- **S1:** a teardown held between the lane grant and the start's act. The act is refused, no keeper join runs (`makeJoin` count 0), and `admitJoin` answers nil. Red with the act unfenced (the act body run without `worker.act`).
- **S2:** a teardown after the act, held at the intake wait. The start goes on, the end chain answers `.ticketEnded`, the entry is left once, and the lanes are free.
- **S3:** #1305's R1 and R2 cases (JoinStartEndTests, LandRouterJoinTimeoutTests) pass unchanged, through the new chain. They pin the queue, the deadline and the expiry's end.
- **The G1 cases** (`startHeldBeforeItsGateIsEndedByTheWalk` and the #1262 epoch cases) pass unchanged.

**B3-2a:**
- **E1:** a disconnect held during the transport link's await. `bind`'s act finds the ticket ended (`.ticketEnded`), `connectionGenerations` gets no entry, and the inserting mapping is undone. Red with the act's ticket read removed.
- **E2:** a reused ID connects during the transport link. `mapSession` refuses the old generation, and nothing is mapped for the new connection.
- **E3 (dropped in rev 1, see §2.2):** the window change: no group send reaches the session before `bind`, and one after it reaches it once.
- **E4:** the existing join-end cases (AdapterLateRegistrationTests, the #531 and #1159 cases, IntakeAdmittedMembershipTests' T6 rows) pass unchanged.

**Mutants** (cloud), one per removed fence:
- m1: S1's fenced act replaced by a direct call. Killed by S1.
- m2: `bind`'s ticket read dropped. Killed by E1.
- m3: the transport link passes a nil generation. Killed by E2.

## 4. Out of scope, with owners

- TA:7045, TA:7152: the action reply's `actionResponseTickets.ifCurrent`, B2 inventory row A18. It has no owner in a plan; tracked as #1312.
- TA:7766: `debugSettle`'s `debugFreezeTickets.ifCurrent`. The #129 freeze-drain exception (CLAUDE.md).
- LandRouter.swift:354: the connect's `connectTickets.ifCurrent`. The router has no turn core, so it is the sanctioned helper outside turns.
- The keeper join as a `.prepare` request before the commit, with its compensation (B3 §3.0 rows d and f). It belongs to B3's later slice, with B3-3.

## Pull requests

1. **B3-2a + B3-2b, one PR, two commits (full track):** the end chain, then the start chain, each with its red-first cases. They share `laneLinks`, the join's tests and the same two functions' neighbourhood, so one review round covers both. They don't stack: neither commit needs the other to pass its cases, and the PR can drop B3-2b if review splits it.
2. **B3-2c (light track):** the deletions, after PR 1 merges.

#546 stays open.

## Probes

Probes: none — rev 0's one load-bearing claim (P1) is settled by reading the code and its existing pin, with no new run. `Flow.swift:2917` at fa30cb6e: `flowAct` reads `machine.staleGeneration($0, core.behavior, pastCommitToo: true)`, so an act is refused under a moved epoch past the commit too. `FlowGenerationTests.swift:218` at fa30cb6e (`staleActIsRefusedInItsSegment(pastCommit: true)`: `acts == [false]`, `staleActsRefused == 1`, `committed == [7]`) pins it and is green on main's CI. The start chain's teardown cases (§2.1) rest on it. The B3-2a ordering claim (binding after the transport's mapping changes only a window in which the session is not yet flipped) is an assumption that E3 checks.

Probes: none — rev 1's two corrections come from a worker's runs of the code, macOS debug: at a0caa030 E3's `registeredClientID` read c1 during the transport step (the connect's binding), and at 59ae79e1 JoinEndChainTests 5/5 and the six join suites 147/147 passed with E3 dropped; R1-b's kept-start contract is TransportAdapterRegisterSessionTests' `expiryAfterTheGrantKeepsTheStart`, run in that filter.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
