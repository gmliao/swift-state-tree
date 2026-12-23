#!/usr/bin/env python3
"""Tests that block a thread on a semaphore or a sleep (#1721).

Swift concurrency's cooperative pool has about one thread per core. A test that blocks one of
them (in an async test body, an actor's step, a port call, a Task) while it waits for other pool
work can starve the pool: on a small runner the work it waits for never runs, and the row hangs or
gives up (#1700's macOS CI, SupersedeCloseOrderTests). So a blocking wait in Tests/ needs a
decision, not a pattern match. The check flags, in tracked Swift files under Tests/:

  - `x.wait(` and `x.wait(timeout:` where `x` is declared in the same file as a
    `DispatchSemaphore`, `NSCondition`, `NSConditionLock` or `DispatchGroup`, or as a type whose
    own `wait()` blocks on one (a class or struct in the file holding a `DispatchSemaphore`); a
    parameter of those types counts, and so does a member (`box.done.wait()`);
  - `usleep(`, `sleep(` (as a whole call) and `Thread.sleep(`.

A flagged line passes with a marker on it or on the line before it:

  // blocking-wait: exit-test child         the code runs in an exit test's child process, where
                                            no pool work is waited for
  // blocking-wait: own thread (<what>)     the wait runs on a thread the test started, or is
                                            released only by one (the release needs no pool
                                            thread)

Any other line counts against scripts/blocking-waits-baseline.txt: one `<count> <file>  # <reason>`
line per file. A file above its line fails, and so does a file below it (lower the line, which can
only shrink) and a line for a file that has no flagged line. A reason names what the wait blocks
and the issue that removes it.

`//` comments, one-line string literals and the lines of a multi-line (triple-quoted) string literal are
skipped before matching; a block comment is read as code. A declaration (`func sleep(`) isn't a
call. A `.wait(` preceded by `await` is an async wait and isn't flagged.

Usage: scripts/check-blocking-waits.py [--self-test] [repo root]
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

BASELINE = "scripts/blocking-waits-baseline.txt"
BLOCKING_TYPES = r"(?:DispatchSemaphore|NSCondition|NSConditionLock|DispatchGroup)"
DECLARED = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*" + BLOCKING_TYPES + r"\b[^=]*)?=\s*" + BLOCKING_TYPES + r"\s*\(")
DECLARED_TYPED = re.compile(r"\b(\w+)\s*:\s*" + BLOCKING_TYPES + r"\b")
MULTI = re.compile(r"\b(\w+)\s*=\s*" + BLOCKING_TYPES + r"\s*\(")
TYPE_DECL = re.compile(r"\b(?:final\s+)?(?:class|struct)\s+(\w+)")
SLEEPS = re.compile(r"(?<![\w.])(?<!func )(?:usleep|sleep)\s*\(|\bThread\.sleep\s*\(")
MARKER = re.compile(r"//\s*blocking-wait:\s*(.*?)\s*$")
REASONS = (re.compile(r"^exit-test child$"), re.compile(r"^own thread \(.+\)$"))
STRING = re.compile(r'"(?:\\.|[^"\\])*"')


def strip(line: str) -> str:
    code = STRING.sub('""', line)
    cut = code.find("//")
    return code if cut < 0 else code[:cut]


def tracked(root: Path) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "Tests/"], capture_output=True, check=True)
    return sorted(p for p in out.stdout.decode().split("\0") if p.endswith(".swift"))


def blocking_names(lines: list[str]) -> set[str]:
    names: set[str] = set()
    types: set[str] = set()
    current_type = None
    for line in lines:
        code = strip(line)
        t = TYPE_DECL.search(code)
        if t:
            current_type = t.group(1)
        for rx in (DECLARED, DECLARED_TYPED, MULTI):
            for m in rx.finditer(code):
                names.add(m.group(1))
                if current_type:
                    types.add(current_type)
    # A variable of a type that holds a semaphore: `let s = SyncSignal()`.
    if types:
        holder = re.compile(r"\b(\w+)\s*(?::\s*(?:" + "|".join(types) + r")\b[^=,]*)?=\s*(?:" + "|".join(types) + r")\s*\(")
        for line in lines:
            for m in holder.finditer(strip(line)):
                names.add(m.group(1))
    return names


def findings_in(rel: str, text: str) -> tuple[list[str], list[str]]:
    """(problems, unmarked flagged lines)."""
    lines = text.splitlines()
    names = blocking_names(lines)
    wait = re.compile(r"(?<!\w)(" + "|".join(map(re.escape, sorted(names))) + r")\s*\.wait\s*\(") if names else None
    problems, flagged = [], []
    in_literal = False
    for i, line in enumerate(lines):
        # A multi-line string literal (a lint test's fixture source) is text, not code.
        if line.count('"""') % 2 == 1:
            in_literal = not in_literal
            continue
        if in_literal:
            continue
        code = strip(line)
        hit = bool(SLEEPS.search(code))
        if wait:
            for m in wait.finditer(code):
                if not re.search(r"\bawait\s+$", code[:m.start()]):
                    hit = True
        if not hit:
            continue
        marker = MARKER.search(line) or (MARKER.search(lines[i - 1]) if i > 0 and lines[i - 1].strip().startswith("//") else None)
        where = f"{rel}:{i + 1}"
        if marker:
            if not any(r.match(marker.group(1)) for r in REASONS):
                problems.append(f"{where}: `blocking-wait: {marker.group(1)}` isn't `exit-test child` or `own thread (<what>)`")
            continue
        flagged.append(where)
    return problems, flagged


