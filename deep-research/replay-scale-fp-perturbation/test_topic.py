#!/usr/bin/env python3
"""Tests for the batch path: scripts/run-batch.sh (dry run, and a whole batch against a stand-in
ReevaluationRunner), scripts/summarize.py and regenerate.py's per-format batch checks.

Usage: python3 test_topic.py   (no build needed)
"""
import copy, hashlib, json, os, pathlib, shutil, subprocess, sys, tempfile, unittest

TOPIC = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(TOPIC))
sys.path.insert(0, str(TOPIC / "scripts"))
import regenerate  # noqa: E402
import summarize  # noqa: E402
import turns  # noqa: E402

RUN_BATCH = TOPIC / "scripts" / "run-batch.sh"

# A stand-in ReevaluationRunner: --record writes a 3.x record fixed by the seed (sstr.py below),
# whose tick 3 is split into two turn records when the output path contains $STUB_SPLIT (bytes
# differ, content doesn't) and whose state hashes carry $STUB_NOISE when the path contains
# $STUB_NOISE_IN (the content differs); it runs $STUB_HOOK (to change the tree mid-batch).
# --convert writes the record's JSON view (fails when $STUB_CONVERT_FAILS is set);
# --input --verify prints the lines summarize.py reads.
STUB = r'''#!/usr/bin/env bash
seed=0; ticks=0; out=""; mode=""; in=""
while [ $# -gt 0 ]; do case "$1" in
  --convert) mode=convert; in=$2; out=$3; shift 3 ;;
  --record) mode=record; shift ;; --verify) mode=verify; shift ;; --input) shift 2 ;;
  --seed-id) seed=$2; shift 2 ;; --ticks) ticks=$2; shift 2 ;; --output) out=$2; shift 2 ;;
  *) shift 2 ;; esac; done
if [ "$mode" = record ]; then eval "${STUB_HOOK:-}"; python3 "$STUB_SSTR" record "$seed" "$out"; exit $?; fi
if [ "$mode" = convert ]; then [ -z "${STUB_CONVERT_FAILS:-}" ] || exit 4; python3 "$STUB_SSTR" view "$in" "$out"; exit $?; fi
echo "📼 Record: ${STUB_FORMAT:-3.0}, complete"
echo "   Total Ticks: 1200"; echo "   Actions: 0"; echo "   Client Events: 300"; echo "   Ticks with State Hash: 1200"
echo "✅ Verified state hashes: computed hashes match recorded ground truth"
echo "✅ Verified state hashes: identical across two re-evaluation runs"
'''


# The stand-in's 3.x records: real framing and canonical MessagePack (recomputation-cost's
# encoder), read back with that topic's reader, which merges a tick's turns as the runtime does.
SSTR_STUB = r'''
import json, os, pathlib, struct, sys, importlib.util
spec = importlib.util.spec_from_file_location("r", os.environ["STUB_READER"])
r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
def framed(record):
    body = r.msgpack(record)
    return struct.pack(">I", len(body)) + body
if sys.argv[1] == "record":
    seed, out = sys.argv[2], sys.argv[3]
    noise = os.environ.get("STUB_NOISE", "") if os.environ.get("STUB_NOISE_IN", "\0") in out else ""
    split = os.environ.get("STUB_SPLIT", "\0") in out
    data = r.SSTR_MAGIC + bytes([3, 0]) + framed({"kind": "header", "metadata": {"landID": "batch-" + seed}})
    for tick in range(6):
        events = [{"sequence": tick, "tickId": tick, "typeIdentifier": "E"}]
        if split and tick == 3:
            data += framed({"kind": "turn", "tickId": tick, "stateHash": "h%d%s" % (tick, noise)})
            data += framed({"kind": "turn", "tickId": tick, "serverEvents": events})
        else:
            data += framed({"kind": "turn", "tickId": tick, "stateHash": "h%d%s" % (tick, noise), "serverEvents": events})
    pathlib.Path(out).write_bytes(data + framed({"kind": "footer", "complete": True, "maxTickId": 5}))
else:
    view = r.read_record_log(pathlib.Path(sys.argv[2]).read_bytes())
    pathlib.Path(sys.argv[3]).write_text(json.dumps(view, sort_keys=True, indent=2))
'''


