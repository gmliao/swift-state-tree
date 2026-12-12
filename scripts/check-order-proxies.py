#!/usr/bin/env python3
"""Tests that order a release on a proxy instead of the event they assert (#1399).

Two shapes, each counted per test file against scripts/order-proxies-baseline.txt:

  frozen-settle  `settle(…) == .frozen` with no wait in the 6 lines before it, then within 6
                 lines a release (`.open()`, `.advance(`, `debugResume(`), then within 6 lines a
                 router, adapter, transport, connection or frames read. A frozen land's settle
                 answers at once: it orders nothing that was started before it, so the release can
                 overtake work the row then reads (#1399 H1, the frozen row of
                 LandRouterJoinTimeoutTests).
  count-poll     `pollUntil { …ForTesting … == n }`, then within 3 lines a negative expect
                 (`.isEmpty`, or `!…closed`) with no wait between them. A count is taken where the
                 counted work starts, so the negative read can pass before the work acts (#1399 M,
                 LandRouterJoinTimeoutTests' budget-check rows).

A wait is a line with `waitFor`, `waitUntil`, `awaitPending` or `Arrivals`; a hold's registration
line (`installHolds(`, `.on(`) never is, though it names its gate's `arrive()`.

Limit: the rules are necessary, not sufficient. Any wait in the window passes the row, even one
that orders something other than what the row reads; a review still asks which event each read
needs.
Tests/ and Examples/ Swift files are read with `//` comments and one-line string literals
stripped; a block comment is read as code. A row ordered by an event the lint can't see carries
`// order: <event>` on the settle's or the poll's line; it isn't counted. A marker without an
event fails.

The baseline has one `<count> <rule> <file>  # <reason>` line per file and rule: a file above
its line, or below it (lower the line), fails; so does a line for a file that doesn't exist.

Usage: scripts/check-order-proxies.py [--self-test] [repo root]
"""

import io
import pathlib
import re
import sys
import tempfile

BASELINE = "scripts/order-proxies-baseline.txt"
STRING = re.compile(r'"(?:\\.|[^"\\])*"')
MARKER = re.compile(r"//\s*order:(.*)$")
WAIT = re.compile(r"waitFor|waitUntil|awaitPending|Arrivals")
# A hold's registration names its gate's `arrive()` (`installHolds(… { await gate.arrive() })`,
# `.on(…)`): installing a gate waits for nothing (Review on #1405).
REGISTRATION = re.compile(r"installHolds\(|\.on\(")
FROZEN = re.compile(r"settle\(.*==\s*\.frozen")
RELEASE = re.compile(r"\.open\(\)|\.advance\(|debugResume\(")
READ = re.compile(r"\b(router|adapter|transport|connection|frames)\b")
POLL = re.compile(r"pollUntil\s*\{.*ForTesting\b.*==")
NEGATIVE = re.compile(r"#expect\(.*(\.isEmpty\b|!\s*\(?\s*(await\s+)?[\w.]*\bclosed\b)")
NOT_EMPTY = re.compile(r"!\s*\(?\s*(await\s+)?[\w.]*\.isEmpty")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def is_wait(line: str) -> bool:
    return bool(WAIT.search(line)) and not REGISTRATION.search(line)


def scan(text: str):
    """The file's hits per rule (line numbers), and the lines whose marker names no event."""
    lines = text.splitlines()
    code = [code_of(line) for line in lines]
    marked = {i for i, line in enumerate(lines) if MARKER.search(line)}
    bare = [i + 1 for i in marked if not MARKER.search(lines[i]).group(1).strip()]
    hits = {"frozen-settle": [], "count-poll": []}
    for i, line in enumerate(code):
        if i in marked:
            continue
        if FROZEN.search(line) and not any(is_wait(x) for x in code[max(0, i - 6):i]):
            for j in range(i + 1, min(len(code), i + 7)):
                if RELEASE.search(code[j]):
                    if any(READ.search(x) for x in code[j + 1:j + 7]):
                        hits["frozen-settle"].append(i + 1)
                    break
        if POLL.search(line):
            for j in range(i + 1, min(len(code), i + 4)):
                if is_wait(code[j]):
                    break
                if NEGATIVE.search(code[j]) and not NOT_EMPTY.search(code[j]):
                    hits["count-poll"].append(i + 1)
                    break
    return hits, bare


def count(root: pathlib.Path):
    counts, where, bare = {}, {}, []
    for top in ("Tests", "Examples"):
        base = root / top
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.swift")):
            name = path.relative_to(root).as_posix()
            hits, unnamed = scan(path.read_text(encoding="utf-8"))
            bare += [f"{name}:{n}" for n in unnamed]
            for rule, lines in hits.items():
                if lines:
                    counts[(rule, name)] = len(lines)
                    where[(rule, name)] = lines
    return counts, where, bare


def read_baseline(root: pathlib.Path):
    table = {}
    path = root / BASELINE
    if not path.exists():
        return table
    for line in path.read_text(encoding="utf-8").splitlines():
        body = line.split("#", 1)[0].strip()
        if not body:
            continue
        number, rule, name = body.split(None, 2)
        table[(rule, name)] = int(number)
    return table


