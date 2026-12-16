#!/usr/bin/env bash
# Q3 (#1622 plan rev 0.3, Review's MUST on rev 0.2): every place that takes keeper mail (the mail
# step's `handleMail` and the in-step `takeFailureMail`), how `.joinVoided` is consumed in each
# (re-arm, then queue a `.control` input), the keeper's credit limit and the start's reserve, the
# adapter's own-leave mark (consumed by the retire today), and the keeper's record writers (which
# inputs reach the reevaluation record). Doc-comment lines left out. No build.
# Usage: Q3-in-step-take.sh [<commit>]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ref="${1:-798120917}"
echo "# commit $(git rev-parse "$ref") · $(swift --version 2>/dev/null | head -1)"
grep_at() {
  git grep -n -E "$1" "$ref" -- "${@:2}" | sed "s|^$ref:||" | grep -v -E '^[^:]+:[0-9]+:\s*///' | cut -c1-200 || true
}
echo "== keeper mail takes"; grep_at 'func handleMail\(_ mail: KeeperMail|static func takeFailureMail|turn\.takeMail\(\)' Sources/SwiftStateTree/Runtime
echo "== .joinVoided consumers (re-arm, then queue)"; grep_at 'case \.joinVoided:|voidTaken\(by:|queue\(\.joinCallerCancelled' Sources/SwiftStateTree/Runtime
echo "== .joinCallerCancelled is a .control input"; grep_at 'joinCallerCancelled.*\.control|\.control$' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "== the keeper's credit limit and the start's reserve"; grep_at 'mailCreditLimit = |let void = reserve\(\), let note = reserve\(\), let submit = reserve\(\)' Sources/SwiftStateTree/Runtime
echo "== the own-leave mark: insert, consume, remove"; grep_at 'ownEntryLeaves\.(insert|remove|contains)' Sources/SwiftStateTreeTransport
echo "== the reevaluation record's writers' call sites"; grep_at '\.recordLifecycleEvent\(|\.recordAction\(|\.recordClientEvent\(|\.recordServerInput\(|recorder\?*\.record[A-Z][a-zA-Z]*\(' Sources/SwiftStateTree/Runtime
