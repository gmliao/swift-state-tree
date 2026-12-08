#!/usr/bin/env python3
"""A ratchet on the test-only hooks in Sources (#1136).

Counts, per file under Sources/, the declarations whose name contains `ForTesting`: a func,
var, let, enum case, type (class, struct, enum, actor, protocol) or typealias. The counts are
compared with scripts/fortesting-baseline.txt, one `<count> <file>` line per file, sorted by
file:
- a file above its line (or with no line): fails. A test's wait, hold or read goes through a
  harness's port (`KeeperTestPort`, the turn driver), not a new hook; a hook that is needed
  raises the file's line in the same change, and the change says why.
- a file below its line: fails until the line is lowered, so a count only goes down.

One line per file, so two changes that each remove a hook merge cleanly when they touch
different files, and conflict in git when they touch the same one: neither can leave main with
a count the baseline doesn't match.

Not counted: the `…ForHarness` entries behind `KeeperTestPort`. They are the port's backing, the
sanctioned way in; what the ratchet holds down is hooks that tests reach directly.

With `--base-baseline <file>` (the base branch's baseline), each file above its line in the
base's table prints `BASELINE RAISED: <file> a -> b` and a warning, so the change's description
states the reason. It warns and doesn't fail: a needed hook is allowed, and its reason is read.

Usage: scripts/check-fortesting-ratchet.py [--self-test | --write-baseline]
           [--base-baseline <file>] [repo root]
"""
import collections
import contextlib
import io
import pathlib
import re
import sys
import tempfile

BASELINE = "scripts/fortesting-baseline.txt"
DECLARATION = re.compile(
    r"\b(?:func|var|let|case|class|struct|enum|actor|protocol|typealias)\s+`?(\w*ForTesting\w*)"
)


def count(root: pathlib.Path) -> dict:
    counts = collections.OrderedDict()
    for path in sorted((root / "Sources").rglob("*.swift")):
        found = 0
        for line in path.read_text(encoding="utf-8").splitlines():
            found += len(DECLARATION.findall(line.split("//", 1)[0]))
        if found:
            counts[path.relative_to(root).as_posix()] = found
    return counts


def render(counts: dict) -> str:
    return "".join(f"{n} {name}\n" for name, n in sorted(counts.items()))


def parse(text: str):
    """The baseline's table, or None when a line isn't `<count> <file>` or names a file twice
    (the later line would hide the earlier one)."""
    table = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        parts = line.split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            return None
        if parts[1].strip() in table:
            return None
        table[parts[1].strip()] = int(parts[0])
    return table


def check(root: pathlib.Path, base_baseline=None) -> int:
    baseline_path = root / BASELINE
    if not baseline_path.is_file():
        print(f"check-fortesting-ratchet: {BASELINE} is missing; run with --write-baseline", file=sys.stderr)
        return 1
    baseline = parse(baseline_path.read_text(encoding="utf-8"))
    if baseline is None:
        print(f"check-fortesting-ratchet: {BASELINE} has a line that isn't `<count> <file>`, or names a file twice", file=sys.stderr)
        return 1
    now = count(root)
    failed = 0
    for name in sorted(set(now) | set(baseline)):
        have, was = now.get(name, 0), baseline.get(name, 0)
        if have > was:
            failed += 1
            print(
                f"check-fortesting-ratchet: {name}: {have} ForTesting declaration(s), baseline {was}. "
                "Reach the keeper through KeeperTestPort (or the turn driver) instead of a new hook; "
                f"a hook that is needed raises its line in {BASELINE} in the same change, with the reason in the change.",
                file=sys.stderr,
            )
        elif have < was:
            failed += 1
            print(
                f"check-fortesting-ratchet: {name}: {have} ForTesting declaration(s), baseline {was}. "
                f"Lower its line in {BASELINE} (--write-baseline), so the count only goes down.",
                file=sys.stderr,
            )
    if failed:
        return 1
    total = sum(now.values())
    if base_baseline is not None:
        base = parse(base_baseline.read_text(encoding="utf-8")) if base_baseline.is_file() else None
        # An empty base (the base branch has no baseline yet) is no base to compare with.
        # Per file, not by total: a hook added in one file and one removed in another is a raise.
        for name in sorted(now) if base else []:
            if now[name] > base.get(name, 0):
                print(f"BASELINE RAISED: {name} {base.get(name, 0)} -> {now[name]}")
                print(
                    f"::warning file={BASELINE}::the ForTesting baseline of {name} rose from {base.get(name, 0)} to {now[name]}; "
                    "the change's description states the reason"
                )
    print(f"check-fortesting-ratchet: {total} ForTesting declarations in {len(now)} files, at the baseline")
    return 0


