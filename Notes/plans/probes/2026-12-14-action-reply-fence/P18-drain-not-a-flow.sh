#!/usr/bin/env bash
# P18 (M1's PR): why the drain isn't a flow of the engine (plan §2.2's assumption). Source
# locations only, no build. A drain pops a frame (a model write) and files its dispatch, then
# after the result pops again. Shows: a gate's body gets the model by value (read-only), only
# `.apply`/`.validate` links write it; a record's link index only moves forward, so links don't
# loop back to a pop; and a host maps every flow request to its effect by one static function.
set -uo pipefail
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
F=Sources/SwiftStateTurns/Flow.swift
echo "== the link kinds: apply writes (inout M), gate reads (M by value)"
grep -n "case apply(String, apply:\|case gate(String, maxRuns\|body: @Sendable (M, borrowing M.Frame, any FlowValue, FlowGateWake)" "$F"
echo "== a gate's steps: open, wait, request, after (no write, no jump)"
sed -n '/^package enum FlowGateStep/,/^}/p' "$F" | grep -n "case "
echo "== every move of a record's link index (forward only)"
grep -n "record.link += 1\|record.link = \|record.link -= " "$F"
echo "== the host's one map from a flow request to an effect"
grep -n "static func flowEffect" "$F" Sources/SwiftStateTreeTransport/AdapterMachine.swift
