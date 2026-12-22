#!/usr/bin/env python3
"""Lists the lessons in Notes/solutions/ from each entry's front matter. Nothing is committed:
a generated table that every lesson adds a row to conflicts between pull requests (#1772).

Usage:
  scripts/solutions-index.py             list every entry, newest first
  scripts/solutions-index.py <word> ...  list the entries with every word in the title or a tag;
                                         exit 1 and say how to search the text when none has
  scripts/solutions-index.py --check     exit 1 when an entry is malformed
  scripts/solutions-index.py --self-test run the fixture tests (a temporary directory)

An entry is Notes/solutions/YYYY-MM-DD-<slug>.md. The list reads three front matter fields:
  title: "<index text>"   one line, double-quoted; escape \\" and \\\\; no "|"
  date: YYYY-MM-DD        equal to the filename's date prefix
  tags:                   a block list of "  - <tag>" lines (may be empty)
Everything else in the front matter is ignored. Standard library only.
"""
import datetime
import io
import pathlib
import re
import shlex
import shutil
import signal
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOLUTIONS = ROOT / "Notes" / "solutions"
TABLE_MARKER = "solutions-index:begin"
FILENAME = re.compile(r"^(\d{4}-\d{2}-\d{2})-[A-Za-z0-9][A-Za-z0-9._-]*\.md$")
KEY_LINE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*):(.*)$")
QUOTED_TITLE = re.compile(r'^"((?:[^"\\]|\\["\\])*)"$')
TAG_LINE = re.compile(r"^  - (\S.*)$")

class Entry:
    def __init__(self, name, date, title, tags):
        self.name, self.date, self.title, self.tags = name, date, title, tags


def front_matter_lines(text):
    lines = text.split("\n")
    if lines[0] != "---" or "---" not in lines[1:]:
        return None
    return lines[1:lines.index("---", 1)]


def fields(block):
    """The title, date and tags fields of a front matter block: key -> (value, indented lines)."""
    found = {}
    key = None
    for line in block:
        if not line.startswith(" "):
            match = KEY_LINE.match(line)
            key = match.group(1) if match else None
            if key in ("title", "date", "tags"):
                found[key] = (match.group(2).strip(), [])
        elif key in found:
            found[key][1].append(line)
    return found


def parse_entry(path):
    """The entry in `path` and its errors (each a message; the file name is added by the caller)."""
    name = path.name
    match = FILENAME.match(name)
    if not match:
        return None, ["the name is not YYYY-MM-DD-<slug>.md"]  # ci-prose: workflow plan-index.yml
    block = front_matter_lines(path.read_text(encoding="utf-8"))
    if block is None:
        return None, ["no front matter (the file must start with a --- line and have a closing ---)"]
    found = fields(block)
    errors = []

    title = None
    if "title" not in found:
        errors.append("missing title")
    else:
        quoted = QUOTED_TITLE.match(found["title"][0])
        if not quoted:
            errors.append('title must be one double-quoted line (escape " and \\ the YAML way)')
        else:
            title = re.sub(r'\\(["\\])', r"\1", quoted.group(1))
            if not title.strip():
                errors.append("empty title")
                title = None
            elif "|" in title:
                errors.append("title contains |")

    date = None
    if "date" not in found:
        errors.append("missing date")
    else:
        raw = found["date"][0]
        quoted = re.match(r"""^(["'])(.*)\1$""", raw)
        raw = quoted.group(2) if quoted else raw
        try:
            if not re.match(r"^\d{4}-\d{2}-\d{2}$", raw):
                raise ValueError(raw)
            datetime.date.fromisoformat(raw)
            date = raw
        except ValueError:
            errors.append(f"malformed date {raw!r} (YYYY-MM-DD)")
        if date is not None and date != match.group(1):
            errors.append(f"date {date} does not match the filename's {match.group(1)}")

    tags = []
    if "tags" in found:
        value, items = found["tags"]
        if value:
            errors.append("tags must be a block list of '  - <tag>' lines")
        for item in items:
            tag = TAG_LINE.match(item)
            text = tag.group(1).strip() if tag else None
            if text is None or text[0] in "\"'[{#" or "|" in text:
                errors.append(f"malformed tags line {item!r}")
            else:
                tags.append(text)

    if errors:
        return None, errors
    return Entry(name, date, title, tags), []


