#!/bin/bash
# Survey probes: git grep only, no build.
set -u
M=origin/main; W3=origin/wip/b31c-pr3; W1=origin/wip/b31c-pr1; B0=fe2bf9200
echo "# commit $(git rev-parse $M) · git grep, no build (main) · wip/b31c-pr3 $(git rev-parse --short $W3) · wip/b31c-pr1 $(git rev-parse --short $W1) · 0b $B0"
echo "## Q1 the DEBUG log tripwire traps only in a commit's part 3 (FlowTripwire.userCode)"
git grep -n 'FlowTripwire.userCode' "$M" -- Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift
git grep -n -A6 'static func userCode' "$M" -- Sources/SwiftStateTurns/FlowTripwire.swift | head -8
echo "## Q2 logAfterCommit defers only during a sync commit; else emits now"
git grep -n -A5 'if commitLogs != nil' "$M" -- Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## Q3 per-site #1705 fixes (isolated log jobs) on the in-flight branches"
for r in "$B0" $W1 $W3; do echo "$r: $(git grep -c '#1705\|Run it after handoff\|in its own job' "$r" -- Sources | awk -F: '{s+=$NF} END{print s+0}') comment sites"; done
echo "## Q4 runOwed: C5 is a debug check (runningOwed flag), the release build has none"
git grep -n 'C5 is a debug check' "$M" -- Sources/SwiftStateTurns/TurnActor.swift
echo "## Q5 an entry takes the mailbox before its step; checkedQuery returns nil on refusal"
git grep -n 'if began { beginEntry(entry) }\|guard acceptsEntry(in: domain) else { return nil }' "$M" -- Sources/SwiftStateTurns/TurnActor.swift
echo "## Q6 lagQuery: nil from checkedQuery is silent (no land failure) unless refusesNestedCoreEntry stopped it"
git grep -n -A3 'func lagQuery' "$M" -- Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## Q7 coreSend is @discardableResult"
git grep -n -B1 'func coreSend' "$M" -- Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## Q8 settle keeps model writes"
git grep -n "a link body's writes to the model stay" "$M" -- Sources/SwiftStateTurns/Flow.swift
echo "## Q9 the adapter's flowFinalCheck is constant nil"
git grep -n 'func flowFinalCheck' "$M" -- Sources
echo "## Q10 routes to the socket at wip/b31c-pr3"
echo "writer consumer:"; git grep -n 'await transport.sendSessionFrames(frames)\|await transport.closeSessionAfterQueuedFrames(' "$W3" -- Sources/SwiftStateTreeTransport/OutboundWriter.swift
echo "public send (.player reads playerSessions, no generation):"; git grep -n 'public func send(_ message: Data, to target: EventTarget)\|case let .player(playerID):' "$W3" -- Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "direct transport.close* outside the writer (adapter, router):"
for f in TransportAdapter.swift LandRouter.swift; do echo "$f: $(git grep -nE 'await transport\.close(Session|WithoutThrowing|SessionAfterQueuedFrames)\(' "$W3" -- Sources/SwiftStateTreeTransport/$f | wc -l | tr -d ' ')"; done
echo "Sources callers of Transport.send/sendBatch with .player:"; git grep -nE '\.send\([^)]*\.player|sendBatch' "$W3" -- Sources | grep -v 'func sendBatch\|/// \|sendBatch(frames' | grep -v CountingTransport || echo none
echo "test callers:"; git grep -nE 'transport\.send\(.*\.player\(' "$W3" -- Tests | head -6
echo "## Q11 default sendSessionFrames ignores generations"
git grep -n 'ignores generations' "$W3" -- Sources/SwiftStateTreeTransport/Transport.swift
echo "## Q12 unfenced (nil-generation) closes/ends at wip/b31c-pr3"
git grep -nE 'connectionGeneration: nil|generation: nil' "$W3" -- Sources/SwiftStateTreeTransport | grep -vc '///'
echo "## Q13 the router's join error sends on the transport directly (deliver), outside any writer"
git grep -n 'private func deliver(_ data: Data' "$M" -- Sources/SwiftStateTreeTransport/LandRouter.swift
git grep -n 'await transport.sendSessionFrames(\[' "$M" -- Sources/SwiftStateTreeTransport/LandRouter.swift
echo "## Q14 WST's per-socket tombstone: a frame after the close marker is dropped"
git grep -n -A3 'private func enqueue(_ data: Data, kind: WebSocketFrameKind, into queue: SessionSendQueue)' "$M" -- Sources/SwiftStateTreeTransport/WebSocketTransport.swift
