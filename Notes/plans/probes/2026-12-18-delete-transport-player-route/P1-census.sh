#!/bin/bash
# The deletion's census at a ref (default: PR 3's head db669e1ac; rerun at PR 3's merge commit).
# git grep only, no build. Part A: Sources and Examples sites of every deleted symbol.
# Part B: every test whose body names one, with its enclosing @Test.
set -u
R=${1:-db669e1ac}
echo "# commit $(git rev-parse "$R") · git grep, no build (wip/b31c-pr3 head at the census; rerun at PR 3's merge commit)"
echo "## A. Sources, Examples and Tools sites"
git grep -nE 'mapSession|commitMapping|unmapSession|[^A-Za-z]registerSession\(|playerSessions|mappingAttempts|lateMappingCommits|mappingRecord|lastMissingPlayerLogAt|logDropMissingPlayer|registerMapping|AdapterHarnessMappingSink|recordMapping|decideMapping|enqueueMapping|case mapping\(|case let \.mapping|mappingHolds|registrationBound|mappingRequested|mappedGeneration|mappingGeneration|admittedNotRegisteredForTesting' "$R" -- Sources Examples Tools | grep -vE ':[0-9]+:[[:space:]]*///' | sed "s|^$R:||"
echo "## A2. WebSocketTransport's non-session target arms (send, dispatchBatch, logOutgoing)"
git grep -nE 'case let \.player\(|case \.broadcast|case let \.broadcastExcept|case \.player\(let' "$R" -- Sources/SwiftStateTreeTransport/WebSocketTransport.swift | sed "s|^$R:||"
echo "## A3. production callers of Transport.send/sendBatch (any target)"
git grep -nE '[^A-Za-z](transport|Transport)[A-Za-z]*\.(send|sendBatch)\(' "$R" -- Sources Examples Tools | grep -v '/Tests/' | sed "s|^$R:||"
echo "## A4. Transport conformers that implement send or sendBatch, outside Tests"
git grep -nE 'func send\(_ (message|data): Data, to target|func sendBatch\(_ updates' "$R" -- Sources Examples Tools | grep -v '/Tests/' | sed "s|^$R:||"
echo "## B. tests naming a deleted symbol: file:line, enclosing @Test, the line"
PAT='[^A-Za-z]registerSession\(|playerSessionsForTesting|mappingRecordForTesting|mappingRecordCountForTesting|mappingAttempts|lateMappingCommits|mappingHolds|redundantMappingUndos|recordMapping|AdapterHarnessMappingSink|registerMappingForHarness|registerMapping\(|decideMapping\(|enqueueMapping|registrationBound|admittedNotRegisteredForTesting|(send|sendBatch)\(.*\.(player|broadcast|broadcastExcept)([^A-Za-z]|$)'
for f in $(git grep -lE "$PAT" "$R" -- Tests Examples | sed "s|^$R:||"); do
  git show "$R:$f" | P="$PAT" awk -v F="$f" 'BEGIN { P=ENVIRON["P"] }
    /@Test\(/ { t=$0; sub(/^[ \t]*/, "", t); tl=NR }
    /^[ \t]*(private |fileprivate |static )*(func|struct|final class|actor|class|enum) / && !/@Test/ { if (NR > tl + 3) { t="(helper or fixture)" } }
    $0 ~ P { key=F "\t" t; if (!(key in seen)) { seen[key]=1; m=$0; sub(/^[ \t]*/, "", m); printf "%s:%d\t%s\t%s\n", F, NR, substr(t,1,170), substr(m,1,90) } }'
done
