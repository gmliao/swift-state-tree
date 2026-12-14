#!/usr/bin/env bash
# Probe P1 for the M4 plan: copies P1-timer-orders.swift into SwiftStateTurnsTests, runs it, and
# removes it. Run from the repository root, holding the build slot.
set -euo pipefail
dir=Notes/plans/probes/2026-12-14-m4-debug-freeze-on-core
target=Tests/SwiftStateTurnsTests/ProbeM4TimerOrders.swift
cp "$dir/P1-timer-orders.swift" "$target"
trap 'rm -f "$target"' EXIT
swift build --build-tests
timeout 300 swift test --skip-build --filter ProbeM4TimerOrders