def git_repo(repo, dirty=False):
    """A checkout for run-batch.sh to record: committed, its build and outputs ignored as in the real one."""
    (repo / ".gitignore").write_text(".build/\nout/\nresults/\nbin/\nstub/\n", encoding="utf-8")
    for args in (["init", "-q"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "t"]):
        subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True)
    if dirty:
        (repo / "uncommitted.py").write_text("x", encoding="utf-8")
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True, encoding="utf-8").stdout.strip()


# A stand-in swift: `build` (run in Examples/GameDemo) installs the stand-in runner into
# .build/release, so a batch has a runner only when run-batch.sh built it.
SWIFT_STUB = r'''#!/usr/bin/env bash
[ "$1" = build ] && [ "$(basename "$PWD")" = GameDemo ] || exit 3
mkdir -p .build/release && cp "$(dirname "$0")/ReevaluationRunner" .build/release/ReevaluationRunner
'''


def write_stub(repo):
    stub = repo / "stub"
    stub.mkdir()
    (repo / "Examples" / "GameDemo").mkdir(parents=True)
    for name, text in (("ReevaluationRunner", STUB), ("swift", SWIFT_STUB), ("sstr.py", SSTR_STUB)):
        (stub / name).write_text(text, encoding="utf-8")
        (stub / name).chmod(0o755)


def run_batch(repo, out, path=None, **env):
    env.setdefault("SWIFT", str(repo / "stub" / "swift"))
    env.setdefault("STUB_READER", str(TOPIC.parent / "recomputation-cost" / "regenerate.py"))
    env.setdefault("STUB_SSTR", str(repo / "stub" / "sstr.py"))
    e = dict(os.environ, **env)
    if path is not None:
        e["PATH"] = path
    return subprocess.run(["bash", str(RUN_BATCH), str(repo), str(out)], capture_output=True, text=True, env=e, encoding="utf-8")


