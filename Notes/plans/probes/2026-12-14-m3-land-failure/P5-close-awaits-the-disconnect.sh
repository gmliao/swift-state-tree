#!/usr/bin/env bash
# P5 (M3 plan rev 0): a transport close runs the session's disconnect before it closes the
# connection, and the disconnect takes the session and .membership lanes. So the failure flow
# must hold no lane across its closes. Also: the leave chain's caller waits for the flow's end.
# Run from the repository root.
set -uo pipefail
WS=Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "== closeSession: handleDisconnection runs inside the close, before the connection closes"
s=$(grep -n "package func closeSession(_ sessionID: SessionID, with close: SessionClose, awaitingClosed: Bool)" "$WS" | cut -d: -f1)
awk -v s="$s" 'NR>=s && NR<=s+9 { print NR": "$0 }' "$WS"
echo "== handleDisconnection awaits the delegate"
h=$(grep -n "public func handleDisconnection(sessionID: SessionID) async" "$WS" | cut -d: -f1)
awk -v h="$h" 'NR>=h && NR<=h+30 && /delegate\?\.onDisconnect/ { print NR": "$0 }' "$WS"
echo "== the adapter's onDisconnect sends .disconnect and waits for the chain"
grep -n "_ = try await sendAndWait(.disconnect(item)" Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== the disconnect flow acquires the session lane and .membership"
awk '/static func disconnect\(keeper/ {f=1} f && /acquires\(MembershipHolds/ {print NR": "$0; exit}' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "== no other flow definition in the adapter acquires a lane for a close (the failure close has none today)"
grep -n "acquires(" Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "== the keeper's drain flow is uncancellable, so landDidFail's caller is never cancelled"
grep -n "uncancellable" Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
