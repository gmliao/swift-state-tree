# P2-never-ending-keys: read-only greps of the source (Review H1, H3)

For each ref: the keys `turn.start` starts and `turn.end` ends in `Sources/SwiftStateTreeTransport`; then where `TurnActor`'s park API lives.

```
git grep -hoE "turn\.start\(\.[a-zA-Z]+" <ref> -- 'Sources/SwiftStateTreeTransport/*.swift' | sort | uniq -c
git grep -hoE "turn\.end\(\.[a-zA-Z]+" <ref> -- 'Sources/SwiftStateTreeTransport/*.swift' | sort | uniq -c
git grep -nE "func (parkWorker|releaseParked|releaseOwner)" origin/main -- Sources
```
