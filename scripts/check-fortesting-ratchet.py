#!/usr/bin/env python3
"""A ratchet on the test-only hooks in Sources (#1136).

Counts the declarations under Sources/ whose name contains `ForTesting` (a func, var or let)
and compares the count with scripts/fortesting-baseline.txt:
- above the baseline: fails. A test's wait, hold or read goes through a harness's port
  (`KeeperTestPort`, the turn driver), not a new hook; a hook that is needed raises the
  baseline in the same change, and the change says why.
- below the baseline: fails until the baseline is lowered, so the count only goes down.

Usage: scripts/check-fortesting-ratchet.py [--self-test | --write-baseline] [repo root]
"""
import pathlib
import re
import sys
import tempfile

BASELINE = "scripts/fortesting-baseline.txt"
DECLARATION = re.compile(r"\b(?:func|var|let)\s+`?(\w*ForTesting\w*)")


def count(root: pathlib.Path) -> int:
    total = 0
    for path in sorted((root / "Sources").rglob("*.swift")):
        for line in path.read_text(encoding="utf-8").splitlines():
            code = line.split("//", 1)[0]
            total += len(DECLARATION.findall(code))
    return total


def check(root: pathlib.Path) -> int:
    baseline_path = root / BASELINE
    if not baseline_path.is_file():
        print(f"check-fortesting-ratchet: {BASELINE} is missing; run with --write-baseline", file=sys.stderr)
        return 1
    try:
        baseline = int(baseline_path.read_text(encoding="utf-8").split()[0])
    except (IndexError, ValueError):
        print(f"check-fortesting-ratchet: {BASELINE} holds no number", file=sys.stderr)
        return 1
    now = count(root)
    if now > baseline:
        print(
            f"check-fortesting-ratchet: {now} ForTesting declarations in Sources, baseline {baseline}. "
            "Reach the keeper through KeeperTestPort (or the turn driver) instead of a new hook; "
            f"a hook that is needed raises {BASELINE} in the same change, with the reason in the change.",
            file=sys.stderr,
        )
        return 1
    if now < baseline:
        print(
            f"check-fortesting-ratchet: {now} ForTesting declarations in Sources, baseline {baseline}. "
            f"Lower {BASELINE} to {now} (--write-baseline), so the count only goes down.",
            file=sys.stderr,
        )
        return 1
    print(f"check-fortesting-ratchet: {now} ForTesting declarations in Sources, at the baseline")
    return 0


def self_test() -> int:
    cases = [
        ("at the baseline", ["func waitForTesting() {}", "var hookForTesting: Int = 0"], "2", 0),
        ("one above", ["func waitForTesting() {}", "let peekForTesting = 1"], "1", 1),
        ("one below", ["func waitForTesting() {}"], "2", 1),
        ("a comment and a call don't count", ["// func oldForTesting()", "x.waitForTesting()", "func waitForTesting() {}"], "1", 0),
        ("two on one line", ["var aForTesting = 0; var bForTesting = 0"], "2", 0),
        ("no baseline number", ["func waitForTesting() {}"], "", 1),
    ]
    failed = 0
    for name, lines, baseline, expected in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "Sources" / "M").mkdir(parents=True)
            (root / "scripts").mkdir()
            (root / "Sources" / "M" / "A.swift").write_text("\n".join(lines) + "\n", encoding="utf-8")
            (root / BASELINE).write_text(baseline + "\n", encoding="utf-8")
            stderr, sys.stderr = sys.stderr, open("/dev/null", "w")
            stdout, sys.stdout = sys.stdout, open("/dev/null", "w")
            try:
                got = check(root)
            finally:
                sys.stderr.close()
                sys.stdout.close()
                sys.stderr, sys.stdout = stderr, stdout
            if got != expected:
                failed += 1
                print(f"self-test FAIL: {name}: exit {got}, expected {expected}", file=sys.stderr)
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
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    if write:
        (root / BASELINE).write_text(f"{count(root)}\n", encoding="utf-8")
        print(f"check-fortesting-ratchet: wrote {BASELINE}: {count(root)}")
        return 0
    return check(root)


if __name__ == "__main__":
    sys.exit(main())
