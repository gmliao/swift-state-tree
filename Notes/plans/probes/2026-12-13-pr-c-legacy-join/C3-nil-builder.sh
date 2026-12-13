#!/usr/bin/env bash
# #1333 PR C plan, C3-nil-builder. Applies the probe patch below on a throwaway branch at 849e82e28b6a0de3f21bbe6dfe412fb2cf4658b8 and runs:
#   swift test --skip-build --filter probeNilJoinResponse 2>&1 | grep -E 'PROBE-NIL|Test run with'
# Usage (from the repo root, on a clean tree): bash Notes/plans/probes/2026-12-13-pr-c-legacy-join/C3-nil-builder.sh
set -euo pipefail
git checkout -q --detach 849e82e28b6a0de3f21bbe6dfe412fb2cf4658b8
git apply <<'PATCH'
diff --git a/Sources/SwiftStateTreeTransport/LandRouter.swift b/Sources/SwiftStateTreeTransport/LandRouter.swift
index b97caa985..07a893a55 100644
--- a/Sources/SwiftStateTreeTransport/LandRouter.swift
+++ b/Sources/SwiftStateTreeTransport/LandRouter.swift
@@ -1,4 +1,7 @@
 import Foundation
+
+/// PROBE only.
+nonisolated(unsafe) package var probeNilJoinResponse = false
 import SwiftStateTree
 import Logging
 
@@ -1125,6 +1128,7 @@ public actor LandRouter<State: StateNodeProtocol>: TransportDelegate {
         // The land's list (the adapter's effective one, checked above).
         let features = adapter.stateUpdateFeatures
         let joinResponse: @Sendable (PlayerID, Int32) -> Data? = { playerID, playerSlot in
+            if probeNilJoinResponse { return nil }  // PROBE: a JoinResponse that doesn't encode
             let response = TransportMessage.joinResponse(
                 requestID: requestID,
                 success: true,
@@ -1247,6 +1251,7 @@ public actor LandRouter<State: StateNodeProtocol>: TransportDelegate {
 
             // 2. Send initial state snapshot AFTER JoinResponse
             // syncStateForNewPlayer automatically manages initialSyncingPlayers via withInitialSync
+            print("PROBE-NIL router-not-in-turn branch (LR:1251)")
             await holds.at(.sendingInitialSync)
             await adapter.syncStateForNewPlayerNotInTurn(playerID: joinResult.playerID, sessionID: joinResult.sessionID)
 
diff --git a/Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift b/Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift
index 40f6b1574..b2691cf43 100644
--- a/Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/LandRouterJoinAttemptTests.swift
@@ -252,6 +252,27 @@ private struct AttemptHarness {
 
 @Suite("LandRouter: one join attempt at a time, no ghost join (#97, #99)")
 struct LandRouterJoinAttemptTests {
+    @Test("PROBE: a router join whose JoinResponse builder returns nil")
+    func probeNilJoinResponse() async throws {
+        let h = try await AttemptHarness.make()
+        let session = SessionID("s-nil")
+        let connection = await h.connect(session)
+        SwiftStateTreeTransport.probeNilJoinResponse = true
+        defer { SwiftStateTreeTransport.probeNilJoinResponse = false }
+        await h.router.onMessage(try h.joinFrame("join-nil", player: "p1"), from: session)
+        let answered = await connection.waitForJoinResponse()
+        await h.adapter.waitForOutboundIdleForTesting()
+        let frames = await connection.frames
+        let kinds = frames.map { data -> String in
+            if let m = try? JSONDecoder().decode(TransportMessage.self, from: data) { return "message:\(m.kind)" }
+            if let u = try? JSONDecoder().decode(StateUpdate.self, from: data) {
+                switch u { case .firstSync: return "firstSync"; case .diff: return "diff"; case .noChange: return "noChange" }
+            }
+            return "other(\(data.count) bytes)"
+        }
+        print("PROBE-NIL answered=\(answered) frames=\(kinds) joined=\(await h.adapter.isJoined(sessionID: session)) players=\(await h.players) inTurnAdmissions=\(await h.adapter.inTurnAdmissionCountForTesting) closed=\(await connection.closed)")
+    }
+
     @Test("A second join during the first is answered JOIN_IN_PROGRESS; the first completes alone")
     func secondJoinInProgress() async throws {
         let h = try await AttemptHarness.make()
PATCH
swift build --build-tests
swift test --skip-build --filter probeNilJoinResponse 2>&1 | grep -E 'PROBE-NIL|Test run with'
git checkout -q -- . && git checkout -q -
