#!/usr/bin/env bash
# #1333 PR C plan, C2-reach. Applies the probe patch below on a throwaway branch at 08b6321423f7c17a3f631fc5c87f26d84f40772d and runs:
#   swift test --skip-build --no-parallel 2>&1 | grep -E 'Test .* started|PROBE-REACH'
# Usage (from the repo root, on a clean tree): bash Notes/plans/probes/2026-12-13-pr-c-legacy-join/C2-reach.sh
set -euo pipefail
git checkout -q --detach 08b6321423f7c17a3f631fc5c87f26d84f40772d
git apply <<'PATCH'
diff --git a/Sources/SwiftStateTreeTransport/LandRouter.swift b/Sources/SwiftStateTreeTransport/LandRouter.swift
index b97caa985..6d6a1ae83 100644
--- a/Sources/SwiftStateTreeTransport/LandRouter.swift
+++ b/Sources/SwiftStateTreeTransport/LandRouter.swift
@@ -1248,6 +1248,7 @@ public actor LandRouter<State: StateNodeProtocol>: TransportDelegate {
             // 2. Send initial state snapshot AFTER JoinResponse
             // syncStateForNewPlayer automatically manages initialSyncingPlayers via withInitialSync
             await holds.at(.sendingInitialSync)
+            print("PROBE-REACH router-not-in-turn")
             await adapter.syncStateForNewPlayerNotInTurn(playerID: joinResult.playerID, sessionID: joinResult.sessionID)
 
             logger.info("Join successful: session=\(sessionID.rawValue), landID=\(landID.rawValue), playerID=\(joinResult.playerID.rawValue)")
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index c7dc8f8fb..32b3c8899 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -2196,6 +2196,7 @@ package actor TransportAdapter: TransportDelegate {
         let slot = allocatePlayerSlot(accountKey: playerID.rawValue, for: playerID)
         let ticket = sessionTickets.issue(SessionLifeKey(sessionID))
         var joining = JoiningSession(playerID: playerID, playerSlot: slot, ticket: ticket)
+        if inTurn == nil { print("PROBE-REACH joining-without-inTurn") }
         if let inTurn, let response = inTurn.joinResponse(playerID, slot) {
             nextInTurnJoinOrder += 1
             joining.inTurn = InTurnJoin(
@@ -4535,6 +4536,7 @@ package actor TransportAdapter: TransportDelegate {
     /// ticket is taken before the delay, so a repair armed under an older binding retires
     /// without a turn.
     private func startDelayedFollowUpSync() {
+        print("PROBE-REACH behind-commit-repair")
         coreSend("startDelayedFollowUpSync", .repair)
     }
 
@@ -6881,6 +6883,7 @@ package actor TransportAdapter: TransportDelegate {
     /// Automatically manages initialSyncingPlayers to prevent concurrent diff updates.
     @available(*, deprecated, message: "join through LandRouter, or pass performJoin's joinResponse: so the firstSync is sent in the join's turn (#1333)")
     public func syncStateForNewPlayer(playerID: PlayerID, sessionID: SessionID) async {
+        print("PROBE-REACH public-syncStateForNewPlayer")
         await syncStateForNewPlayerNotInTurn(playerID: playerID, sessionID: sessionID)
     }
 
@@ -7545,6 +7548,7 @@ package actor TransportAdapter: TransportDelegate {
         playerSession: PlayerSession,
         joinResult: JoinResult
     ) async {
+        print("PROBE-REACH adapter-join-frame")
         _ = await withInitialSync(for: joinResult.playerID, sessionID: joinResult.sessionID) { ticket in
             await sendJoinResponse(
                 requestID: requestID,
PATCH
swift build --build-tests
swift test --skip-build --no-parallel 2>&1 | grep -E 'Test .* started|PROBE-REACH'
git checkout -q -- . && git checkout -q -
