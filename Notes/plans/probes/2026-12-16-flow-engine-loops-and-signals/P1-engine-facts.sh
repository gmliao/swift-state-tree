#!/usr/bin/env bash
# P1 (#1637, plan rev 0): what today's flow engine gives a link, read from the source at the
# commit checked out (git grep, no build). Each check prints the lines it rests on.
set -uo pipefail
F=Sources/SwiftStateTurns/Flow.swift
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
echo "== a: a gate's body gets the model by value; apply and validate get it inout"
grep -n 'case gate(String, maxRuns' -A1 "$F"
grep -n 'case apply(String, apply: @Sendable (inout M' "$F"
grep -n 'switch body(self, frame, record.value, woke)' "$F"
echo "== b: a record's link index only moves forward (every write)"
grep -n 'record\.link [-+]\?=' "$F"
echo "== c: a gate's failed request goes to onFailure; the body never sees the failure"
# shellcheck disable=SC2016 # the backticks are the source text grep looks for
grep -n 'A failed request (`run` threw), or one past' -A1 "$F"
echo "== d: one gate run returns one thing: a request, a timer, a wait or open"
grep -n '^package enum FlowGateStep' -A12 "$F" | grep -n 'case '
echo "== e: the record has a request slot and a timer slot apart"
grep -n 'package var inFlight: RequestID?\|package var timerAt: TurnInstant?' "$F"
echo "== f: no entry carries an outside event into a live instance; the host's only entries that pick instances end them"
grep -n 'func flowSignal' -r Sources || echo "(no flowSignal)"
grep -n 'package mutating func flowEnd(where\|package mutating func flowEndStale\|package mutating func flowEndAll(_ turn' "$F"
echo "== g: a frameless host's route discards what the entry returns (handoffs)"
grep -n 'package mutating func flowRoute(_ input: Input, _ turn: inout Turn<Self>) -> Bool' -A3 "$F"
echo "== h: a late result reports only that it was a flow's: no definition or link"
grep -n 'package mutating func flowRouteLate(_ input: Input) -> Bool' -A4 "$F"
echo "== i: a filed call's definition name is internal to the engine's module"
grep -n '^package struct FlowCall' -A16 "$F" | grep -n 'let name\|let owner\|package let definition\|package let link'
echo "== j: the three hand-rolled chains, by key"
grep -n 'case inboundDrain(UInt64)\|case freeze\b\|case freezeResume(UInt64)' Sources/SwiftStateTreeTransport/AdapterMachine.swift
