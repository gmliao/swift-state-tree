#!/usr/bin/env bash
# P6 (M2 plan rev 2.2): the facts rev 2.2 rests on, at the branch's main (Codex r3 M1-M3).
set -euo pipefail
T=Sources/SwiftStateTreeTransport
TA=$T/TransportAdapter.swift
echo "== a frame parks at .inboundRouteCall after its membership and generation were captured"
grep -n "            await holds.at(.inboundRouteCall)" "$TA"
echo "== the same-connection registration refusals"
grep -n "if !isAnotherConnection(sessionID, generation: acceptedConnectionGeneration) {" "$TA"
echo "== the post-join overflow: its encode, then the failed branch's close by ID"
grep -n "            inboundOverflowClosures += 1\|                closeSessionDetached(sessionID, generation: nil)" "$TA"
echo "== the action-error encoder's fault hook (not reached by the overflow path)"
grep -n "errorReplyEncodingFaultForTesting" "$TA"
echo "== the destroy: the teardown, then the writer's finish"
grep -n "    public func onLandDestroyed() async {\|        endSessionTicketsForTeardown()\|        await outboundWriter.finish(timeout: Self.outboundTeardownTimeout)" $T/TransportAdapter+LandKeeperTransport.swift
echo "== the teardown function"
grep -n "    package func endSessionTicketsForTeardown() {" "$TA"
