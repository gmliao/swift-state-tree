#!/usr/bin/env python3
"""A suite's `.timeLimit` must exceed the hang bound of the waits its tests use (#1105).

A test's wait on an event that may never come ends at a hang bound (60 s) with a named failure
message. A suite whose `.timeLimit` is that long or shorter races it: "Time limit was exceeded"
can win, and the message that names the missing event is lost (#1430 round 5, R5-f).

The bounds are read from the source, not written here. Each row of BOUNDS names the file and the
declaration that holds a bound, and the identifiers that put a test under it. A Tests/ Swift file
that names one of the identifiers (outside comments and strings) is under that bound, and every
`.timeLimit(.minutes(N))` / `.timeLimit(.seconds(N))` in it must be longer. The check is per file,
not per suite: a file with two suites holds both to the bound.

Usage: scripts/check-timelimit-hangbound.py [--self-test] [repo root]
"""

import io
import pathlib
import re
import sys
import tempfile

# (file holding the bound, the declaration whose `.seconds(N)` is it, identifiers that use it)
BOUNDS = [
    (
        "Sources/SwiftStateTurnsTesting/TurnDriver.swift",
        r"static\s+let\s+hangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)",
        ["TurnDriver", "KeeperTestHarness", "FlowHarness", "KeeperReplay", "AdapterTestHarness", "DeterminismCheck"],
    ),
    (
        "Tests/SwiftStateTreeTestSupport/TestGate.swift",
        r"let\s+testHangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)",
        ["testHangBound", "withinHangBound", "resultWithinHangBound", "RecordingConnection"],
    ),
    (
        "Tests/SwiftStateTurnsTests/Support/HangBound.swift",
        r"let\s+turnTestHangBound\s*:\s*Duration\s*=\s*\.seconds\((\d+)\)",
        ["turnTestHangBound"],
    ),
]

STRING = re.compile(r'"(?:\\.|[^"\\])*"')
LIMIT = re.compile(r"\.timeLimit\(\s*\.(minutes|seconds)\(\s*(\d+)\s*\)\s*\)")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def code_text(text: str) -> str:
    return "\n".join(code_of(line) for line in text.splitlines())


def read_bounds(root: pathlib.Path, problems):
    """(bound in seconds, identifier pattern, source file) per row."""
    rows = []
    for name, declaration, identifiers in BOUNDS:
        path = root / name
        if not path.exists():
            problems.append(f"{name}: the file with the hang bound doesn't exist")
            continue
        found = re.search(declaration, code_text(path.read_text(encoding="utf-8")))
        if not found:
            problems.append(f"{name}: no declaration matching {declaration}")
            continue
        pattern = re.compile(r"\b(" + "|".join(identifiers) + r")\b")
        rows.append((int(found.group(1)), pattern, name))
    return rows


def check(root: pathlib.Path, out) -> int:
    problems = []
    rows = read_bounds(root, problems)
    checked = 0
    tests = root / "Tests"
    if tests.is_dir() and rows:
        for path in sorted(tests.rglob("*.swift")):
            code = code_text(path.read_text(encoding="utf-8"))
            limits = [(m.group(1), int(m.group(2)), code.count("\n", 0, m.start()) + 1) for m in LIMIT.finditer(code)]
            if not limits:
                continue
            name = path.relative_to(root).as_posix()
            for bound, pattern, source in rows:
                used = pattern.search(code)
                if not used:
                    continue
                for unit, value, line in limits:
                    checked += 1
                    seconds = value * 60 if unit == "minutes" else value
                    if seconds <= bound:
                        problems.append(
                            f"{name}:{line}: .timeLimit({unit} {value}) is not longer than the {bound} s hang bound "
                            f"({source}), which this file reaches through `{used.group(1)}`: the named failure races "
                            f"\"Time limit was exceeded\"; give the suite more than {bound} s"
                        )
    for problem in problems:
        print(problem, file=out)
    if problems:
        print(f"check-timelimit-hangbound: {len(problems)} failure(s)", file=out)
        return 1
    print(f"check-timelimit-hangbound: {checked} limit(s) under a hang bound, all longer", file=out)
    return 0


# The self-test's tree: the three bound files, then one passing and one failing row.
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
        ("a driver user with two minutes", tree(**{"Tests/A/Ok.swift":
            '@Suite("x", .timeLimit(.minutes(2)))\nstruct S { let h = KeeperTestHarness() }\n'}), 0),
        ("a driver user with one minute", tree(**{"Tests/A/Bad.swift":
            '@Suite("x", .timeLimit(.minutes(1)))\nstruct S { let h = KeeperTestHarness() }\n'}), 1),
        ("a user of withinHangBound with 60 seconds", tree(**{"Tests/A/Bad.swift":
            '@Suite("x", .timeLimit(.seconds(60)))\nstruct S { func f() async { _ = await withinHangBound { } } }\n'}), 1),
        ("a user of withinHangBound with 61 seconds", tree(**{"Tests/A/Ok.swift":
            '@Suite("x", .timeLimit(.seconds(61)))\nstruct S { func f() async { _ = await withinHangBound { } } }\n'}), 0),
        ("a suite that uses no bound, one minute", tree(**{"Tests/A/Plain.swift":
            '@Suite("x", .timeLimit(.minutes(1)))\nstruct S { }\n'}), 0),
        ("the identifier only in a comment and a string", tree(**{"Tests/A/Plain.swift":
            '// KeeperTestHarness\n@Suite("KeeperTestHarness", .timeLimit(.minutes(1)))\nstruct S { }\n'}), 0),
        ("a per-test limit in a user's file", tree(**{"Tests/A/Bad.swift":
            'struct S {\n    @Test("t", .timeLimit(.minutes(1)))\n    func t() { _ = FlowHarness.self }\n}\n'}), 1),
        ("the turns' own bound", tree(**{"Tests/B/Bad.swift":
            '@Suite("x", .timeLimit(.minutes(1)))\nstruct S { let b = turnTestHangBound }\n'}), 1),
        ("a bound file without its declaration", {**BOUND_FILES, "Tests/SwiftStateTreeTestSupport/TestGate.swift": "// gone\n"}, 1),
        ("the bound is read from the source (90 s, a 90 s limit)", tree(**{
            "Tests/SwiftStateTreeTestSupport/TestGate.swift": "package let testHangBound: Duration = .seconds(90)\n",
            "Tests/A/Bad.swift": '@Suite("x", .timeLimit(.seconds(90)))\nstruct S { let b = testHangBound }\n'}), 1),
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