class RunBatch(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)

    def test_dry_run_lists_every_seed_recorded_twice(self):
        p = run_batch(self.tmp, self.tmp / "out", DRY_RUN="1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.count("--verify"), 41)
        self.assertEqual(p.stdout.count("--record "), 82)
        self.assertEqual(p.stdout.count("/records/s"), 41 * 4)  # record, verify, convert, turns
        self.assertEqual(p.stdout.count("/records-2/s"), 41 * 3)  # record, convert, turns
        self.assertEqual(p.stdout.count("--convert "), 82)
        self.assertEqual(p.stdout.count("turns.py "), 82)
        self.assertIn("source.json", p.stdout)
        self.assertIn("build -c release --product ReevaluationRunner", p.stdout)
        self.assertIn("--seed-id 202 --players 5 --move-every 20 --ticks 12000", p.stdout)
        self.assertFalse([l for l in p.stdout.splitlines() if "--output" in l and l.endswith(".json")])
        self.assertEqual(p.stdout.count("/views/s"), 82)
        self.assertFalse((self.tmp / "out").exists())

    def test_dry_run_options(self):
        p = run_batch(self.tmp, self.tmp / "out", DRY_RUN="1", TWICE="0", SEEDS="3 111")
        self.assertEqual(p.stdout.count("--verify"), 2)
        self.assertEqual(p.stdout.count("/records-2/"), 0)
        self.assertEqual(run_batch(self.tmp, self.tmp / "out", TWICE="2").returncode, 2)
        self.assertEqual(subprocess.run(["bash", str(RUN_BATCH), str(self.tmp)], capture_output=True).returncode, 2)

    def test_a_whole_batch_against_the_stand_in(self):
        write_stub(self.tmp)
        head = git_repo(self.tmp)
        out = self.tmp / "out"
        p = run_batch(self.tmp, out)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("done: 41 recordings, record failures 0, verify failures 0, content digest failures 0, "
                      "second recordings differing 0 (in bytes: 0)", p.stdout)
        self.assertEqual(json.loads((out / "source.json").read_text(encoding="utf-8")),
                         {"commit": head, "dirty": False, "status": [], "built": True,
                          "commitAtEnd": head, "dirtyAtEnd": False, "statusAtEnd": []})
        doc, sums = summarize.summarize(out, "host", "Swift 6.2.4", "x86_64")
        self.assertEqual((doc["meta"]["git_sha"], doc["meta"]["git_dirty"]), (head[:8], False))
        self.assertEqual(doc["meta"]["record_format"], "3.0")
        self.assertEqual(len(doc["recordings"]), 41)
        self.assertTrue(all(r["second_recording_identical"] for r in doc["recordings"]))
        self.assertTrue(all(r["second_recording_bytes_identical"] for r in doc["recordings"]))
        self.assertEqual({tuple(r["split_ticks"]) for r in doc["recordings"]}, {(0, 0)})
        self.assertIn("  s202.sstr\n", sums)
        results = self.tmp / "results"
        results.mkdir()
        (results / "batch-3.0-SHA256SUMS.txt").write_text(sums, encoding="utf-8")
        (results / "batch-3.0-x86_64.json").write_text(json.dumps(doc), encoding="utf-8")
        batches = regenerate.load_batches(results)
        self.assertEqual(list(batches), ["3.0"])
        self.assertEqual(regenerate.check_batches("3.0", batches["3.0"], results), [])
        # The 3.0 row names the batch's own commit, from source.json through summarize.py, and its clean tree.
        self.assertIn(f"| host | x86_64 | `{head[:8]}` | clean | Swift 6.2.4 | release | 41 | 41/41 | 41/41 | 41/41 | 0 |",
                      regenerate.batch_table(batches["3.0"]))
        # The same batch again over an existing out-dir is refused.
        self.assertNotEqual(run_batch(self.tmp, out).returncode, 0)

    def test_a_dirty_tree_is_recorded_and_refused_by_summarize(self):
        write_stub(self.tmp)
        git_repo(self.tmp, dirty=True)
        out = self.tmp / "out"
        p = run_batch(self.tmp, out, SEEDS="1")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        record = json.loads((out / "source.json").read_text(encoding="utf-8"))
        self.assertEqual((record["dirty"], record["status"]), (True, ["?? uncommitted.py"]))
        with self.assertRaises(SystemExit) as refused:
            summarize.summarize(out, "host", "Swift 6.2.4", "x86_64")
        self.assertIn("dirty tree", str(refused.exception))

    def test_the_runner_is_built_by_the_batch(self):
        write_stub(self.tmp)
        git_repo(self.tmp)
        p = run_batch(self.tmp, self.tmp / "out", SEEDS="1", SWIFT="false")
        self.assertEqual(p.returncode, 1)
        self.assertIn("building ReevaluationRunner failed", p.stderr)
        self.assertNotIn("built", json.loads((self.tmp / "out" / "source.json").read_text(encoding="utf-8")))
        self.assertFalse((self.tmp / "out" / "summary.tsv").exists())

    def test_a_tree_that_changes_while_the_batch_runs_is_refused(self):
        for hook, text in ((f"git -C {self.tmp} -c user.name=t -c user.email=t@t commit -q --allow-empty -m mid", "commit changed"),
                           (f"touch {self.tmp}/new_source.py", "dirty after the last seed")):
            with self.subTest(text):
                tmp = pathlib.Path(tempfile.mkdtemp(dir=self.tmp))
                write_stub(tmp)
                git_repo(tmp)
                out = tmp / "out"
                p = run_batch(tmp, out, SEEDS="1", STUB_HOOK=hook.replace(str(self.tmp), str(tmp)))
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                with self.assertRaises(SystemExit) as refused:
                    summarize.summarize(out, "host", "Swift 6.2.4", "x86_64")
                self.assertIn(text, str(refused.exception))

    def test_an_out_dir_in_the_tree_must_be_ignored(self):
        write_stub(self.tmp)
        git_repo(self.tmp)
        p = run_batch(self.tmp, self.tmp / "batch-out", SEEDS="1")
        self.assertEqual(p.returncode, 2)
        self.assertIn("not gitignored", p.stderr)
        self.assertFalse((self.tmp / "batch-out").exists())
        outside = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, outside)
        self.assertEqual(run_batch(self.tmp, outside / "out", SEEDS="1").returncode, 0)

    def test_a_directory_outside_git_is_refused_before_recording(self):
        write_stub(self.tmp)
        p = run_batch(self.tmp, self.tmp / "out", SEEDS="1", GIT_CEILING_DIRECTORIES=str(self.tmp.parent))
        self.assertEqual(p.returncode, 1)
        self.assertIn("must record its commit", p.stderr)
        self.assertFalse((self.tmp / "out" / "records").exists())

    def test_hashes_without_sha256sum_or_shasum(self):
        write_stub(self.tmp)
        git_repo(self.tmp)
        tools = self.tmp / "bin"
        tools.mkdir()
        for t in ("bash", "awk", "cut", "wc", "tr", "seq", "mkdir", "python3", "cat", "git", "cp", "dirname", "basename", "env", "rm"):
            (tools / t).symlink_to(shutil.which(t))
        p = run_batch(self.tmp, self.tmp / "out", path=str(tools), SEEDS="1 2")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        rows = [l.split("\t") for l in (self.tmp / "out" / "summary.tsv").read_text(encoding="utf-8").splitlines()]
        import hashlib
        want = hashlib.sha256((self.tmp / "out" / "records" / "s1.sstr").read_bytes()).hexdigest()
        self.assertEqual((rows[0][6], rows[0][7]), (want, want))

    def test_a_nondeterministic_recording_fails_the_batch(self):
        # The second recording's content differs (its state hashes): the batch fails.
        write_stub(self.tmp)
        git_repo(self.tmp)
        p = run_batch(self.tmp, self.tmp / "out", SEEDS="1", STUB_NOISE="x", STUB_NOISE_IN="records-2")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("second recordings differing 1 (in bytes: 1)", p.stdout)

    def test_a_recording_split_differently_has_the_same_content(self):
        # The second recording splits tick 3 into two turns (#327): the bytes differ, the content
        # doesn't, so the batch passes and records the split.
        write_stub(self.tmp)
        git_repo(self.tmp)
        out = self.tmp / "out"
        p = run_batch(self.tmp, out, SEEDS="1 2", STUB_SPLIT="records-2")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("content digest failures 0, second recordings differing 0 (in bytes: 2)", p.stdout)
        rows = [l.split("\t") for l in (out / "summary.tsv").read_text(encoding="utf-8").splitlines()]
        self.assertTrue(all(r[6] != r[7] and r[8] == r[9] and r[10:12] == ["0", "1"] for r in rows), rows)
        self.assertEqual(sorted(p.name for p in (out / "views").iterdir() if p.suffix == ".json"), [])

    def test_a_failed_conversion_fails_the_batch(self):
        write_stub(self.tmp)
        git_repo(self.tmp)
        out = self.tmp / "out"
        p = run_batch(self.tmp, out, SEEDS="1", STUB_CONVERT_FAILS="1")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("content digest failures 1", p.stdout)
        with self.assertRaises(SystemExit) as refused:
            summarize.summarize(out, "h", "sw", "a")
        self.assertIn("no content digest", str(refused.exception))


