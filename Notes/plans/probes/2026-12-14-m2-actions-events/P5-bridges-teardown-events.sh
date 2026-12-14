#!/usr/bin/env bash
# P5 (M2 plan rev 2): the session-end sites rev 1 missed, the registration refusals, the
# teardown (no core close), the event intake's rejection, and the inbound chain (no cancel)
# (Codex r1 M2, M3, S2; Review r1 nit on k1).
set -euo pipefail
T=Sources/SwiftStateTreeTransport
TA=$T/TransportAdapter.swift
echo "== the supersede ends the old session's state, not through sendFinalFrameAndClose"
grep -n "    private func endSupersededSession(_ old: SessionID, of playerID: PlayerID, newSessionID: SessionID?) {\|        // Not \`sendFinalFrameAndClose\`: it would mark the join attempt closed" "$TA"
echo "== the writer-ceiling close: ends each addressed session, closes by ID"
grep -n "        for sessionID in addressed {\|            closeSessionDetached(sessionID, generation: nil)" $T/TransportAdapter+Outbound.swift
echo "== the registration refusals: each ends only the refused connection, never a live other one"
grep -n "            if !isAnotherConnection(sessionID, generation: acceptedConnectionGeneration) {\|                if !isAnotherConnection(sessionID, generation: acceptedConnectionGeneration) {" "$TA"
echo "== the teardown: ends tickets and the membership epoch; no core close, no endAll"
s=$(grep -n "    package func endSessionTicketsForTeardown() {" "$TA" | cut -d: -f1)
grep -n "    package func endSessionTicketsForTeardown() {" "$TA"
awk -v s="$s" 'NR>s && NR<s+16 { if (/endAll|coreSend|close\(/) { sub(/^[ \t]+/, ""); print NR": "$0 } }' "$TA"
echo "== the event intake: a LandInputRejection is expected and gets no error frame"
grep -n "                    } catch let rejection as LandInputRejection {\|                        // has no reply to fail, so no error frame is sent." "$TA"
echo "== NIO's inbound chain: no cancel anywhere in it"
c=$(grep -c "cancel" Sources/SwiftStateTreeNIO/InboundTaskChain.swift || true)
echo "InboundTaskChain.swift cancel mentions: $c"
