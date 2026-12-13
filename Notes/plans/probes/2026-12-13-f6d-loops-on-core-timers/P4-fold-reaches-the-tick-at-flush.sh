#!/usr/bin/env bash
# P4: a sync's fold reaches the next tick through the core object's `pendingFold`, written only by
# the flush (after the segment), and read by the loop when it sends `.tickDue`. So a sync step and
# a tick step in one entry can't hand a fold to each other unless the fold is model state.
set -euo pipefail
F=Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
echo "== every write of pendingFold on the core object"
grep -n -E 'pendingFold( = |\?\.|\.)' "$F" | grep -v '///' || true
echo "== the flush arms that write it"
grep -n -E 'case (let )?\.(fold|dropFold)' "$F"
echo "== the tick's read: the loop takes it before the .tickDue send"
grep -n -E 'takePendingFold\(\)' "$F"