def check(root: pathlib.Path, out) -> int:
    counts, where, bare = count(root)
    table = read_baseline(root)
    failures = 0
    for spot in bare:
        print(f"{spot}: an `// order:` marker names no event", file=out)
        failures += 1
    for key in sorted(set(counts) | set(table)):
        rule, name = key
        got, allowed = counts.get(key, 0), table.get(key, 0)
        if key in table and not (root / name).exists():
            print(f"{BASELINE}: {name} doesn't exist", file=out)
            failures += 1
        elif got > allowed:
            lines = ", ".join(str(n) for n in where.get(key, []))
            print(f"{name}:{lines}: {rule}: {got} hit(s), baseline {allowed}; wait for the event the row asserts, or mark the line `// order: <event>`", file=out)
            failures += 1
        elif got < allowed:
            print(f"{BASELINE}: {rule} {name} is {got}, below its line {allowed}: lower the line", file=out)
            failures += 1
    if failures:
        print(f"check-order-proxies: {failures} failure(s)", file=out)
        return 1
    print(f"check-order-proxies: {sum(counts.values())} hit(s), {sum(table.values())} in the baseline", file=out)
    return 0


# The self-test's rows are the shapes #1401 fixed in LandRouterJoinTimeoutTests, abridged.
FROZEN_ROW = """
        let join = try h.startJoin(session, player: "p1")
        // The frozen land holds its intakes, so the join waits there: the core rests frozen.
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen)
        #expect(await timer.waitForArrivals(1))
        timer.open()
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen)
        #expect(await connection.frames.isEmpty, "the client was answered while the land was frozen")
"""
FROZEN_ROW_FIXED = """
        let join = try h.startJoin(session, player: "p1")
        #expect(await admission.waitForArrivals(1))
        admission.open()
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen)
        #expect(await timer.waitForArrivals(1))
        timer.open()
        #expect(await connection.frames.isEmpty)
"""
POLL_ROW = """
        timer.open()
        #expect(await pollUntil { await h.router.joinBudgetChecksForTesting == 1 })
        #expect(await connection.frames.isEmpty, "the client was answered before the tick")
"""
POLL_ROW_WAITED = """
        #expect(await pollUntil { await h.router.joinBudgetChecksForTesting == 1 })
        await h.transport.awaitPendingClose(for: session, adapter: h.adapter) { _ = await connection.waitUntilClosed() }
        #expect(!(await connection.closed))
"""


def self_test() -> int:
    def tree(body):
        return {"Tests/T/Rows.swift": "func row() async {" + body + "}\n"}
    cases = [
        ("the frozen row's old shape", tree(FROZEN_ROW), "", 1),
        ("the old shape with its gate's registration just above (Review on #1405)", tree(FROZEN_ROW.replace(
            "        let join", "        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }.hook)\n        let join", 1)), "", 1),
        ("a registration on its own `.on(` line", tree(FROZEN_ROW.replace(
            "        let join", "            .on(.beforeAdmit, arrival: 1) { await admission.arrive() }\n        let join", 1)), "", 1),
        ("the frozen row's fixed shape", tree(FROZEN_ROW_FIXED), "", 0),
        ("the old shape, baselined", tree(FROZEN_ROW), "1 frozen-settle Tests/T/Rows.swift  # reason\n", 0),
        ("a baseline above the count", tree(FROZEN_ROW_FIXED), "1 frozen-settle Tests/T/Rows.swift  # reason\n", 1),
        ("a baseline line for a missing file", {}, "1 frozen-settle Tests/T/Gone.swift  # reason\n", 1),
        ("the old shape, marked", tree(FROZEN_ROW.replace("== .frozen)\n", "== .frozen) // order: the join's tick wait\n", 1)), "", 0),
        ("a marker without an event", tree(FROZEN_ROW.replace("== .frozen)\n", "== .frozen) // order:\n", 1)), "", 1),
        ("a settled settle isn't the shape", tree(FROZEN_ROW.replace(".frozen", ".settled")), "", 0),
        ("a release with no read after it", tree(FROZEN_ROW.replace("connection.frames.isEmpty", "players == []")), "", 0),
        ("a count poll, then a negative read", tree(POLL_ROW), "", 1),
        ("a count poll, a wait, then a negative read", tree(POLL_ROW_WAITED), "", 0),
        ("a count poll, then a positive read", tree(POLL_ROW.replace("connection.frames.isEmpty", "!connection.frames.isEmpty")), "", 0),
        ("a count poll, then a negative closed read", tree(POLL_ROW.replace("await connection.frames.isEmpty", "!(await connection.closed)")), "", 1),
        ("the shape in a comment or a string isn't code", tree('\n// #expect(await pollUntil { x.aForTesting == 1 })\nlet s = "pollUntil { aForTesting == 1 }"\n#expect(frames.isEmpty)\n'), "", 0),
    ]
    for name, files, baseline, expected in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for relative, text in files.items():
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                (root / relative).write_text(text, encoding="utf-8")
            (root / "scripts").mkdir()
            (root / BASELINE).write_text(baseline, encoding="utf-8")
            out = io.StringIO()
            got = check(root, out)
            if got != expected:
                print(f"self-test FAILED: {name}: exit {got}, expected {expected}\n{out.getvalue()}", file=sys.stderr)
                return 1
    print(f"check-order-proxies self-test: {len(cases)} cases passed")
    return 0


def main(args) -> int:
    if "--self-test" in args:
        return self_test()
    rest = [a for a in args if not a.startswith("--")]
    root = pathlib.Path(rest[0]) if rest else pathlib.Path(__file__).resolve().parent.parent
    return check(root, sys.stdout)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
