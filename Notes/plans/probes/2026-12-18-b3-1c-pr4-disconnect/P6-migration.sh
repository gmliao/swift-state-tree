#!/usr/bin/env bash
set -euo pipefail
ref=${1:-70a667ed0}
{
    git grep -nE 'membershipQueued|disconnectBeforeDetach|queuedSignal[(]' "$ref" -- 'Tests/*.swift'
    git grep -nE 'interimAct |[.]prepare[(]"queued"|beforeRun|enqueueMapping|plan.mappingRequested|[.]droppedAfterFinish' "$ref" -- Sources/SwiftStateTreeTransport/TransportAdapter{,+Flows}.swift
    git grep -nE 'command: "|adapterFlows|TransportAdapter[+]Flows.swift":' "$ref" -- Tests/SwiftStateTurnsMacrosTests
} | sed -E 's/[[:space:]]+$//; /^[[:space:]]*[0-9]+$/d; s/^[[:space:]]+//'
