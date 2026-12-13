#!/usr/bin/env bash
# C6: who reads the registration chain's own machinery (row c's entry read, notice sink and
# marks; the unfenced binding's never-downgrade), at the checked-out commit. Lines that are
# doc comments are left out. No build.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
for s in 'entryRead\(' 'installEntryNoticeSink' 'KeeperEntryNoticeSink' 'entryReadBinds' 'noteRegistrationMarks' 'entryMarks' 'entriesClearedForGood' 'entryInserted|entryRemoved|entriesCleared' 'registerCheck' 'registerBind' '\.unfenced = ticket'; do
  echo "== $s"
  git grep -n -E "$s" -- Sources | grep -v -E '^[^:]+:[0-9]+:\s*///' | awk -F: '{print $1":"$2}' || true
done