def read_baseline(root: Path) -> tuple[dict[str, int], list[str]]:
    path = root / BASELINE
    counts: dict[str, int] = {}
    problems = []
    if not path.exists():
        return counts, problems
    for no, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = re.fullmatch(r"(\d+)\s+(\S+)\s+#\s*(\S.*)", line)
        if not m:
            problems.append(f"{BASELINE}:{no}: not `<count> <file>  # <reason>`: {raw}")
            continue
        counts[m.group(2)] = int(m.group(1))
    return counts, problems


def check(root: Path) -> list[str]:
    baseline, problems = read_baseline(root)
    per_file: dict[str, list[str]] = {}
    files = tracked(root)
    if not files:
        return problems + ["no tracked Swift file under Tests/: a wrong root, or a moved Tests/, would check nothing"]
    for rel in files:
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
        p, flagged = findings_in(rel, text)
        problems += p
        if flagged:
            per_file[rel] = flagged
    for rel, flagged in per_file.items():
        allowed = baseline.get(rel, 0)
        if len(flagged) > allowed:
            problems.append(f"{rel}: {len(flagged)} blocking wait(s), the baseline allows {allowed}: {', '.join(flagged)}. "
                            "Wait without blocking a pool thread (an async wait, TestGate, a thread the test owns), "
                            "or mark a wait on the test's own thread or in an exit-test child")
        elif len(flagged) < allowed:
            problems.append(f"{rel}: {len(flagged)} blocking wait(s), below the baseline's {allowed}: lower its line in {BASELINE}")
    for rel in baseline:
        if rel not in per_file:
            problems.append(f"{BASELINE}: {rel} has no unmarked blocking wait: remove its line")
    return problems


