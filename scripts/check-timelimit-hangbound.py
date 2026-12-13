#!/usr/bin/env python3
"""Every `.timeLimit` in Tests/ must exceed the hang bound (#1105).

A test's wait on an event that may never come ends at a hang bound (60 s) with a named failure
message. A suite whose `.timeLimit` is that long or shorter races it: "Time limit was exceeded"
can win, and the message that names the missing event is lost (#1430 round 5, R5-f).

The rule fails closed: it doesn't ask which tests reach a bound (the waits reach it through
many helpers: `TestGate.waitForArrivals`, `pollUntil`, the harnesses), it holds every `.timeLimit`
in a Tests/ Swift file to the largest bound. The bounds are read from the source, not written
here: each row of BOUNDS names the file and the declaration that holds one. A bound that can't be
read fails the check. A `.timeLimit(` that isn't `.minutes(N)` or `.seconds(N)` with a literal N
fails too, rather than being skipped: the check can't compare it.

Usage: scripts/check-timelimit-hangbound.py [--self-test] [repo root]
"""

import io
import pathlib
import re
import sys
import tempfile

# (file holding the bound, the declaration whose `.seconds(N)` is it)
BOUNDS = [
    ("Sources/SwiftStateTurnsTesting/TurnDriver.swift",
     r"static\s+let\s+hangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)"),
    ("Tests/SwiftStateTreeTestSupport/TestGate.swift",
     r"let\s+testHangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)"),
    ("Tests/SwiftStateTurnsTests/Support/HangBound.swift",
     r"let\s+turnTestHangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)"),
]

STRING = re.compile(r'"(?:\\.|[^"\\])*"')
LIMIT = re.compile(r"\.timeLimit\(\s*\.(minutes|seconds)\(\s*(\d+)\s*\)\s*\)")
ANY_LIMIT = re.compile(r"\.timeLimit\(")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def code_text(text: str) -> str:
    return "\n".join(code_of(line) for line in text.splitlines())


def read_bounds(root: pathlib.Path, problems):
    """(bound in seconds, the file that declares it) per row that could be read."""
    rows = []
    for name, declaration in BOUNDS:
        path = root / name
        if not path.exists():
            problems.append(f"{name}: the file with the hang bound doesn't exist")
            continue
        found = re.search(declaration, code_text(path.read_text(encoding="utf-8")))
        if not found:
            problems.append(f"{name}: no declaration matching {declaration}")
            continue
        rows.append((int(found.group(1)), name))
    return rows


def check(root: pathlib.Path, out) -> int:
    problems = []
    rows = read_bounds(root, problems)
    checked = 0
    tests = root / "Tests"
    if tests.is_dir() and rows:
        bound, source = max(rows)
        for path in sorted(tests.rglob("*.swift")):
            code = code_text(path.read_text(encoding="utf-8"))
            name = path.relative_to(root).as_posix()
            for m in ANY_LIMIT.finditer(code):
                line = code.count("\n", 0, m.start()) + 1
                literal = LIMIT.match(code, m.start())
                if not literal:
                    problems.append(f"{name}:{line}: a .timeLimit this check can't read (only .minutes(N) / .seconds(N) with a literal N); compare it with the {bound} s hang bound by hand and use that form")
                    continue
                checked += 1
                value = int(literal.group(2))
                seconds = value * 60 if literal.group(1) == "minutes" else value
                if seconds <= bound:
                    problems.append(
                        f"{name}:{line}: .timeLimit({literal.group(1)} {value}) is not longer than the {bound} s hang bound "
                        f"({source}): the named failure of a wait that hits the bound races \"Time limit was exceeded\"; "
                        f"give the suite more than {bound} s"
                    )
    for problem in problems:
        print(problem, file=out)
    if problems:
        print(f"check-timelimit-hangbound: {len(problems)} failure(s)", file=out)
        return 1
    print(f"check-timelimit-hangbound: {checked} limit(s), all longer than the hang bound", file=out)
    return 0


# The self-test's tree: the three bound files, plus each case's test files.
BOUND_FILES = {
    "Sources/SwiftStateTurnsTesting/TurnDriver.swift":
        "package enum TurnDriver {\n    package static let hangBound: Duration = .seconds(60)\n}\n",
    "Tests/SwiftStateTreeTestSupport/TestGate.swift": "package let testHangBound: Duration = .seconds(60)\n",
    "Tests/SwiftStateTurnsTests/Support/HangBound.swift": "let turnTestHangBound: Duration = .seconds(60)\n",
}


def self_test() -> int:
    def tree(**files):
        return {**BOUND_FILES, **files}

    cases = [
        ("a limit of two minutes", tree(**{"Tests/A/Ok.swift":
            '@Suite("x", .timeLimit(.minutes(2)))\nstruct S { }\n'}), 0),
        ("a limit of one minute, in a file that uses no helper at all", tree(**{"Tests/A/Bad.swift":
            '@Suite("x", .timeLimit(.minutes(1)))\nstruct S { }\n'}), 1),
        ("60 seconds", tree(**{"Tests/A/Bad.swift":
            '@Suite("x", .timeLimit(.seconds(60)))\nstruct S { }\n'}), 1),
        ("61 seconds", tree(**{"Tests/A/Ok.swift":
            '@Suite("x", .timeLimit(.seconds(61)))\nstruct S { }\n'}), 0),
        ("a per-test limit", tree(**{"Tests/A/Bad.swift":
            'struct S {\n    @Test("t", .timeLimit(.minutes(1)))\n    func t() { }\n}\n'}), 1),
        ("a limit only in a comment and a string", tree(**{"Tests/A/Ok.swift":
            '// .timeLimit(.minutes(1))\nlet s = ".timeLimit(.minutes(1))"\nstruct S { }\n'}), 0),
        ("a limit of a form the check can't read", tree(**{"Tests/A/Odd.swift":
            'let n = 5\n@Suite("x", .timeLimit(.minutes(n)))\nstruct S { }\n'}), 1),
        ("a limit of another unit form", tree(**{"Tests/A/Odd.swift":
            '@Suite("x", .timeLimit(.hours(1)))\nstruct S { }\n'}), 1),
        ("the largest bound counts (90 s, a 90 s limit)", tree(**{
            "Tests/SwiftStateTreeTestSupport/TestGate.swift": "package let testHangBound: Duration = .seconds(90)\n",
            "Tests/A/Bad.swift": '@Suite("x", .timeLimit(.seconds(90)))\nstruct S { }\n'}), 1),
        ("a bound file without its declaration", {**BOUND_FILES, "Tests/SwiftStateTreeTestSupport/TestGate.swift": "// gone\n"}, 1),
        ("a missing bound file", {k: v for k, v in BOUND_FILES.items() if "TurnDriver" not in k}, 1),
    ]
    failed = 0
    for label, files, want in cases:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for name, body in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(body, encoding="utf-8")
            sink = io.StringIO()
            got = check(root, sink)
        if got != want:
            print(f"self-test: {label}: expected {want}, got {got}\n{sink.getvalue()}")
            failed += 1
    if failed:
        return 1
    print(f"check-timelimit-hangbound self-test: {len(cases)} case(s) ok")
    return 0


def main(argv) -> int:
    if "--self-test" in argv:
        return self_test()
    args = [a for a in argv if not a.startswith("--")]
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    return check(root, sys.stdout)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