def load_entries(solutions):
    entries, errors = [], []
    for path in sorted(solutions.iterdir()):
        if path.name == "README.md" or path.is_dir():  # ci-prose: workflow plan-index.yml
            continue
        entry, problems = parse_entry(path)
        errors += [f"{path.name}: {problem}" for problem in problems]
        if entry:
            entries.append(entry)
    entries.sort(key=lambda entry: (entry.date, entry.name))
    return entries, errors


def matches(entry, words):
    """Whether every search word is in the entry's title or in one of its tags, ignoring case."""
    texts = [text.casefold() for text in [entry.title, *entry.tags]]
    return all(any(word.casefold() in text for text in texts) for word in words)


def line(entry):
    tags = f"  [{', '.join(entry.tags)}]" if entry.tags else ""
    return f"{entry.date}  {entry.title}  Notes/solutions/{entry.name}{tags}"


def run(argv, solutions=SOLUTIONS, out=sys.stdout):
    if argv != ["--check"] and any(arg.startswith("-") for arg in argv):
        print("usage: scripts/solutions-index.py [word ... | --check | --self-test]", file=out)
        return 2
    entries, errors = load_entries(solutions)
    readme_path = solutions / "README.md"  # ci-prose: workflow plan-index.yml
    if TABLE_MARKER in readme_path.read_text(encoding="utf-8"):
        errors.append("README.md: holds the old generated table: remove it (the list is printed, not committed)")
    if errors:
        for error in errors:
            print(error, file=out)
        return 1
    if argv == ["--check"]:
        return 0
    words = [word for arg in argv for word in arg.split()]
    found = [entry for entry in reversed(entries) if matches(entry, words)]
    for entry in found:
        print(line(entry), file=out)
    if words and not found:
        print(f"no entry has in its title or tags: {' '.join(words)}", file=out)
        print("search the entries' full text:", file=out)
        for word in words:
            print(f"  grep -ril {shlex.quote(word)} Notes/solutions/", file=out)
        return 1
    return 0


# --- self-test ---


def entry_text(title, date, tags, module="M"):
    tag_lines = "".join(f"  - {tag}\n" for tag in tags)
    return f'---\ntitle: "{title}"\nmodule: {module}\ndate: {date}\ntags:\n{tag_lines}---\n\n# Body\n'


TEMP_DIRECTORIES = []
README = "# Solutions\n\nprose\n"


def fixture(entries, readme=README):
    directory = pathlib.Path(tempfile.mkdtemp(prefix="solutions-index-test-"))
    TEMP_DIRECTORIES.append(directory)
    for name, text in entries.items():
        (directory / name).write_text(text, encoding="utf-8")
    (directory / "README.md").write_text(readme, encoding="utf-8", newline="")  # ci-prose: not read
    return directory


def call(argv, directory):
    out = io.StringIO()
    code = run(argv, directory, out)
    return code, out.getvalue()


