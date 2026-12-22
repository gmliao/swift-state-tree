"""P1-authority-census: the source lines the authority map and cut 1's inventory cite.

Run at the repository root: python3 -I Notes/plans/probes/2026-12-22-authority-map-cut1/P1-authority-census.py
For each anchor, the line must hold the given text. It prints `ok` or `MISS`, then the line.
This is a source census only: it shows where a fact is written or decided, not any scheduling.
"""
from pathlib import Path
import sys

T = "Sources/SwiftStateTreeTransport/"
R = "Sources/SwiftStateTree/Runtime/"
N = "Sources/SwiftStateTreeNIO/"

ANCHORS = [
    # A. Shared objects with more than one writing machine (two-machine state).
    ("A1 JoinAttemptEnd: lock-shared, no owner", T + "JoinTimeout.swift", "final class JoinAttemptEnd"),
    ("A1 its inserted mark, written by the keeper", T + "JoinTimeout.swift", "func markInserted"),
    ("A1 its budget expiry, the adapter's", T + "JoinTimeout.swift", "func expire"),
    ("A1 its end, marked by the router", T + "LandRouter.swift", "end.markEnded()"),
    ("A1 the closures handed to the keeper", T + "TransportAdapter.swift", "attemptEnded = { end.isEnded }"),
    ("A1 the keeper calls inserted in its insert", R + "KeeperJoinFlow.swift", "row?.inserted?()"),
    ("A2 the caller flag the keeper reads", R + "KeeperJoinTypes.swift", "var callerCancelled: Bool"),
    ("A2 the facade's cancel sets it", R + "KeeperOwner.swift", "cancellation.set()"),
    ("A3 joining.consumed, written by a keeper callback", T + "TransportAdapter.swift", "func noteJoinInputsConsumed"),
    ("A4 the output gate closed by the keeper", T + "TransportAdapter+LandKeeperTransport.swift", "func closeOutputs"),
    ("A5 credits: one lock, two sides", R + "KeeperCredits.swift", "func postVoid"),
    ("A6 the entry-notice sink's recovery, the adapter's", R + "KeeperEntryNotices.swift", "func recoverAfterMailboxTake"),
    # B. Adapter copies of keeper facts (land-level state in the adapter).
    ("B1 adapter players mirror", T + "AdapterMachine+Sessions.swift", "sessionsByPlayer"),
    ("B2 adapter entry generations", T + "AdapterMachine+Sessions.swift", "admittedTickets"),
    ("B3 the .membership land lane", T + "AdapterMachine.swift", "landLane"),
    ("B4 the land-closing latch", T + "TransportAdapter.swift", "landClosingLatch"),
    ("B5 own entry leaves, written in a Task", T + "TransportAdapter.swift", "ownEntryLeaves"),
    # C. Keeper-owned state and its notices.
    ("C1 keeper players", R + "KeeperModel.swift", "var players"),
    ("C2 the insert", R + "KeeperJoinFlow.swift", "players[player] = entry"),
    ("C3 a leave's removal notice", R + "LandKeeper.swift", ".removed("),
    ("C4 the drain flag, read off-turn", R + "LandKeeper.swift", "var isDraining: Bool"),
    # D. Cut 1's six behaviours, today's decision points.
    ("D1 disconnect: the adapter picks the keeper call", T + "TransportAdapter.swift", "func keeperLeave"),
    ("D1 its awaited leave", T + "TransportAdapter.swift", "try await keeper.leaveEntry(playerID: playerID, generation: memberEntry)"),
    ("D2 void: the adapter cancels the join handle", T + "TransportAdapter.swift", "handle?.cancel()"),
    ("D2 void: the keeper's wake post", R + "LandKeeper.swift", "func wakeVoidedJoins"),
    ("D3 newest-wins: the keeper's takeover at intake", R + "KeeperJoinFlow.swift", ".takeOver"),
    ("D3 newest-wins: the adapter's own supersede", T + "TransportAdapter.swift", "func supersedeSessions"),
    ("D3 the keeper's kick into the adapter, in its step", R + "KeeperMachine.swift", "retireSessionInStep"),
    ("D4 flip timeout: the adapter's flow", T + "TransportAdapter+Flows.swift", "flipTimeout"),
    ("D4 the router's join budget", T + "LandRouter.swift", "answerJoinBudget"),
    ("D5 post-land-end: the keeper refuses a draining commit", R + "KeeperJoinFlow.swift", "isDraining"),
    ("D5 post-land-end: the adapter's latch answer", T + "TransportAdapter.swift", "landClosingLatch"),
    ("D6 last-session clear: the adapter decides", T + "TransportAdapter.swift", "func clearPlayerStateIfLastSession"),
    # E. Router, manager, host: single writers and the one unguarded write.
    ("E1 the manager publishes a land with its single-flight", T + "LandManager.swift", "creations.finish"),
    ("E2 the keeper decides an empty land's end; the manager reacts", T + "TransportAdapter+LandKeeperTransport.swift", "onLandDestroyed"),
    ("E3 the router's bind, guarded by a ticket", T + "LandRouter.swift", "sessionToBound[sessionID] ="),
    ("E4 the host's lifecycle", N + "NIOLandHost.swift", "Lifecycle"),
    ("E5 replay settings written after an await", N + "ReevaluationFeature.swift", "maxReplayTicksByLandType[landType] = reevaluation.maxReplayTicks"),
    # F. Revision 0.1: R-O3's identity, B6's re-read, Q3's fixed ring.
    ("F1 the entry's router attempt", R + "KeeperModel.swift", "var routerAttempt: UInt64?"),
    ("F2 the join attempt's router attempt", R + "KeeperMembership.swift", "routerAttempt: UInt64? = nil) {"),
    ("F3 noteSessionLeft compares player and session", R + "KeeperMembership.swift", "where record.sessionID == sessionID && record.requested == player"),
    ("F4 B6's re-read in the clearing segment", T + "TransportAdapter.swift", "members.sessionIDs(for: playerID)"),
    ("F5 the mailbox ring is sized at creation", "Sources/SwiftStateTurns/TurnMailbox.swift", "slots = Array(repeating: nil, count: capacity + creditLimit)"),
    # G. Revision 0.2: the leave's answer on a tick land, the keeper's mailbox capacity.
    ("G1 a tick land answers the leave at its append", R + "KeeperLeaveFlow.swift", "    case applied"),
    ("G2 the keeper's core passes no mailbox capacity", R + "LiveLandTurns.swift", "mailCreditLimit: LandTurnCoreLimits.mailCreditLimit)"),
    ("G4 leaveBegin, which answers .done when there is nothing to leave", R + "LandKeeper.swift", "func leaveBegin"),
    ("G3 the default mailbox capacity is 8", "Sources/SwiftStateTurns/TurnCore.swift", "public init(machine: M, behavior: M.Behavior, queueLimit: Int, maxReleasesPerBatch: Int, clock: some TurnClock, mailboxCapacity: Int = 8"),
]


def first_hit(path, needle):
    lines = Path(path).read_text().splitlines()
    for n, text in enumerate(lines, 1):
        stripped = text.strip()
        if needle in text and not stripped.startswith("//"):
            return n, stripped
    return None


def main():
    misses = 0
    for label, path, needle in ANCHORS:
        hit = first_hit(path, needle)
        if hit is None:
            misses += 1
            print(f"MISS {label}: {path} {needle!r}")
        else:
            n, text = hit
            print(f"ok   {label}: {path}:{n} {text[:110]}")
    print(f"anchors: {len(ANCHORS)}, missing: {misses}")
    return 1 if misses else 0


if __name__ == "__main__":
    sys.exit(main())
