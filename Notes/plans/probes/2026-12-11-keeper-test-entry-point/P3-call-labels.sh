#!/usr/bin/env bash
# Can a lint tell a keeper's join/leave from the harness's and the adapter's by the call's first
# label? Counts the test lines with a `.join(` / `.leave(` call, by the first argument label.
set -eu
cd "$(git rev-parse --show-toplevel)"
label() {
  git grep -hoP "\.$1\(\s*\K(\w+:|\"|[a-z]\w*[,)])" -- 'Tests/*.swift' \
    | sed -E 's/^"$/"<string literal>/; s/[,)]$/ <positional>/' | sort | uniq -c | sort -rn
}
echo "join( by first label:"; label join
echo "leave( by first label:"; label leave
echo "LandKeeper's own: join(session:), join(playerID:), join(playerSession:)… and leave(playerID:)"
echo "the harness's: join(\"p\" …), leave(\"p\", client:)  (a string first argument)"