def self_test():
    failures = []

    def expect(condition, message):
        print(("ok   " if condition else "FAIL ") + message)
        if not condition:
            failures.append(message)

    # ci-prose: fixtures begin
    good = {
        "2026-11-05-b-second.md": entry_text("Alpha", "2026-11-05", ["x", "y z"]),
        "2026-11-05-a-first.md": entry_text("Zebra", "2026-11-05", ["One"]),
        "2026-11-04-z-earlier.md": entry_text("Mid", "2026-11-04", []),
    }
    alpha = "2026-11-05  Alpha  Notes/solutions/2026-11-05-b-second.md  [x, y z]"
    zebra = "2026-11-05  Zebra  Notes/solutions/2026-11-05-a-first.md  [One]"
    mid = "2026-11-04  Mid  Notes/solutions/2026-11-04-z-earlier.md"

    directory = fixture(good)
    code, output = call([], directory)
    expect(code == 0 and output.splitlines() == [alpha, zebra, mid], "1 the list is newest first (date, then file name)")
    expect(call(["--check"], directory) == (0, ""), "2 --check passes, printing nothing")
    expect(call(["zeb"], directory)[1].splitlines() == [zebra], "3 a search word matches a title, ignoring case")
    expect(call(["ONE"], directory)[1].splitlines() == [zebra], "4 a search word matches a tag, ignoring case")
    code, output = call(["second"], directory)
    expect(
        code == 1 and output.splitlines() == ["no entry has in its title or tags: second", "search the entries' full text:",
                                             "  grep -ril second Notes/solutions/"],
        "5 no match (a file name doesn't count) exits 1 and prints the full-text search",
    )
    expect(call(["alp", "y"], directory) == (0, alpha + "\n"), "10 several words must all match, in the title or the tags")
    expect(call(["alp y"], directory) == (0, alpha + "\n"), "11 words in one quoted argument count separately")
    code, output = call(["alpha", "zebra"], directory)
    expect(code == 1 and output.splitlines()[2:] == ["  grep -ril alpha Notes/solutions/", "  grep -ril zebra Notes/solutions/"],
           "12 words that only different entries have match nothing")
    expect((directory / "README.md").read_text(encoding="utf-8") == README, "6 nothing is written")

    bad = {
        "no front matter": ("2026-11-07-bad.md", "# No front matter\n"),
        "unclosed front matter": ("2026-11-07-bad.md", '---\ntitle: "T"\ndate: 2026-11-07\n'),
        "no title": ("2026-11-07-bad.md", "---\ndate: 2026-11-07\ntags:\n---\n"),
        "no date": ("2026-11-07-bad.md", '---\ntitle: "T"\ntags:\n---\n'),
        "date differs from the filename": ("2026-11-07-bad.md", entry_text("T", "2026-11-08", [])),
        "malformed date": ("2026-11-07-bad.md", entry_text("T", "2026-13-45", [])),
        "| in a title": ("2026-11-07-bad.md", entry_text("a | b", "2026-11-07", [])),
        "unquoted title": ("2026-11-07-bad.md", "---\ntitle: T\ndate: 2026-11-07\ntags:\n---\n"),
        "inline tags": ("2026-11-07-bad.md", '---\ntitle: "T"\ndate: 2026-11-07\ntags: [a, b]\n---\n'),
        "a bad filename": ("notes.md", entry_text("T", "2026-11-07", [])),
    }
    for label, (name, text) in bad.items():
        directory = fixture(good)
        (directory / name).write_text(text, encoding="utf-8")
        results = [call(["--check"], directory), call([], directory)]
        expect(
            all(code == 1 and output.startswith(f"{name}: ") for code, output in results),
            f"7 {label}: --check and the list exit 1 with '{name}: <message>'",
        )

    directory = fixture(good, README + "<!-- solutions-index:begin (generated) -->\n| Date | Entry | Tags |\n")
    code, output = call(["--check"], directory)
    expect(code == 1 and output.startswith("README.md: "), "8 a committed table in README.md fails --check")

    directory = fixture({"2026-11-08-q.md": entry_text('A \\"quoted\\" and \\\\ b', "2026-11-08", [])})
    expect('A "quoted" and \\ b' in call([], directory)[1], "9 a title's \\\" and \\\\ escapes are read")
    # ci-prose: fixtures end

    for directory in TEMP_DIRECTORIES:
        shutil.rmtree(directory, ignore_errors=True)
    if failures:
        print(f"solutions-index self-test: {len(failures)} failed")
        return 1
    print("solutions-index self-test: all passed")
    return 0


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    return run(argv)


if __name__ == "__main__":
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)  # `| head` ends the list quietly
    sys.exit(main(sys.argv[1:]))
