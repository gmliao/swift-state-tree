#!/usr/bin/env bash
set -euo pipefail
ref=${1:-b94159e4dfac249997b474091444087f2545c88e}
git grep -nE 'onLandDestroyed[(]|landDidFail[(]|endSessionTicketsForTeardown[(]|endMembershipEpoch[(]|forceShutdown[(]|removeLand[(]|endSessions[(]ofAbandoned|await adapter.onDisconnect|outboundWriter.finish|drainLinkFailureForTesting =' "$ref" -- Sources/SwiftStateTree{,NIO,Transport} |
    sed -E '/:[[:space:]]*\/\//d; s/^[^:]+:Sources\///; s/[[:space:]]+$//'
git grep -n "drainLinkFailureForTesting =" "$ref" -- Tests/SwiftStateTreeTests