class Turns(unittest.TestCase):
    def record(self, split):
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d)
        (d / "sstr.py").write_text(SSTR_STUB, encoding="utf-8")
        out = d / ("split" if split else "whole") / "s.sstr"
        out.parent.mkdir()
        env = dict(os.environ, STUB_READER=str(TOPIC.parent / "recomputation-cost" / "regenerate.py"), STUB_SPLIT="split")
        subprocess.run([sys.executable, str(d / "sstr.py"), "record", "1", str(out)], env=env, check=True)
        return out.read_bytes()

    def test_split_ticks_are_counted(self):
        self.assertEqual(turns.summary(self.record(split=False)), (6, 6, 0))
        self.assertEqual(turns.summary(self.record(split=True)), (6, 7, 1))

    def test_a_cut_or_foreign_file_is_refused(self):
        data = self.record(split=False)
        for bad in (b"x" * 10, data[:-3], data[:-12]):
            with self.subTest(len(bad)), self.assertRaises((ValueError, IndexError, Exception)):
                turns.summary(bad)


class Summarize(unittest.TestCase):
    def batch_dir(self, formats=("3.0", "3.0"), source=None, content_same=False):
        d = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, d)
        good = "0123456789abcdef0123456789abcdef01234567"
        source = ({"commit": good, "dirty": False, "status": [], "built": True, "commitAtEnd": good, "dirtyAtEnd": False}
                  if source is None else source)
        if source != "missing":
            (d / "source.json").write_text(json.dumps(source), encoding="utf-8")
        (d / "logs").mkdir()
        (d / "records").mkdir()
        rows = []
        for i, fmt in enumerate(formats, 1):
            (d / "records" / f"s{i}.sstr").write_bytes(b"x")
            (d / "logs" / f"s{i}.verify.log").write_text(
                (f"📼 Record: {fmt}, complete\n" if fmt else "") + "   Total Ticks: 1200\n", encoding="utf-8")
            # Seed 2's second recording differs in bytes from its first; its content differs too
            # unless `content_same`.
            second_content = f"c{i}" if (i != 2 or content_same) else "c9"
            rows.append(f"{i}\t5\t20\t1200\t0\t0\th{i}\t" + ("h9" if i == 2 else f"h{i}")
                        + f"\tc{i}\t{second_content}\t0\t" + ("1" if i == 2 else "0"))
        (d / "summary.tsv").write_text("\n".join(rows) + "\n", encoding="utf-8")
        return d

    def test_format_names_and_second_recordings(self):
        doc, sums = summarize.summarize(self.batch_dir(), "h", "sw", "a")
        self.assertEqual(doc["meta"]["git_sha"], "01234567")
        self.assertEqual(doc["meta"]["record_format"], "3.0")
        self.assertEqual(sums, "h1  s1.sstr\nh2  s2.sstr\n")
        self.assertEqual([r["second_recording_identical"] for r in doc["recordings"]], [True, False])
        self.assertEqual([r["second_recording_bytes_identical"] for r in doc["recordings"]], [True, False])
        self.assertEqual([r["split_ticks"] for r in doc["recordings"]], [[0, 0], [0, 1]])
        # The same content in other bytes: identical, the bytes noted.
        doc, _ = summarize.summarize(self.batch_dir(content_same=True), "h", "sw", "a")
        self.assertEqual([(r["second_recording_identical"], r["second_recording_bytes_identical"]) for r in doc["recordings"]],
                         [(True, True), (True, False)])

    def test_mixed_or_missing_formats_are_refused(self):
        for formats in (("3.0", "2.5"), ("3.0", None)):
            with self.subTest(formats), self.assertRaises(SystemExit):
                summarize.summarize(self.batch_dir(formats), "h", "sw", "a")

    def test_a_missing_dirty_or_malformed_source_is_refused(self):
        for source, text in (("missing", "isn't recorded"), ({"commit": "abc", "dirty": False}, "no commit recorded"),
                             ({"commit": "0" * 40, "dirty": True, "status": [" M x"]}, "dirty tree"),
                             ({"commit": "0" * 40}, "dirty tree"),
                             ({"commit": "0" * 40, "dirty": False, "commitAtEnd": "0" * 40, "dirtyAtEnd": False}, "wasn't built"),
                             ({"commit": "0" * 40, "dirty": False, "built": True, "dirtyAtEnd": False}, "commit changed"),
                             ({"commit": "0" * 40, "dirty": False, "built": True, "commitAtEnd": "0" * 40}, "dirty after")):
            with self.subTest(source), self.assertRaises(SystemExit) as refused:
                summarize.summarize(self.batch_dir(source=source), "h", "sw", "a")
            self.assertIn(text, str(refused.exception))