def self_test() -> int:
    hook = "func waitForTesting() {}"
    cases = [
        ("at the baseline", {"Sources/M/A.swift": [hook, "var hookForTesting: Int = 0"]}, "2 Sources/M/A.swift\n", None, 0, None),
        ("one above", {"Sources/M/A.swift": [hook, "let peekForTesting = 1"]}, "1 Sources/M/A.swift\n", None, 1, None),
        ("one below", {"Sources/M/A.swift": [hook]}, "2 Sources/M/A.swift\n", None, 1, None),
        ("a new file with a hook", {"Sources/M/A.swift": [hook], "Sources/M/B.swift": [hook]}, "1 Sources/M/A.swift\n", None, 1, None),
        ("a listed file that lost its hooks", {"Sources/M/A.swift": ["func wait() {}"]}, "1 Sources/M/A.swift\n", None, 1, None),
        ("the same total in other files fails", {"Sources/M/A.swift": [hook, hook], "Sources/M/B.swift": []}, "1 Sources/M/A.swift\n1 Sources/M/B.swift\n", None, 1, None),
        ("a comment and a call don't count", {"Sources/M/A.swift": ["// func oldForTesting()", "x.waitForTesting()", hook]}, "1 Sources/M/A.swift\n", None, 0, None),
        ("two on one line", {"Sources/M/A.swift": ["var aForTesting = 0; var bForTesting = 0"]}, "2 Sources/M/A.swift\n", None, 0, None),
        ("an enum case and a type count", {"Sources/M/A.swift": ["case heldForTesting", "struct ProbeForTesting {}", "typealias HookForTesting = Int"]}, "3 Sources/M/A.swift\n", None, 0, None),
        ("a ForHarness entry doesn't count", {"Sources/M/A.swift": ["func settleForHarness() {}", hook]}, "1 Sources/M/A.swift\n", None, 0, None),
        ("Tests/ isn't counted", {"Sources/M/A.swift": [hook], "Tests/T/A.swift": [hook, hook]}, "1 Sources/M/A.swift\n", None, 0, None),
        ("no baseline file", {"Sources/M/A.swift": [hook]}, None, None, 1, None),
        ("a baseline line that isn't a count", {"Sources/M/A.swift": [hook]}, "one Sources/M/A.swift\n", None, 1, None),
        ("a file named twice in the baseline", {"Sources/M/A.swift": [hook]}, "5 Sources/M/A.swift\n1 Sources/M/A.swift\n", None, 1, None),
        ("a raise over the base's baseline warns", {"Sources/M/A.swift": [hook, hook]}, "2 Sources/M/A.swift\n", "1 Sources/M/A.swift\n", 0, True),
        ("an empty base baseline is no base", {"Sources/M/A.swift": [hook]}, "1 Sources/M/A.swift\n", "", 0, False),
        ("one file up and one down against the base warns for the raised one", {"Sources/M/A.swift": [hook, hook], "Sources/M/B.swift": []}, "2 Sources/M/A.swift\n", "1 Sources/M/A.swift\n1 Sources/M/B.swift\n", 0, "BASELINE RAISED: Sources/M/A.swift 1 -> 2"),
        ("no raise, no warning", {"Sources/M/A.swift": [hook]}, "1 Sources/M/A.swift\n", "1 Sources/M/A.swift\n", 0, False),
    ]
    failed = 0
    for name, files, baseline, base, expected, raised in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "scripts").mkdir()
            for file, lines in files.items():
                (root / file).parent.mkdir(parents=True, exist_ok=True)
                (root / file).write_text("\n".join(lines) + "\n", encoding="utf-8")
            if baseline is not None:
                (root / BASELINE).write_text(baseline, encoding="utf-8")
            base_path = None
            if base is not None:
                base_path = root / "base-baseline.txt"
                base_path.write_text(base, encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                got = check(root, base_path)
            if got != expected:
                failed += 1
                print(f"self-test FAIL: {name}: exit {got}, expected {expected}", file=sys.stderr)
            printed = out.getvalue()
            wrong = (raised not in printed) if isinstance(raised, str) else (raised is not None and ("BASELINE RAISED" in printed) != raised)
            if wrong:
                failed += 1
                print(f"self-test FAIL: {name}: BASELINE RAISED lines: {printed!r}, expected {raised!r}", file=sys.stderr)
    if failed:
        return 1
    print(f"check-fortesting-ratchet: self-test passed ({len(cases)} cases)")
    return 0


def main() -> int:
    args = sys.argv[1:]
    if args[:1] == ["--self-test"]:
        return self_test()
    write = args[:1] == ["--write-baseline"]
    if write:
        args = args[1:]
    base = None
    if args[:1] == ["--base-baseline"]:
        if len(args) < 2:
            print("check-fortesting-ratchet: --base-baseline needs a file", file=sys.stderr)
            return 2
        base = pathlib.Path(args[1])
        args = args[2:]
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    if write:
        counts = count(root)
        (root / BASELINE).write_text(render(counts), encoding="utf-8")
        print(f"check-fortesting-ratchet: wrote {BASELINE}: {sum(counts.values())} in {len(counts)} files")
        return 0
    return check(root, base)


if __name__ == "__main__":
    sys.exit(main())
