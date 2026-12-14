#!/usr/bin/env python3
"""A ratchet on the tests that drive a keeper without its one test entry point (#1319).

`KeeperTestHarness` is the one way a test builds and drives a keeper (plan
Notes/plans/2026-12-11-keeper-test-entry-point.md §4). This lint counts, per test file and rule,
the raw calls that bypass it:
- keeper-init: `LandKeeper(` or `LandKeeper<…>(`.
- keeper-join: a `.join(` whose first argument label is `playerID:`, `session:` or
  `playerSession:` (the keeper's own; the harness's join takes a string first, P3).
- keeper-leave: a `.leave(` whose first argument label is `playerID:`.
- keeper-tick: a `stepTickOnce(` or `stepTicks(` call (a `func` declaration isn't one).
  `stepTicks(until:)` is public since F1 (#1314) and steps ticks the harness doesn't see.
- adapter-join: an adapter's `.performJoin(` (the join a transport test makes past the
  harness's adapter form, `AdapterTestHarness`).
- adapter-init: `TransportAdapter(` or `TransportAdapter<…>(` (rev 0.3, #1543): an adapter built
  past the adapter form, whose join budget isn't off. Not counted in `AdapterTestHarness.swift`.
- router-init: `LandRouter(` or `LandRouter<…>(` (rev 0.3): a router built past the routed
  form, `RoutedLandHarness`. Not counted in `RoutedLandHarness.swift`.

Tests/**/*.swift is read with `//` comments stripped. A call spread over lines counts on the line
of its name. A hit inside a string literal counts too (the self-test pins that limit).

The counts are compared with scripts/keeper-entry-baseline.txt, one `<count> <rule> <file>` line
per file and rule, sorted by file then rule:
- a file above its line (or with no line): fails. A test drives the keeper through the harness.
- a file below its line: fails until the line is lowered, so a count only goes down.
- a line naming a file that doesn't exist: fails.

A deliberate raw call outside the baseline carries `// keeper-entry: allow <reason>` on the line
the call is counted on; it isn't counted. A marker without a reason fails. A row whose subject is
the join budget marks its raw construction `// keeper-entry: allow join-budget <reason>`; a
`join-budget` marker with nothing after it fails too.

With `--base-baseline <file>` (the base branch's baseline), each file and rule above its line in
the base's table prints `BASELINE RAISED: <rule> <file> a -> b` and a warning, so the change's
description states the reason.

Usage: scripts/lint-keeper-entry.py [--self-test | --write-baseline]
           [--base-baseline <file>] [repo root]
"""
import bisect
import contextlib
import io
import pathlib
import re
import sys
import tempfile

BASELINE = "scripts/keeper-entry-baseline.txt"
RULES = {
    "keeper-init": re.compile(r"\bLandKeeper\s*(?:<[^()]*?>)?\s*\("),
    "keeper-join": re.compile(r"\.join\(\s*(?:playerID|session|playerSession)\s*:"),
    "keeper-leave": re.compile(r"\.leave\(\s*playerID\s*:"),
    "keeper-tick": re.compile(r"(?<!func )\b(?:stepTickOnce|stepTicks)\s*(?:<[^()]*?>)?\s*\("),
    "adapter-join": re.compile(r"\.performJoin\s*\("),
    "adapter-init": re.compile(r"\bTransportAdapter\s*(?:<[^()]*?>)?\s*\("),
    "router-init": re.compile(r"\bLandRouter\s*(?:<[^()]*?>)?\s*\("),
}
# The forms' own files, where their rule's construction is the form's (#1319 §4, rev 0.3).
EXEMPT = {
    "adapter-init": ("Tests/SwiftStateTreeTestSupport/AdapterTestHarness.swift",),
    "router-init": ("Tests/SwiftStateTreeTransportTests/RoutedLandHarness.swift",),
}
HINT = {
    None: "Build and drive the keeper through KeeperTestHarness; a deliberate raw call carries `// keeper-entry: allow <reason>`.",
    "adapter-init": "Build the adapter through AdapterTestHarness, whose join budget is off; a row about the budget marks a raw one `// keeper-entry: allow join-budget <reason>`.",
    "router-init": "Build the router through RoutedLandHarness, whose join budget is off; a row about the budget marks a raw one `// keeper-entry: allow join-budget <reason>`.",
}
MARKER = re.compile(r"//\s*keeper-entry:\s*allow\b(.*)$")


