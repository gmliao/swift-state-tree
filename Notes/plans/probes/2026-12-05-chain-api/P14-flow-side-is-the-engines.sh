#!/usr/bin/env bash
# #954 P14 (plan 2026-12-05-chain-api.md, rev 0.3.9, D45): a host module can build and read the
# host side of a flow host's barrier payload, and can't build the flow side.
# Two stand-in modules, as P7's pair: `Core` declares `FlowWait` the way SwiftStateTurns does (a
# `package` struct whose storage and flow factory are internal), `Host` uses it from another
# module of the same package. The must-not-compile harness can't see `package` declarations
# until step 3c, so this probe is the compile proof.
# Run: bash P14-flow-side-is-the-engines.sh
set -u
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
cd "$dir" || exit 1

cat > Core.swift <<'SWIFT'
package struct FlowInstanceID: Hashable, Sendable {
    package let raw: UInt64
    package init(raw: UInt64) { self.raw = raw }
}

package struct FlowWait<HostWait: Sendable>: Sendable {
    enum Side: Sendable {
        case flow(FlowInstanceID)
        case host(HostWait)
    }
    let side: Side
    package static func host(_ payload: HostWait) -> Self { .init(side: .host(payload)) }
    static func flow(_ instance: FlowInstanceID) -> Self { .init(side: .flow(instance)) }
    package var host: HostWait? { if case .host(let payload) = side { payload } else { nil } }
    package var flow: FlowInstanceID? { if case .flow(let instance) = side { instance } else { nil } }
}

extension FlowWait.Side: Equatable where HostWait: Equatable {}
extension FlowWait.Side: Hashable where HostWait: Hashable {}
extension FlowWait: Equatable where HostWait: Equatable {}
extension FlowWait: Hashable where HostWait: Hashable {}
SWIFT

cat > Host.swift <<'SWIFT'
import Core

// The positive case: the host side, built and read; the flow side, read.
let own = FlowWait<Int>.host(1001)
let ticket: Int? = own.host
let instance: FlowInstanceID? = own.flow
// Two host-side payloads compare, as a test compares registrations.
let same: Bool = own == .host(1001)

#if FLOW_FACTORY
let forged = FlowWait<Int>.flow(FlowInstanceID(raw: 1))
#endif

#if FLOW_STORAGE
let stored = FlowWait<Int>(side: .flow(FlowInstanceID(raw: 1)))
#endif
SWIFT

run() {
  echo "\$ $*"
  "$@" 2>&1 | grep -E 'error:' | sed -E 's/^.*(Host\.swift:)/\1/'
  echo "exit ${PIPESTATUS[0]}"
  echo
}
run swiftc -swift-version 6 -parse-as-library -emit-module -module-name Core -package-name probe Core.swift -o Core.swiftmodule
run swiftc -swift-version 6 -typecheck -I . -package-name probe Host.swift
run swiftc -swift-version 6 -typecheck -I . -package-name probe -D FLOW_FACTORY Host.swift
run swiftc -swift-version 6 -typecheck -I . -package-name probe -D FLOW_STORAGE Host.swift