def self_test() -> bool:
    ok = True

    def expect(label: str, got: list[str], wanted: list[str]) -> None:
        nonlocal ok
        if len(got) != len(wanted) or any(not any(w in g for g in got) for w in wanted):
            print(f"self-test {label}: wanted {wanted or 'no problem'}, got {got}")
            ok = False

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        (root / "Tests/T").mkdir(parents=True)
        (root / "scripts").mkdir()
        f = root / "Tests/T/A.swift"
        expect("no Swift file under Tests/", check(root), ["no tracked Swift file"])

        def run(code: str, baseline: str = "") -> list[str]:
            f.write_text(code, encoding="utf-8")
            (root / BASELINE).write_text(baseline, encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            return check(root)

        expect("semaphore wait", run("let gate = DispatchSemaphore(value: 0)\nfunc f() async { gate.wait() }\n"), ["allows 0"])
        expect("timed wait", run("let gate = DispatchSemaphore(value: 0)\n_ = gate.wait(timeout: .now())\n"), ["allows 0"])
        expect("two on one line", run("let a = DispatchSemaphore(value: 0), b = DispatchSemaphore(value: 0)\nb.wait()\n"), ["allows 0"])
        expect("condition", run("private let condition = NSCondition()\nwhile x { condition.wait() }\n"), ["allows 0"])
        expect("holder type", run("final class Sig {\n    private let s = DispatchSemaphore(value: 0)\n}\nlet done = Sig()\ndone.wait()\n"),
               ["allows 0"])
        expect("parameter", run("func w(_ s: DispatchSemaphore) { s.wait() }\n"), ["allows 0"])
        expect("member", run("final class Box { let done = DispatchSemaphore(value: 0) }\nbox.done.wait()\n"), ["allows 0"])
        expect("usleep", run("usleep(100)\n"), ["allows 0"])
        expect("Thread.sleep", run("Thread.sleep(forTimeInterval: 1)\n"), ["allows 0"])
        expect("async wait isn't flagged", run("let gate = DispatchSemaphore(value: 0)\nawait gate.wait()\n"), [])
        expect("other wait isn't flagged", run("try channel.close().wait()\nawait signal.wait()\n"), [])
        expect("Task.sleep isn't flagged", run("try await Task.sleep(for: .seconds(1))\n"), [])
        expect("string isn't flagged", run("let gate = DispatchSemaphore(value: 0)\nlet s = \"gate.wait() usleep(1)\"\n"), [])
        expect("multi-line literal isn't flagged", run('let src = """\n  gate.wait()\n  usleep(1)\n  """\n'), [])
        expect("declaration isn't flagged", run("func sleep(until t: Int) async {}\nfunc usleep(_ u: UInt32) {}\n"), [])
        expect("comment isn't flagged", run("// usleep(1)\n"), [])
        expect("marker on the line", run("usleep(1) // blocking-wait: exit-test child\n"), [])
        expect("marker above", run("// blocking-wait: own thread (the poster)\nusleep(1)\n"), [])
        expect("bad marker", run("usleep(1) // blocking-wait: fine\n"), ["isn't `exit-test child`"])
        expect("baseline allows", run("usleep(1)\n", "1 Tests/T/A.swift  # #1721\n"), [])
        expect("baseline above", run("usleep(1)\nusleep(2)\n", "1 Tests/T/A.swift  # #1721\n"), ["allows 1"])
        expect("baseline below", run("usleep(1)\n", "2 Tests/T/A.swift  # #1721\n"), ["lower its line"])
        expect("baseline stale", run("let x = 1\n", "1 Tests/T/A.swift  # #1721\n"), ["remove its line"])
        expect("baseline without reason", run("usleep(1)\n", "1 Tests/T/A.swift\n"), ["not `<count> <file>", "allows 0"])
    if ok:
        print("check-blocking-waits: self-test passed")
    return ok


def main(argv: list[str]) -> int:
    args = argv[1:]
    if args == ["--self-test"]:
        return 0 if self_test() else 1
    if any(a.startswith("-") for a in args) or len(args) > 1:
        print(__doc__)
        return 2
    problems = check(Path(args[0]) if args else Path("."))
    for p in problems:
        print(p)
    if problems:
        print(f"check-blocking-waits: {len(problems)} problem(s)")
        return 1
    print("check-blocking-waits: no blocking wait outside a marker or the baseline")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
