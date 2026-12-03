# Per-player visibility on a live server

Companion to [`../README.md`](../README.md), which measures visibility in the benchmark harness. This run checks the same land on a running GameServer with real WebSocket clients.

## Question

With moving viewers on a live server, does re-evaluation of each room's record reproduce every per-player sync output, and does the check fail when the record is changed?

Two conditions set this run apart from the benchmark. The viewers move: each room has 4 viewers and 40 entities (view radius 15, the radius filter), each client sends `MoveViewer` 2 times a second to a point drawn uniformly inside the 100 × 100 arena, and `SetMotionAction` keeps the entities moving. And the land syncs in turn: it has no `StateSync`, so it syncs in each 50 ms tick, with in-turn sync on by default at `75222b87` (`TransportAdapter`'s `inTurnSync: true`); the benchmark calls `syncNow()` outside turns.

This is a correctness check only. It makes no cost or rate claim: the server computes visibility by brute force over every entity (no spatial index), and this run does not measure that work.

## Environment

- Commit `75222b87`, clean worktree, release build of GameServer and ReevaluationRunner (`swift build -c release --product <name>` in `Examples/GameDemo`). Correctness only: no timing is reported.
- Docker image `swift:6.2.4-noble` pinned by digest `e508ef1e…`, as in `deep-research/REPRODUCE.md` on the artifact branch. Swift 6.2.4 (swift-6.2.4-RELEASE), Node v24.22.2.
- Measurement host, an AMD Ryzen 5 7600X.
- Server environment: only `ENABLE_REEVALUATION=true`. No `VISIBILITY_TEST_*` or `REEVALUATION_*` variable is set, so the land runs with its defaults (view radius 15).

## Commands

```bash
# server, from the repository root at 75222b87 (every server variable unset)
unset $(python3 deep-research/serverenv.py)
ENABLE_REEVALUATION=true Examples/GameDemo/.build/release/GameServer

# load: scenarios/visibility-test/default.json with phases.steady.rooms set to 50
# (the only change; preflight 20 rooms / 80 connections, steady 50 / 200, postflight 20 / 80)
cd Examples/GameDemo/ws-loadtest
bash scripts/ensure-deps.sh && npm run build
node dist/cli.js --scenario scenario-50.json --output-dir load

# then close each land (see Caveats), stop the server, and per record:
Examples/GameDemo/.build/release/ReevaluationRunner --verify <record>.sstr
Examples/GameDemo/.build/release/ReevaluationRunner --convert <record>.sstr <record>.json
Examples/GameDemo/.build/release/ReevaluationRunner --input <record>.sstr --export-jsonl
python3 regenerate.py --markdown   # paste under Results; then --check
```

`results/counts.json` holds one row per record, built from those three outputs: ticks and sync outputs from `--verify`, the `MoveViewer` events and `SetMotionAction` actions from `--convert`, and the view entries and exits from the last state of `--export-jsonl`.

The load had 0 join failures; the client exited 0 after 81 s.

## Results

| | Count |
|---|---:|
| Records | 50 |
| Ticks | 170,081 |
| Broadcast syncs | 68,301 |
| Per-player comparisons¹ | 272,982 |
| `MoveViewer` events | 27,147 |
| `SetMotionAction` actions | 13,577 |
| View entries | 93,749 |
| View exits | 93,749 |

¹ One per player with a view, per sync output (`SyncOutputVerifier` at `75222b87`); not a count of syncs.

`ReevaluationRunner --verify` passes on all 50 records, every scope including per-player; 0 per-player outputs are unverifiable. 50 of 50 records have no footer (see Caveats). Rooms with a key scope reset: 35, 39, 43.

View changes per recipient per sync, (entries + exits) / (4 viewers × broadcast syncs), per room: min 0.653, median 0.687, max 0.715, mean 0.686. This counts the whole record, including the idle ticks after the load ended (see Caveats). It describes this scenario only.

## Negative controls (room `room-p4-0`)

| Change | Result |
|---|---|
| None: `--convert` JSON → `.sstr` round trip | passes, "complete" |
| `VISIBILITY_TEST_VIEW_RADIUS=16` at replay | refused, exit 2: "The record was made with other VISIBILITY_TEST_* settings (the record doesn't carry its settings, so it replays only with the defaults (VISIBILITY_TEST_ENTITY_COUNT=40, VISIBILITY_TEST_FILTER=radius, VISIBILITY_TEST_VIEW_RADIUS=15.0)); rerun with the recorded values" |
| One `MoveViewer` x changed at tick 501 | FAILED, exit 5, at scope broadcast (`viewers` is a broadcast field) |
| One `perPlayerHash` flipped at tick 501 | FAILED, exit 8, at scope "per-player (combined)" |

## Caveats

**Records have no footer.** At `75222b87`, `DELETE /admin/lands/:landID` only detaches the keeper (`LandManager.removeLand`, `LandManager.swift:622`), and GameServer has no signal handler, so nothing closes the recorder. The only footer path is `LandKeeper.forceShutdown()` via `LandManager.shutdownAllLands()`, which only ServerLoadTest calls. Every record therefore ends without a footer, and its last tick is not verified: 50 of 170,081 ticks, one per record, each after the load ended. Issue #102, fixed after `75222b87`, makes `DELETE` stop the land.

**Idle tail.** The lands kept ticking after the load ended until the server stopped, so the tick and sync counts include idle ticks (entity motion only, no inputs).

**Key scope resets.** In 3 rooms (35, 39 and 43) the verifier prints "1 key scope resets". In each of these steady-only rooms, one player's first sync committed outside a broadcast key reset: the player joined a sync that had already defined broadcast keys, so the adapter requested one reset (#90, `needsBroadcastKeyReset` at `75222b87`). No player rejoined in any room. The verdicts passed; the line is informational only.

## Raw data

The 50 records and the run's logs are not published; they are kept privately as set `visibility-live-2026-12-03-75222b87`, with a sha256 per file, as for the other topics.