class CheckBatches(unittest.TestCase):
    def setUp(self):
        self.results = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.results)
        rec = {"seed": 0, "players": 5, "move_every": 20, "ticks": 1200, "ticks_with_state_hash": 1200,
               "actions": 0, "client_events": 300, "record_exit": 0, "verify_exit": 0, "mismatch_ticks": 0,
               "verified_vs_recorded": True, "verified_run1_vs_run2": True, "sha256": "h",
               "second_recording_identical": True}
        sums = "h  s.sstr\n"
        (self.results / "batch-3.0-SHA256SUMS.txt").write_text(sums, encoding="utf-8")
        import hashlib
        self.batch = {"_file": "batch-3.0-x86_64.json",
                      "meta": {"record_format": "3.0", "sha256sums_sha256": hashlib.sha256(sums.encode()).hexdigest(),
                               "host": "h", "arch": "x86_64", "swift": "6.2.4", "build": "release",
                               "git_sha": "01234567", "git_dirty": False},
                      "recordings": [dict(rec, seed=n) for n in range(41)]}

    def errors(self, edit=None, fmt="3.0"):
        b = copy.deepcopy(self.batch)
        if edit:
            edit(b)
        return regenerate.check_batches(fmt, [b], self.results)

    def test_a_complete_batch_passes(self):
        self.assertEqual(self.errors(), [])

    def test_refusals(self):
        cases = (
            (lambda b: b["recordings"].pop(), "40 recordings, the batch is 41"),
            (lambda b: b["recordings"][3].update(verify_exit=1), "nonzero verify exit for seeds [3]"),
            (lambda b: b["recordings"][4].update(record_exit=1), "nonzero record exit for seeds [4]"),
            (lambda b: b["recordings"][5].update(second_recording_identical=False), "second recording differs for seeds [5]"),
            (lambda b: b["recordings"][6].pop("second_recording_identical"), "no second recording for seeds [6]"),
            (lambda b: b["meta"].update(sha256sums_sha256="0"), "differs from batch-3.0-SHA256SUMS.txt"),
            (lambda b: b["meta"].update(record_format="3.1"), "record_format 3.1, its name says 3.0"),
            (lambda b: b["meta"].update(git_dirty=True), "needs the clean commit"),
            (lambda b: b["meta"].pop("git_dirty"), "needs the clean commit"),
            (lambda b: b["meta"].update(git_sha=None), "needs the clean commit"),
        )
        for edit, text in cases:
            with self.subTest(text):
                self.assertTrue(any(text in e for e in self.errors(edit)), self.errors(edit))

    def test_a_format_without_its_sums_list_is_refused(self):
        self.assertEqual(self.errors(fmt="3.1")[0], "batch-3.1-SHA256SUMS.txt missing")

    def test_every_committed_batch_still_checks(self):
        # Whatever formats the host has committed (2.5, then 3.0, ...): each checks as committed.
        batches = regenerate.load_batches()
        self.assertIn("2.5", batches)
        for fmt, batch in batches.items():
            with self.subTest(fmt):
                self.assertEqual(regenerate.check_batches(fmt, batch), [])