def scan(text: str):
    """The file's hits per rule, and the lines whose allow marker has no reason."""
    lines = text.splitlines()
    allowed, bare = set(), []
    code = []
    for number, line in enumerate(lines, 1):
        marker = MARKER.search(line)
        if marker:
            reason = marker.group(1).strip()
            if reason.startswith("join-budget"):
                reason = reason[len("join-budget"):].strip()
            if reason:
                allowed.add(number)
            else:
                bare.append(number)
        code.append(line.split("//", 1)[0])
    stripped = "\n".join(code)
    starts = [0]
    for line in code:
        starts.append(starts[-1] + len(line) + 1)
    counts = {}
    for rule, pattern in RULES.items():
        found = 0
        for match in pattern.finditer(stripped):
            number = bisect.bisect_right(starts, match.start())
            if number not in allowed:
                found += 1
        if found:
            counts[rule] = found
    return counts, bare


def count(root: pathlib.Path):
    counts, bare = {}, []
    for path in sorted((root / "Tests").rglob("*.swift")):
        name = path.relative_to(root).as_posix()
        found, unexplained = scan(path.read_text(encoding="utf-8"))
        for rule, n in found.items():
            if name in EXEMPT.get(rule, ()):
                continue
            counts[(name, rule)] = n
        bare += [f"{name}:{number}" for number in unexplained]
    return counts, bare


def render(counts: dict) -> str:
    return "".join(f"{n} {rule} {name}\n" for (name, rule), n in sorted(counts.items()))


def parse(text: str):
    """The baseline's table, or None when a line isn't `<count> <rule> <file>`, names an unknown
    rule, or names a file and rule twice."""
    table = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        parts = line.split(None, 2)
        if len(parts) != 3 or not parts[0].isdigit() or parts[1] not in RULES:
            return None
        key = (parts[2].strip(), parts[1])
        if key in table:
            return None
        table[key] = int(parts[0])
    return table


def check(root: pathlib.Path, base_baseline=None) -> int:
    baseline_path = root / BASELINE
    if not baseline_path.is_file():
        print(f"lint-keeper-entry: {BASELINE} is missing; run with --write-baseline", file=sys.stderr)
        return 1
    baseline = parse(baseline_path.read_text(encoding="utf-8"))
    if baseline is None:
        print(f"lint-keeper-entry: {BASELINE} has a line that isn't `<count> <rule> <file>`, names an unknown rule, or names a file and rule twice", file=sys.stderr)
        return 1
    now, bare = count(root)
    failed = 0
    for where in bare:
        failed += 1
        print(f"lint-keeper-entry: {where}: a `keeper-entry: allow` marker without a reason", file=sys.stderr)
    for name in sorted({name for name, _ in baseline}):
        if not (root / name).is_file():
            failed += 1
            print(f"lint-keeper-entry: {BASELINE} names {name}, which doesn't exist; remove its lines", file=sys.stderr)
    for key in sorted(set(now) | set(baseline)):
        name, rule = key
        have, was = now.get(key, 0), baseline.get(key, 0)
        if have > was:
            failed += 1
            print(
                f"lint-keeper-entry: {name}: {have} {rule} call(s), baseline {was}. " + HINT.get(rule, HINT[None]),
                file=sys.stderr,
            )
        elif have < was and (root / name).is_file():
            failed += 1
            print(
                f"lint-keeper-entry: {name}: {have} {rule} call(s), baseline {was}. "
                f"Lower its line in {BASELINE} (--write-baseline), so the count only goes down.",
                file=sys.stderr,
            )
    if failed:
        return 1
    if base_baseline is not None:
        base = parse(base_baseline.read_text(encoding="utf-8")) if base_baseline.is_file() else None
        # An empty base (the base branch has no baseline yet) is no base to compare with.
        for key in sorted(now) if base else []:
            if now[key] > base.get(key, 0):
                name, rule = key
                print(f"BASELINE RAISED: {rule} {name} {base.get(key, 0)} -> {now[key]}")
                print(
                    f"::warning file={BASELINE}::the keeper-entry baseline of {rule} in {name} rose from "
                    f"{base.get(key, 0)} to {now[key]}; the change's description states the reason"
                )
    print(f"lint-keeper-entry: {sum(now.values())} raw calls in {len({n for n, _ in now})} files, at the baseline")
    return 0


