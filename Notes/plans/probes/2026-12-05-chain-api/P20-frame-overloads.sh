#!/usr/bin/env bash
# P20 (#1248 §7.5, Review MF1): the builder's two `validate` spellings. The frameless one lives in
# `extension Flow where M.Frame == FlowNoFrame` (closures `(M, V) -> Verdict` and `(inout M, V, P) -> N`);
# the frame one is unconstrained (`(M, borrowing M.Frame, V)` or by value, and `(inout M, inout M.Frame, V, P) -> N`).
# Each case is one file: a host (frameless or framed), a spelling (frameless, frame borrowing, frame by value),
# and the closures written with untyped parameters, as a flow's author writes them. Prints whether it compiles
# and, if not, the first error. Run from anywhere: bash P20-frame-overloads.sh (needs swiftc; Foundation only).
set -uo pipefail
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
prelude() {  # the frame form: borrowing or byvalue
    local frame_param='borrowing M.Frame'
    [ "$1" = byvalue ] && frame_param='M.Frame'
    cat <<SWIFT
import Foundation
struct FlowNoFrame {}
protocol FlowHost { associatedtype Frame = FlowNoFrame }
enum Verdict<P> { case accept(P), refuse }
struct Flow<M: FlowHost, V> {
    var links = 0
    /// The frame spelling: unconstrained, every host can use it.
    func validate<P, N>(_ validate: @escaping (M, $frame_param, V) -> Verdict<P>,
                        apply: @escaping (inout M, inout M.Frame, V, P) -> N) -> Flow { Flow(links: links + 1) }
}
extension Flow where M.Frame == FlowNoFrame {
    /// The frameless spelling: today's closure shapes, for a host with no frame.
    func validate<P, N>(_ validate: @escaping (M, V) -> Verdict<P>,
                        apply: @escaping (inout M, V, P) -> N) -> Flow { Flow(links: links + 1) }
}
struct Frameless: FlowHost { var count = 0 }
struct KeeperFrame { var writes = 0 }
struct Framed: FlowHost { typealias Frame = KeeperFrame; var count = 0 }
SWIFT
}
use() {  # host spelling
    case $2 in
    frameless) echo "let f = Flow<$1, Int>().validate({ m, v in .accept(v) }, apply: { m, v, p in m.count += p; return p })";;
    frame) echo "let f = Flow<$1, Int>().validate({ m, frame, v in .accept(v) }, apply: { m, frame, v, p in m.count += p; return p })";;
    esac
    echo 'print(f.links)'
}
strip() { sed -E $'s/\x1b\\[[0-9;]*m//g'; }
for form in borrowing byvalue; do
    for host in Frameless Framed; do
        for spelling in frameless frame; do
            file="$work/$form-$host-$spelling.swift"
            { prelude "$form"; use "$host" "$spelling"; } > "$file"
            out="$(swiftc -swift-version 6 -typecheck "$file" 2>&1)"; rc=$?
            first="$(strip <<<"$out" | grep 'error:' | head -1 | sed 's/.*error: //')"
            count="$(strip <<<"$out" | grep -c 'error:')"
            echo "frame $form, host $host, $spelling spelling: rc=$rc errors=$count ${first:-(compiles)}"
        done
    done
done