import perturb_collect  # noqa: E402

DETECTED_LOG = """📼 Record: 3.1, complete
❌ Verification failed: mismatched ticks vs recorded=46
  tick 600: computed=aa recorded=bb
  tick 601: computed=cc recorded=dd
"""
VERIFIED_LOG = """📼 Record: 3.1, complete
✅ Verified state hashes: computed hashes match recorded ground truth
✅ Verified state hashes: identical across two re-evaluation runs
"""


class PerturbCollect(unittest.TestCase):
    """scripts/perturb_collect.py's reading rule, on logs in the runner's format."""

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        (self.dir / "logs").mkdir()

    def log(self, name, text, code):
        (self.dir / "logs" / f"{name}.log").write_text(text, encoding="utf-8")
        (self.dir / "logs" / f"{name}.exit").write_text(f"{code}\n", encoding="utf-8")

    def test_detected_verified_and_other_exits(self):
        self.log("a", DETECTED_LOG, 5)
        self.log("b", VERIFIED_LOG, 0)
        self.log("c", "❌ something else\n", 3)
        self.log("d", DETECTED_LOG.replace("  tick", "  no"), 5)
        logs = self.dir / "logs"
        self.assertEqual(perturb_collect.read(logs, "a"), {"exit": 5, "detected": True, "first_mismatch_tick": 600,
                                                           "detection_latency_ticks": 0, "mismatch_ticks": 46, "verified_lines": 0})
        self.assertEqual(perturb_collect.read(logs, "b")["verified_lines"], 2)
        self.assertFalse(perturb_collect.read(logs, "b")["detected"])
        self.assertEqual(perturb_collect.read(logs, "c")["exit"], 3)
        self.assertFalse(perturb_collect.read(logs, "c")["detected"])
        self.assertFalse(perturb_collect.read(logs, "d")["detected"])  # no tick line: not read as detected

    def test_runners_lines_must_agree(self):
        line = "runners: rr(022d8fdb) {}; rr2(dc6f85e7) {}\n"
        one = line.format("a" * 64, "b" * 64)
        self.assertEqual(perturb_collect.runners(one + one)["rr2"], ("dc6f85e7", "b" * 64))
        with self.assertRaises(SystemExit):
            perturb_collect.runners(one + line.format("a" * 64, "c" * 64))


