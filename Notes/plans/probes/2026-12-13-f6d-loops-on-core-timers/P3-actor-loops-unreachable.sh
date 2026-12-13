#!/usr/bin/env bash
# P3: is the actor keeper's loop code (configureLoops, configureTickLoop, configureSyncLoop)
# reachable? It runs only from performInitialization's `.startLoops` arm, and a keeper that isn't
# live runs no loops by precondition. Prints each fact as a grep hit, run from the repo root.
set -euo pipefail
R=Sources/SwiftStateTree/Runtime
echo "== who calls configureLoops() (the actor keeper's), outside its definition"
git grep -n 'configureLoops()' -- "$R" | grep -v 'func configureLoops' || true
echo "== the precondition: a keeper that isn't live has no transport and no loops"
git grep -n 'precondition(mode == .live || (transport == nil && !autoStartLoops)' -- "$R"
echo "== who writes tickTask / syncTask (Task creation or nil)"
git grep -n -E '(tickTask|syncTask) = ' -- "$R"
echo "== initializeFinish: with autoStartLoops false it answers .done, never .startLoops"
git grep -n -A3 'guard behavior.config.autoStartLoops, !side.isDraining else' -- "$R/LandKeeper.swift"
