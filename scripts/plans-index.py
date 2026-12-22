#!/usr/bin/env python3
"""Lists the plans in Notes/plans/ by status. Nothing is committed (#1772).

A plan's status is the `Status:` line above its first `## ` heading, when its value starts with
one of the four words of Notes/plans/README.md: done, partial, superseded, open. Older plans
without such a line take the status of their row in that README's tables; a plan's own line wins,
and the list says when the two differ.

Usage: scripts/plans-index.py [status] | --self-test
"""
import io
import pathlib
import re
import signal
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
PLANS = ROOT / "Notes" / "plans"
STATUSES = ("open", "partial", "superseded", "done")
NO_STATUS = "none"
STATUS_LINE = re.compile(r"^\s*(?:>\s*)?(?:[-*+]\s+)?(?:\*\*|__)?Status(?:\*\*|__)?\s*:\s*(?:\*\*|__)?\s*(?P<value>.*)$")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
FIRST_WORD = re.compile(r"[A-Za-z]+(?![\w-])")
ROW_LINK = re.compile(r"\]\(\s*<?([^)>#\s]+)")


def status_line(text):
    """(index in text.splitlines(), match) of the plan's own `Status:` line, or (None, None)."""
    fence = None
    for index, line in enumerate(text.splitlines()):
        m = FENCE.match(line)
        if m:
            if fence is None:
                fence = m.group(1)
            elif m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not m.group(2).strip():
                fence = None
            continue
        if fence is not None:
            continue
        if line.startswith("## "):
            break
        found = STATUS_LINE.match(line)
        if found:
            return index, found
    return None, None


def own_status(text):
    """The status word of the plan's own `Status:` line, or None (no line, or another value)."""
    found = status_line(text)[1]
    if not found:
        return None
    word = FIRST_WORD.match(found.group("value"))
    value = word.group(0).lower() if word else ""
    return value if value in STATUSES else None


def table_statuses(readme):
    """file name -> the status word of its row, from every table with Plan and Status columns."""
    found, columns = {}, None
    for line in readme.splitlines():
        if not line.startswith("|"):
            columns = None
            continue
        cells = [cell.strip() for cell in re.split(r"(?<!\\)\|", line)[1:-1]]
        lowered = [cell.lower() for cell in cells]
        if "plan" in lowered and "status" in lowered:
            columns = (lowered.index("plan"), lowered.index("status"))
        elif columns and max(columns) < len(cells):
            link = ROW_LINK.search(cells[columns[0]])
            word = re.match(r"[*_ ]*([A-Za-z]+)", cells[columns[1]])
            if link and word:
                found[link.group(1).removeprefix("./")] = word.group(1).lower()
    return found


def title_of(text, name):
    for line in text.splitlines():
        if line.startswith("# "):
            return line[2:].strip()
    return name


def plans(directory):
    """(status, file name, title, note) for every plan."""
    readme = directory / "README.md"  # ci-prose: workflow plan-index.yml
    table = table_statuses(readme.read_text(encoding="utf-8"))
    out = []
    for path in directory.glob("*.md"):  # ci-prose: workflow plan-index.yml
        if path.name == "README.md" or path.name.endswith(".zh-TW.md"):  # ci-prose: workflow plan-index.yml
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        own, listed = own_status(text), table.get(path.name)
        status = own or listed or NO_STATUS
        note = f"the table says {listed}" if own and listed and own != listed else ""
        out.append((status, path.name, title_of(text, path.name), note))
    return out


def run(argv, directory=PLANS, out=sys.stdout):
    if len(argv) > 1 or (argv and argv[0].startswith("-")):
        print("usage: scripts/plans-index.py [status] | --self-test", file=out)
        return 2
    found = plans(directory)
    present = {status for status, *_ in found}
    order = [s for s in STATUSES if s in present] + sorted(present - set(STATUSES) - {NO_STATUS})
    order += [NO_STATUS] if NO_STATUS in present else []
    if argv:
        wanted = argv[0].lower()
        known = list(STATUSES) + sorted(present - set(STATUSES))
        if wanted not in known:
            print(f"unknown status: {argv[0]}; known: {', '.join(known)}", file=out)
            return 2
        order = [wanted]
    for status in order:
        rows = sorted((name, title, note) for s, name, title, note in found if s == status)
        print(f"{status} ({len(rows)})", file=out)
        for name, title, note in reversed(rows):
            suffix = f"  ({note})" if note else ""
            print(f"  Notes/plans/{name}  {title}{suffix}", file=out)
    return 0


def self_test():
    failures = []

    def expect(condition, message):
        print(("ok   " if condition else "FAIL ") + message)
        if not condition:
            failures.append(message)

    # ci-prose: fixtures begin
    readme = ("# Plans\n\n| Date | Plan | Status | Evidence |\n|---|---|---|---|\n"
              "| d | [A](2026-01-01-a.md) | open | x |\n| d | [B \\| b](./2026-01-02-b.md) | **done** | x |\n"
              "| d | [C](2026-01-03-c.md) | partial | x |\n| d | [E](2026-01-05-e.md) | deferred | x |\n")
    files = {
        "README.md": readme,
        "2026-01-01-a.md": "# A\n\nStatus: done (#1).\n",
        "2026-01-02-b.md": "# B\n\n## Later\n\nStatus: open\n",
        "2026-01-03-c.md": "# C\n\nStatus: plan, revision 2\n",
        "2026-01-04-d.md": "# D\n\n**Status:** open \u00b7 revision 1\n",
        "2026-01-04-d.zh-TW.md": "# D\n\nStatus: open\n",
        "2026-01-05-e.md": "# E\n",
        "2026-01-06-f.md": "# F\n\n```\nStatus: open\n```\nStatus: open-ended\n",
    }
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        for name, text in files.items():
            (directory / name).write_text(text, encoding="utf-8")
        got = {name: (status, note) for status, name, _, note in plans(directory)}
        expect(got.get("2026-01-01-a.md") == ("done", "the table says open"), "1 a plan's own line wins over its row, and the list says so")
        expect(got.get("2026-01-02-b.md") == ("done", ""), "2 a Status line below the first ## heading isn't the plan's")
        expect(got.get("2026-01-03-c.md") == ("partial", ""), "3 another value on the line leaves the row's status")
        expect(got.get("2026-01-04-d.md") == ("open", ""), "4 a plan with no row takes its own line")
        expect(got.get("2026-01-05-e.md") == ("deferred", ""), "5 a row's other value is listed as itself")
        expect(got.get("2026-01-06-f.md") == ("none", ""), "6 a fenced line and open-ended are no status")
        expect("2026-01-04-d.zh-TW.md" not in got and "README.md" not in got, "7 README.md and .zh-TW.md aren't plans")
        out = io.StringIO()
        run(["done"], directory, out)
        expect(out.getvalue().splitlines() == ["done (2)", "  Notes/plans/2026-01-02-b.md  B",
                                              "  Notes/plans/2026-01-01-a.md  A  (the table says open)"],
               "8 one status lists only it, newest first")
        out = io.StringIO()
        code = run(["bogus"], directory, out)
        expect(code == 2 and out.getvalue() == "unknown status: bogus; known: open, partial, superseded, done, deferred, none\n",
               "9 an unknown status exits 2 and lists the known ones")
    # ci-prose: fixtures end
    print("plans-index self-test: " + (f"{len(failures)} failed" if failures else "all passed"))
    return 1 if failures else 0


if __name__ == "__main__":
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # `| head` ends the list quietly
    args = sys.argv[1:]
    sys.exit(self_test() if args == ["--self-test"] else run(args))
