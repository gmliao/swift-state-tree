#!/usr/bin/env bash
# P4-events-survive for the M4 plan, rev 1: an event queued while the publish is held survives to the held release and is delivered after the resume (Codex M4).
# Run on the measurement host in the tree of commit c1c33428ffc4f975760c4dac898118a5ccb7344e (branch probe/1565-codex-r0, not for
# merge; code = main 4f766aa7). That commit adds the probe tests (TransportAdapterDebugFreezeTests
# :1067-1180) and test seams: KeeperOwner.probe1565Active (the keeper's active freeze generation),
# its LandKeeper forward, a hold before the adapter's keeper resume (.probe1565BeforeKeeperResume),
# and a capture of the adapter core's [isStepping, isReading, isInSegment] in
# debugDeferSyncIfFrozen and debugIsCurrent. Reproduce from the repository root:
set -euo pipefail
dir=$(mktemp -d)
git worktree add --detach "$dir" c1c33428ffc4f975760c4dac898118a5ccb7344e
trap 'git worktree remove --force "$dir"' EXIT
cd "$dir"
swift test --filter probe1565M4 2>&1 | grep -E 'probe1565M4'