class CheckPerturb31(unittest.TestCase):
    """regenerate.check_perturb31 on the committed set and on one mutant per rule."""

    def setUp(self):
        self.runs, self.controls = regenerate.load_perturb31()
        self.sums = regenerate.recorded_sums()
        self.batch_sha = regenerate.load_batches()["3.1"][0]["meta"]["git_sha"]

    def errors(self, runs=None, controls=None):
        return regenerate.check_perturb31(runs or self.runs, controls or self.controls, self.sums, self.batch_sha)

    def mutant(self, change, cell=("fixed", "1.0"), seed=3):
        runs = copy.deepcopy(self.runs)
        r = next(r for r in runs if (r["params"]["mode"], r["params"]["eps"]) == cell and r["params"]["seed"] == seed)
        change(r)
        return self.errors(runs=runs)

    def test_the_committed_set_passes(self):
        self.assertEqual(self.errors(), [])
        self.assertEqual(len(self.runs), 40)

    def test_refusals(self):
        def other_exit(r):
            r["metrics"].update(exit=3, detected=False)

        def wrong_latency(r):
            r["metrics"]["detection_latency_ticks"] = 1

        def foreign_recording(r):
            r["params"]["recording_sha256"] = "0" * 64

        def other_runner(r):
            r["meta"]["runner_sha256"] = "0" * 64

        def silent_exit_0(r):
            r["metrics"].update(exit=0, detected=False, verified_lines=1)

        for change in (other_exit, wrong_latency, foreign_recording, other_runner, silent_exit_0):
            with self.subTest(change.__name__):
                self.assertNotEqual(self.mutant(change), [])
        missing = [r for r in self.runs if not (r["params"]["mode"] == "float" and r["params"]["seed"] == 7)]
        self.assertTrue(any("seeds" in e for e in self.errors(runs=missing)))

    def test_cells_on_the_wrong_runner_are_refused(self):
        runs = copy.deepcopy(self.runs)
        rr2 = next(r for r in self.controls["runners"] if r["git_sha"] != self.batch_sha)
        for r in runs:
            if r["params"]["mode"] == "fixed":
                r["meta"].update(git_sha=rr2["git_sha"], runner_sha256=rr2["runner_sha256"])
        self.assertTrue(any("the matrix ran at" in e for e in self.errors(runs=runs)))

    def test_a_failed_control_is_refused(self):
        controls = copy.deepcopy(self.controls)
        controls["runners"][1]["runs"][4]["exit"] = 1
        self.assertTrue(any(e.startswith("control") for e in self.errors(controls=controls)))

    def test_the_readme_tables_are_the_regenerated_ones(self):
        readme = (TOPIC / "README.md").read_text(encoding="utf-8")  # ci-prose: deep-research/**/README*.md
        tables = regenerate.section_tables(readme, regenerate.PERTURB31_HEADING)
        self.assertEqual([t.strip() for t in tables],
                         [t.strip() for t in regenerate.perturb31_tables(self.runs, self.controls)])
        edited = readme.replace("| 46 / 46 |", "| 45 / 46 |")
        self.assertNotEqual([t.strip() for t in regenerate.section_tables(edited, regenerate.PERTURB31_HEADING)],
                            [t.strip() for t in regenerate.perturb31_tables(self.runs, self.controls)])


