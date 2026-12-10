#!/usr/bin/env bash
# P19 (#1248 §7.5, Review MF1): a `~Copyable` Turn held `inout` by the driver is captured by the
# step's non-escaping body, which moves the step's side and outputs into the flow frame (swap), calls
# a generic engine entry that hands `&frame` to the flow's stored closure, and swaps them back. A
# second driver passes `applyInputs` a closure that captures `&turn` from the same step body.
# Each mode reports its diagnostics: `-typecheck` skips the SIL diagnostics (escapes, consume
# errors), so the program is also built with `-emit-sil` and with a full -O build, then run.
# Run from anywhere: bash P19-frame-turn-capture.sh (needs swiftc; Foundation only).
set -uo pipefail
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
src="$work/P19.swift"
cat > "$src" <<'SWIFT'
import Foundation

/// The turn: one stored value and a mutating method, not copyable (like the core's Turn).
struct Turn: ~Copyable {
    var steps = 0
    mutating func record() { steps += 1 }
}

final class Side { var writes = 0 }

/// The flow frame: the step's side and outputs, moved in for the call and moved back after.
struct Frame {
    var side: Side
    var outputs: [Int]
}

protocol FlowHost {
    associatedtype Frame
    var definition: FlowDefinition<Self> { get }
}

/// The flow's stored link body, as `FlowDefinition` keeps it.
struct FlowDefinition<M: FlowHost> {
    let body: (inout M, inout M.Frame, Int) -> Int
}

extension FlowHost {
    /// A generic engine entry that runs a link: the frame goes to the stored closure `inout`.
    @inline(never)
    mutating func entry(_ x: Int, _ frame: inout Frame, _ turn: inout Turn) -> Int {
        turn.record()
        let body = definition.body
        return body(&self, &frame, x)
    }
}

struct Model: FlowHost {
    typealias Frame = P19.Frame
    var applied = 0
    let definition = FlowDefinition<Model> { model, frame, x in
        model.applied += 1
        frame.side.writes += 1
        frame.outputs.append(x)
        return x &+ 1
    }
}

struct Store {
    var model = Model()
    var side = Side()
    var outputs: [Int] = []
}

/// The step's frame function: a non-escaping body over the model, the side and the outputs.
func step<R>(_ store: inout Store, _ body: (inout Model, inout Side, inout [Int]) -> R) -> R {
    body(&store.model, &store.side, &store.outputs)
}

func base(_ a: [Int]) -> UInt { a.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } }

/// Driver 1: the step body captures `&turn`, swaps the side and outputs into the frame, runs the entry.
func driver1(_ store: inout Store, _ turn: inout Turn, _ x: Int) -> (Int, copied: Bool) {
    step(&store) { model, side, outputs in
        let before = base(outputs)
        var frame = Frame(side: Side(), outputs: [])
        swap(&frame.side, &side)
        swap(&frame.outputs, &outputs)
        let r = model.entry(x, &frame, &turn)
        let copied = base(frame.outputs) != before
        swap(&frame.side, &side)
        swap(&frame.outputs, &outputs)
        return (r, copied)
    }
}

/// `applyInputs`' shape: it builds nothing itself, it calls the driver's closure per flow item.
func applyInputs(_ model: inout Model, _ frame: inout Frame, _ items: [UInt64],
                 flowInputTurn: (inout Model, inout Frame, UInt64) -> Void) {
    for seq in items { flowInputTurn(&model, &frame, seq) }
}

/// Driver 2: the closure given to `applyInputs` captures `&turn` from the enclosing step body.
func driver2(_ store: inout Store, _ turn: inout Turn, _ items: [UInt64]) -> Bool {
    step(&store) { model, side, outputs in
        let before = base(outputs)
        var frame = Frame(side: Side(), outputs: [])
        swap(&frame.side, &side)
        swap(&frame.outputs, &outputs)
        applyInputs(&model, &frame, items) { model, frame, seq in
            _ = model.entry(Int(seq), &frame, &turn)
        }
        let copied = base(frame.outputs) != before
        swap(&frame.side, &side)
        swap(&frame.outputs, &outputs)
        return copied
    }
}

@main struct Main {
    static func main() {
        var store = Store()
        store.outputs.reserveCapacity(64)
        var turn = Turn()
        let (r, copied1) = driver1(&store, &turn, 1)
        let copied2 = driver2(&store, &turn, [2, 3])
        print("driver 1 returned \(r); outputs buffer copied: \(copied1)")
        print("driver 2 outputs buffer copied: \(copied2)")
        print("turn steps \(turn.steps), model applied \(store.model.applied), side writes \(store.side.writes), outputs \(store.outputs)")
    }
}
SWIFT
strip() { sed -E $'s/\x1b\\[[0-9;]*m//g'; }
for mode in -typecheck -emit-sil; do
    if [ "$mode" = -typecheck ]; then
        out="$(swiftc -swift-version 6 -O -parse-as-library -module-name P19 "$mode" "$src" 2>&1)"; rc=$?
    else
        out="$(swiftc -swift-version 6 -O -parse-as-library -module-name P19 "$mode" "$src" -o /dev/null 2>&1)"; rc=$?
    fi
    errors="$(strip <<<"$out" | grep -c 'error:')"
    warnings="$(strip <<<"$out" | grep -c 'warning:')"
    echo "$mode rc=$rc errors=$errors warnings=$warnings"
    strip <<<"$out" | grep -E 'error:|warning:' | sed 's/^[^:]*:[0-9]*:[0-9]*: /  /' | sed -n '1,5p'
done
swiftc -swift-version 6 -O -parse-as-library -module-name P19 "$src" -o "$work/p19" 2>&1 | strip | grep -E 'error:|warning:' | sed -n '1,5p'
echo "build rc=${PIPESTATUS[0]}"
"$work/p19"