def self_test() -> int:
    t = "Tests/T/A.swift"
    cases = [
        ("at the baseline", {t: ["let k = LandKeeper(definition: d)", "try await k.join(playerID: p, clientID: c, sessionID: s)"]},
         f"1 keeper-init {t}\n1 keeper-join {t}\n", None, 0, None),
        ("a generic init counts", {t: ["let k = LandKeeper<State>(definition: d)"]}, f"1 keeper-init {t}\n", None, 0, None),
        ("LandKeeperTransport and LandKeeper.self don't count", {t: ["let x: LandKeeperTransport? = nil", "f(LandKeeper<S>.self)"]}, "", None, 0, None),
        ("each join label counts", {t: ["k.join(playerID: p)", "k.join(session: s)", "k.join(playerSession: x)"]}, f"3 keeper-join {t}\n", None, 0, None),
        ("the harness's string join and other labels don't count", {t: ['land.join("p1", client: "a")', "x.join(features: f)", "a.join(separator: \",\")"]}, "", None, 0, None),
        ("a join over two lines counts", {t: ["try await keeper.join(", "    playerID: p, clientID: c, sessionID: s)"]}, f"1 keeper-join {t}\n", None, 0, None),
        ("a leave by playerID counts, the harness's doesn't", {t: ["await k.leave(playerID: p, clientID: c)", 'await land.leave("p1", client: "a")']}, f"1 keeper-leave {t}\n", None, 0, None),
        ("a tick step counts, its declaration doesn't", {t: ["await keeper.stepTickOnce()", "func stepTickOnce() async {}"]}, f"1 keeper-tick {t}\n", None, 0, None),
        ("stepTicks counts, its declaration doesn't", {t: ["try await keeper.stepTicks(until: { $0 })", "func stepTicks<T>(until: T) {}"]}, f"1 keeper-tick {t}\n", None, 0, None),
        ("an adapter's performJoin counts", {t: ["try await adapter.performJoin(", "    playerSession: s, clientID: c, sessionID: i, authInfo: nil)"]}, f"1 adapter-join {t}\n", None, 0, None),
        ("an adapter built past the form counts, its type and a benchmark handle don't", {t: ["let a = TransportAdapter(keeper: k, transport: t, landID: l)", "let b: TransportAdapter? = nil", "let h = TransportAdapterBenchmarkHandle(a)", "f(TransportAdapter.self)"]}, f"1 adapter-init {t}\n", None, 0, None),
        ("a router built past the form counts, generic too", {t: ["let r = LandRouter<S>(landManager: m, landTypeRegistry: g, transport: t)", "let q = LandRouter(landManager: m)", "let x: LandRouter<S>? = nil"]}, f"2 router-init {t}\n", None, 0, None),
        ("the forms' own files don't count their rule", {"Tests/SwiftStateTreeTestSupport/AdapterTestHarness.swift": ["let a = TransportAdapter(keeper: k)"], "Tests/SwiftStateTreeTransportTests/RoutedLandHarness.swift": ["let r = LandRouter<S>(landManager: m)", "let a = TransportAdapter(keeper: k)"]}, "1 adapter-init Tests/SwiftStateTreeTransportTests/RoutedLandHarness.swift\n", None, 0, None),
        ("a join-budget marker with a reason isn't counted", {t: ["let r = LandRouter<S>(landManager: m) // keeper-entry: allow join-budget the row times its own join out"]}, "", None, 0, None),
        ("a join-budget marker without a reason fails", {t: ["let r = LandRouter<S>(landManager: m) // keeper-entry: allow join-budget"]}, "", None, 1, None),
        ("a comment doesn't count", {t: ["// k.join(playerID: p)", "x() // LandKeeper(definition: d)"]}, "", None, 0, None),
        ("a string literal counts (the lint's limit)", {t: ['let s = "k.join(playerID: p)"']}, f"1 keeper-join {t}\n", None, 0, None),
        ("an allow marker with a reason isn't counted", {t: ["let k = LandKeeper(definition: d) // keeper-entry: allow the loop's own cadence"]}, "", None, 0, None),
        ("an allow marker without a reason fails", {t: ["let k = LandKeeper(definition: d) // keeper-entry: allow"]}, "", None, 1, None),
        ("one above", {t: ["k.join(playerID: p)", "k.join(playerID: q)"]}, f"1 keeper-join {t}\n", None, 1, None),
        ("one below", {t: ["k.join(playerID: p)"]}, f"2 keeper-join {t}\n", None, 1, None),
        ("a new file with a raw call", {t: ["k.join(playerID: p)"], "Tests/T/B.swift": ["k.leave(playerID: p)"]}, f"1 keeper-join {t}\n", None, 1, None),
        ("a rule moved within a file fails", {t: ["k.leave(playerID: p)"]}, f"1 keeper-join {t}\n", None, 1, None),
        ("a line naming a missing file", {t: ["k.join(playerID: p)"]}, f"1 keeper-join {t}\n1 keeper-join Tests/T/Gone.swift\n", None, 1, None),
        ("Sources/ isn't read", {"Sources/M/A.swift": ["let k = LandKeeper(definition: d)"]}, "", None, 0, None),
        ("no baseline file", {t: ["k.join(playerID: p)"]}, None, None, 1, None),
        ("a baseline line with an unknown rule", {t: []}, f"1 keeper-run {t}\n", None, 1, None),
        ("a file and rule named twice", {t: ["k.join(playerID: p)"]}, f"1 keeper-join {t}\n1 keeper-join {t}\n", None, 1, None),
        ("a raise over the base's baseline warns", {t: ["k.join(playerID: p)", "k.join(playerID: q)"]}, f"2 keeper-join {t}\n", f"1 keeper-join {t}\n", 0, f"BASELINE RAISED: keeper-join {t} 1 -> 2"),
        ("an empty base baseline is no base", {t: ["k.join(playerID: p)"]}, f"1 keeper-join {t}\n", "", 0, False),
        ("no raise, no warning", {t: ["k.join(playerID: p)"]}, f"1 keeper-join {t}\n", f"1 keeper-join {t}\n", 0, False),
    ]
    failed = 0
    for name, files, baseline, base, expected, raised in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "scripts").mkdir()
            (root / "Tests").mkdir()
            for file, lines in files.items():
                (root / file).parent.mkdir(parents=True, exist_ok=True)
                (root / file).write_text("\n".join(lines) + "\n", encoding="utf-8")
            if baseline is not None:
                (root / BASELINE).write_text(baseline, encoding="utf-8")
            base_path = None
            if base is not None:
                base_path = root / "base.txt"
                base_path.write_text(base, encoding="utf-8")
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                got = check(root, base_path)
            warned = "BASELINE RAISED" in out.getvalue()
            ok = got == expected
            if isinstance(raised, str):
                ok = ok and raised in out.getvalue()
            elif raised is not None:
                ok = ok and warned == raised
            if not ok:
                failed += 1
                print(f"self-test FAILED: {name}: exit {got}, expected {expected}\n{out.getvalue()}{err.getvalue()}", file=sys.stderr)
    # --write-baseline writes what check then accepts.
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        (root / "scripts").mkdir()
        (root / "Tests/T").mkdir(parents=True)
        (root / t).write_text("let k = LandKeeper(definition: d)\nk.join(playerID: p)\n", encoding="utf-8")
        (root / BASELINE).write_text(render(count(root)[0]), encoding="utf-8")
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            if check(root) != 0:
                failed += 1
                print("self-test FAILED: a written baseline isn't accepted", file=sys.stderr)
    if failed:
        return 1
    print(f"lint-keeper-entry self-test: {len(cases) + 1} cases passed")
    return 0


def main(argv) -> int:
    args = list(argv)
    if "--self-test" in args:
        return self_test()
    base_baseline = None
    if "--base-baseline" in args:
        at = args.index("--base-baseline")
        base_baseline = pathlib.Path(args[at + 1])
        del args[at:at + 2]
    write = "--write-baseline" in args
    args = [a for a in args if a != "--write-baseline"]
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    if write:
        counts, bare = count(root)
        (root / BASELINE).write_text(render(counts), encoding="utf-8")
        print(f"lint-keeper-entry: wrote {BASELINE}: {sum(counts.values())} raw keeper calls in {len({n for n, _ in counts})} files")
        for where in bare:
            print(f"lint-keeper-entry: {where}: a `keeper-entry: allow` marker without a reason", file=sys.stderr)
        return 1 if bare else 0
    return check(root, base_baseline)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
