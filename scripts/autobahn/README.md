# Autobahn|Testsuite against the NIO WebSocket server

Runs the [Autobahn|Testsuite](https://github.com/crossbario/autobahn-testsuite) fuzzing client,
the usual WebSocket conformance suite, against a server built on `NIOWebSocketServer` (#798).

This is test tooling. It changes nothing under `Sources/` or `Tests/`. The run is a gate on
unlisted failures: it fails when a FAILED case isn't listed in `expected-failures.txt` (see
[Baseline](#baseline)).

## Pieces

| File | Role |
|------|------|
| `Tools/AutobahnEcho/` | A SwiftPM executable: an echo server on `NIOWebSocketServer` and `WebSocketTransport`. It sends every message it receives back to its sender. |
| `fuzzingclient.json` | The suite's configuration: one server (`ws://127.0.0.1:9001`), every case except sections 9, 12 and 13. |
| `run.sh` | Builds and starts the harness, runs the suite's Docker image against it, stops the harness, prints a summary. |
| `summarize.py` | Reads `reports/servers/index.json`: a count per result, a table per section, the FAILED case ids. With `--check-expected <file>` it is the gate. |
| `test_summarize.py` | The gate's self-test (fixture indexes); the workflow runs it before the suite. |
| `expected-failures.txt` | The FAILED cases the gate lets through, with a one-word cause each. |
| `../../.github/workflows/autobahn.yml` | Runs all of it in CI. |

## Running it

Needs Swift (the toolchain the repository pins), Docker and Python 3.

```bash
scripts/autobahn/run.sh
```

It builds the harness with `swift build`, starts it on `127.0.0.1:9001` (fixed, as in `fuzzingclient.json`), and runs
`crossbario/autobahn-testsuite` (pinned by digest) with `--network host`, so the container reaches
the harness on the host's loopback. A full run takes a few minutes. Reports land in
`scripts/autobahn/reports/` (git-ignored): `servers/index.html` is the suite's own overview,
`servers/index.json` the machine-readable one, `summary.txt` this directory's summary.

| Variable | Effect |
|----------|--------|
| `AUTOBAHN_ECHO_BIN` | A built `AutobahnEcho` executable. Skips the build (CI builds it in another job). |
| `AUTOBAHN_IMAGE` | The suite's Docker image (default: the pinned digest). |

Exit codes: `0` when the suite ran to the end and every FAILED case is listed in
`expected-failures.txt`, `3` for a missing executable, `4` when the harness didn't start
listening, `5` when the suite didn't run to the end, `6` when it wrote no `index.json`, `7` when
the harness exited before the suite finished, `8` and `9` when the index is partial or has the
wrong agent (`summarize.py` validates it), `10` when a FAILED case isn't listed. NON-STRICT and
INFORMATIONAL cases never fail the run. A listed case that passes is a warning, not a failure, so
a fix doesn't need the list edited in the same run; drop the line in the same change. A listed
`timing` case that passes is only a note: its line stays (Baseline, below).

The gate's own test:

```bash
python3 -m unittest discover -s scripts/autobahn -p 'test_*.py'
```

To list the failed cases of a run, or to write `expected-failures.txt` again after a fix:

```bash
python3 scripts/autobahn/summarize.py scripts/autobahn/reports/servers/index.json --failed-only
python3 scripts/autobahn/summarize.py scripts/autobahn/reports/servers/index.json --expected-failures \
  --output scripts/autobahn/expected-failures.txt
```

Write the list with `--output`, not with `> scripts/autobahn/expected-failures.txt`. The shell
truncates the file before the script reads it, so the redirect would lose the `timing` lines, and
the script refuses an empty list (exit 2). `--output` reads the current list first, keeps its
leading comments, and replaces the file through a temporary file. Without `--output`, the lines go
to stdout.

## What the harness is

`AutobahnEcho` registers a `FrameKindTransportDelegate` on a `WebSocketTransport` and sends each
message back to its session in the frame type it arrived in (`sendSessionFrames` with the
message's kind, #813), so the suite measures the server's rule: a frame's type follows its bytes. It listens on `127.0.0.1` (the port is the first
argument, else `AUTOBAHN_ECHO_PORT`, else 9001), accepts every path, takes the default limits except
a 16 MiB frame limit (`maxFrameSize`, the default), and stops on SIGINT or SIGTERM.

Before #813 the server sent every message as a binary frame, so every text-echo case failed as
`text-as-binary`. Since #813 a text message comes back as text, and the server checks a text
message for UTF-8 once it is complete, failing an invalid one with 1007.

## Reading a result

Every case has two verdicts: `behavior` (what the server echoed) and `behaviorClose` (how the
connection ended). `summarize.py` takes the worse of the two, ordered FAILED, UNIMPLEMENTED,
NON-STRICT, INFORMATIONAL, OK. INFORMATIONAL is a case the suite doesn't judge (here 7.1.6, 7.13.1 and 7.13.2); it is not a failure.

`behaviorClose` can carry Autobahn's close-specific classes, which `summarize.py` maps before the
comparison: `UNCLEAN` (Autobahn: `case_failed`) → FAILED; `WRONG CODE` (Autobahn:
`case_non_strict`) → NON-STRICT; `FAILED BY CLIENT` (Autobahn: `case_almost`, reported here as
NON-STRICT) → NON-STRICT.

Sections run: 1 framing, 2 pings and pongs, 3 reserved bits, 4 opcodes, 5 fragmentation, 6 UTF-8
handling, 7 close handling, 10 miscellaneous. Not run: 9 (limits and performance, long and
dependent on the machine), 12 and 13 (permessage-deflate).

## Baseline

`expected-failures.txt` lists the FAILED cases the gate lets through: none from the baseline run
since #822, whose Autobahn workflow run had 0 FAILED, 11 NON-STRICT, 3 INFORMATIONAL and 233 OK of
247, plus `6.4.3` and `6.4.4`, listed as `timing` because their result depends on timing (below). Before #822,
#813's run had 11 FAILED: 5.9–5.18, a bad fragment sequence the server didn't fail (#822 fails it
with 1002), and 6.4.4.

The NON-STRICT cases, for reference:

| Cases | What the suite saw |
|-------|--------------------|
| 3.2, 3.3, 4.1.3, 4.1.4, 4.2.3, 4.2.4, 5.15 | The connection is failed with 1002 as expected, but a message sent before the bad frame in the same chop isn't echoed first: the failure closes the connection before the message's echo goes out. |
| 6.4.1, 6.4.2 | Invalid UTF-8 across fragments: the check runs on the complete message, so the connection fails at the message's end, not at the first bad fragment. |
| 6.4.3, 6.4.4 | One invalid text frame sent in three chops, 1 s apart. NIO's frame decoder hands over a frame only once all of it has arrived, so the check can't fail fast inside one frame, and the connection fails with 1007 at the frame's end (NON-STRICT). They are listed as `timing` because of the keepalive ping (#1014): a session's first ping comes at a hash-derived offset in (0, 30 s) (`WebSocketSessionHandler.initialPingDelay`), then every 30 s. When one lands between the chops, the suite's client sends its Pong inside its own unfinished frame (in 6.4.3 on run 47027468164: `RO 89 00`, then a 6-byte Pong with 10 bytes of the text frame still unsent). The rest of the stream is misframed and the server closes with 1002 instead of 1007. In the scan of 25 runs, a ping inside 6.4.3 gave 1 FAILED and 3 NON-STRICT, all closed with 1002, and a ping inside 6.4.4 gave 1 FAILED. Across those runs every FAILED 6.4.3 or 6.4.4 had a ping inside the case and none without one; in the separate-frame cases (6.4.1, 6.4.2, 5.19, 5.20) a ping is harmless, because a Pong between frames is legal. On most runs no ping lands between the chops, so the case passes; for a `timing` line the gate prints a note, not the "drop it" warning, and the line stays. |

A case that fails and isn't listed is a regression: the run fails. A listed case that passes is a
fix: update the file with the second command above in the same change. `timing` lines are the
exception: their cases pass on most runs, so the command keeps the current file's `timing` lines
(`--current <file>`, by default `expected-failures.txt`) whether their case failed in the run or
not, and the gate prints a note, not a warning, when one passes (#1021). A `timing` line is
dropped only by hand; the gate names a `timing` line whose case isn't in the run at all (renamed
or removed upstream) in a note of its own.
