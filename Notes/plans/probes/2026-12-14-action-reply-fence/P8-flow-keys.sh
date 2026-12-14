#!/usr/bin/env bash
# P8 (rev 2): a flow instance's requests belong to the engine's keys; a host ending one asserts;
# the host ends instances with flowEnd(where:) (Codex r1 M2).
set -euo pipefail
FLOW=Sources/SwiftStateTurns/Flow.swift
grep -n "abandoned a live instance's request; flow keys are the engine's" "$FLOW"
grep -n "    package mutating func flowEnd(where matches: (FlowInstanceID, String) -> Bool" "$FLOW"
grep -n "    package mutating func flowRelease(where matches: (BarrierKey) -> Bool" "$FLOW"
