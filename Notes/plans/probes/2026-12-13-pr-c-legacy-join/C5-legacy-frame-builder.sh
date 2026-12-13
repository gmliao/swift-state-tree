#!/usr/bin/env bash
# #1333 PR C plan, C5: the adapter's own join frame (enableLegacyJoin) with a builder (D1(b)):
# the legacy JoinResponse's fields and encoder as the builder; prints each frame join's completedInTurn.
# Usage (repo root, clean tree): bash Notes/plans/probes/2026-12-13-pr-c-legacy-join/C5-legacy-frame-builder.sh
set -euo pipefail
git checkout -q --detach 849e82e28b6a0de3f21bbe6dfe412fb2cf4658b8
git apply <<'PATCH'
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index c7dc8f8fb..98cae1271 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -7493,14 +7493,26 @@ package actor TransportAdapter: TransportDelegate {
         }
 
         do {
+            // PROBE C5 (D1(b)): the legacy JoinResponse's fields and encoding, as a builder.
+            let encoder = messageEncoder, features = stateUpdateFeatures
+            let builder: @Sendable (PlayerID, Int32) -> Data? = { playerID, playerSlot in
+                try? encoder.encode(TransportMessage.joinResponse(
+                    requestID: requestID, success: true, playerID: playerID.rawValue, playerSlot: playerSlot,
+                    encoding: encoder.encoding.rawValue, reason: nil,
+                    stateUpdateFeatures: features.isEmpty ? nil : features
+                ))
+            }
             if let joinResult = try await performJoinAnyPath(
                 playerSession: playerSession,
                 clientID: clientID,
                 sessionID: sessionID,
-                authInfo: jwtAuthInfo
+                authInfo: jwtAuthInfo,
+                joinResponse: builder
             ) {
                 playerID = joinResult.playerID
                 joinSucceeded = true
+                print("PROBE-C5 completedInTurn=\(joinResult.completedInTurn)")
+                if joinResult.completedInTurn { return }
                 await completeJoinSuccess(
                     requestID: requestID,
                     sessionID: sessionID,
PATCH
swift build --build-tests
swift test --skip-build --no-parallel --filter SwiftStateTreeTransportTests 2>&1 | grep -E 'Test .* started|PROBE-C5|recorded an issue|Test run with'
git checkout -q -- . && git checkout -q -
