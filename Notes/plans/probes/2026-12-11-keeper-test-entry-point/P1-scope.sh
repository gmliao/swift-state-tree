#!/usr/bin/env bash
# The scope of #1319 at HEAD: test files, direct keeper construction, join/leave calls,
# local builders, and what the constructing files use that the harness's first version lacks.
# Portable to bash 3.2 (no mapfile); needs git grep -P.
set -eu
cd "$(git rev-parse --show-toplevel)"
ctor=$(git grep -lP 'LandKeeper(<[^>]+>)?\(' -- 'Tests/*.swift')
n() { printf '%s\n' "$1" | grep -c . | tr -d ' '; }
echo "test files: $(git ls-files 'Tests/*.swift' | wc -l | tr -d ' ')"
echo "files constructing LandKeeper directly: $(n "$ctor")"
echo "  by target:"; printf '%s\n' "$ctor" | awk -F/ '{print $2}' | sort | uniq -c | sed 's/^ */    /'
echo "direct .join( call lines: $(git grep -hP '\.join\(' -- 'Tests/*.swift' | wc -l | tr -d ' ')"
echo "direct .leave( call lines: $(git grep -hP '\.leave\(' -- 'Tests/*.swift' | wc -l | tr -d ' ')"
echo "local make... helpers: $(git grep -hP '^\s*(private |fileprivate |package )?(static )?func make[A-Z]\w*' -- 'Tests/*.swift' | wc -l | tr -d ' ')"
echo "local ...Fixture types: $(git grep -hP '\b(struct|class|actor|enum) \w*Fixture\b' -- 'Tests/*.swift' | wc -l | tr -d ' ')"
echo "files using KeeperTestHarness: $(git grep -l 'KeeperTestHarness' -- 'Tests/*.swift' | wc -l | tr -d ' ')"
count() {
  local k=0 f
  for f in $ctor; do if grep -qE "$1" "$f"; then k=$((k+1)); fi; done
  echo "  $2: $k"
}
echo "of the constructing files:"
count 'autoStartLoops: false' 'turn loops off'
count 'DestroyWhenEmpty' 'a DestroyWhenEmpty land (the harness refuses it)'
count 'TransportAdapter\(' 'build a TransportAdapter'
count 'setTransport\(|transport: ' 'attach a transport'
count 'enableLiveStateHashRecording: true|recording: true|getReevaluationRecorder' 'record'
count 'mode: \.reevaluation|ReevaluationEngine|ReevaluationRunner|stepRecordedTicks' 'replay'
count 'installHolds|HoldRegistry|TestGate|RetireHeldLoads' 'hold or gate'
count 'joinSteppingTicks|JoinTickStepper' 'step a join tick (F1 helpers)'