class CrossArch31(unittest.TestCase):
    """The committed 3.1 batches and cross-verify pass check_crossarch31; mutants of them are refused,
    and the tables count what differs."""

    def setUp(self):
        self.batches = regenerate.load_batches()["3.1"]
        self.verifies = regenerate.load_crossverify31()

    def test_the_committed_set_passes_and_renders(self):
        self.assertEqual(regenerate.check_crossarch31(self.batches, self.verifies), [])
        cross, comparison, per_recording = regenerate.crossarch31_tables(self.batches, self.verifies)
        self.assertIn("| x86_64 | 41 | 41/41 |", cross)
        self.assertIn("| byte-identical (file sha256) | 41/41 |", comparison)
        self.assertEqual(per_recording.count("| same | same |"), 41)

    def test_mutants_are_refused(self):
        def recording_swapped(batches, verifies):
            verifies[0]["recordings"][0]["recording_sha256"] = "0" * 64

        def seed_missing(batches, verifies):
            del verifies[0]["recordings"][-1]

        def other_commit(batches, verifies):
            batches[0]["meta"]["git_sha"] = "deadbeef"

        def own_recordings(batches, verifies):
            verifies[0]["meta"]["recorded_on"] = verifies[0]["meta"]["arch"]

        def one_arch(batches, verifies):
            batches[1]["meta"]["arch"] = batches[0]["meta"]["arch"]

        for change in (recording_swapped, seed_missing, other_commit, own_recordings, one_arch):
            with self.subTest(change.__name__):
                batches, verifies = copy.deepcopy(self.batches), copy.deepcopy(self.verifies)
                change(batches, verifies)
                self.assertTrue(regenerate.check_crossarch31(batches, verifies))

    def test_a_differing_recording_is_counted(self):
        batches = copy.deepcopy(self.batches)
        batches[0]["recordings"][3]["sha256"] = "f" * 64
        _, comparison, per_recording = regenerate.crossarch31_tables(batches, self.verifies)
        self.assertIn("| byte-identical (file sha256) | 40/41 |", comparison)
        self.assertIn("| content-identical (sha256 of the `--convert` JSON view) | 41/41 |", comparison)
        self.assertEqual(per_recording.count("| DIFFER | same |"), 1)


class CrossverifyCollect(unittest.TestCase):
    def test_pass_needs_exit_0_and_both_lines(self):
        d = pathlib.Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, d)
        (d / "records").mkdir(); (d / "logs").mkdir()
        runner = d / "runner"; runner.write_bytes(b"stand-in")
        ok = "Record: 3.1, complete\nVerified state hashes: a\nVerified state hashes: b\n"
        for seed, text, code in ((1, ok, 0), (2, "Record: 3.1, complete\nVerified state hashes: a\n", 0), (3, ok, 5)):
            (d / "records" / f"s{seed}.sstr").write_bytes(f"record {seed}".encode())
            (d / "logs" / f"s{seed}.log").write_text(text, encoding="utf-8")
            (d / "logs" / f"s{seed}.exit").write_text(f"{code}\n", encoding="utf-8")
        out = d / "out.json"
        subprocess.run([sys.executable, "-I", str(TOPIC / "scripts" / "crossverify_collect.py"), str(d / "logs"), str(d / "records"),
                        str(runner), str(out), "--arch", "arm64", "--host", "h", "--swift", "s", "--commit", "022d8fdb",
                        "--recorded-on", "x86_64"], check=True, capture_output=True)
        doc = json.loads(out.read_text(encoding="utf-8"))
        self.assertEqual([r["passed"] for r in doc["recordings"]], [True, False, False])
        self.assertEqual(doc["meta"]["record_format"], "3.1")
        self.assertEqual(doc["recordings"][0]["recording_sha256"], hashlib.sha256(b"record 1").hexdigest())


if __name__ == "__main__":
    unittest.main()
