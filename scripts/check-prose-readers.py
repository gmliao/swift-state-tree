#!/usr/bin/env python3
"""Every reader of a prose-looking file names the exclude that keeps it out of the prose set.

A push whose delta is prose only (scripts/ci-prose-paths.txt) reuses the previous head's full CI
run (#1061). A `.md` file that a test or a build reads isn't prose: a change to it must run the
heavy jobs. So every line that could name such a file must say which exclude of the list covers
it, and a new reader then needs a decision, not a pattern match.

The lint walks tracked files only (`git ls-files`; an untracked .build/checkouts holds dependency
code full of `.md` literals). It reads:
  - Swift and TypeScript/JavaScript files under Tests/, Sources/, Examples/, sdk/ts/ and Tools/CLI/;
  - every Package.swift (a `resources: [.copy("x.md")]` makes a .md file a build input).

A line is flagged when its code, outside a comment, holds a string that ends in `.md` (`".md"`
included) or is `"md"` (`pathExtension == "md"`). Comment lines (`//`, `/*`, `*`) and a trailing
`// …` comment are not code. A flagged line passes only with an annotation in that line:
  // ci-prose: <an exclude of scripts/ci-prose-paths.txt, without its `!`>
  // ci-prose: not read     (a literal that names no file the code opens, e.g. a manifest exclude)

Any tracked symlink fails, wherever it points: a code path linked into the prose set (or a prose
path linked to code) would let a prose-only delta change what builds. The repository has none, so
the rule is all symlinks rather than resolving where each one points.

A heavy workflow (one with a `full-ci` job) filters its push and pull_request paths by the list
(#1072): no `paths-ignore`; a `paths` filter that starts with `'**'` must go on with the list's
patterns in order, each negated (an exclude re-included), and then only negations of its own. A
test-read .md file the list excludes then triggers the workflow, and a nested .md file doesn't. A
`paths` filter that doesn't start with `'**'` names what triggers it and isn't checked.

Usage: scripts/check-prose-readers.py [--self-test] [repo root]
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

LIST = "scripts/ci-prose-paths.txt"
TREES = ("Tests/", "Sources/", "Examples/", "sdk/ts/", "Tools/CLI/")
EXTENSIONS = (".swift", ".ts", ".tsx", ".js", ".mjs", ".cjs")
LITERAL = re.compile(r"""\.md["'`]|["'`]md["'`]""")
ANNOTATION = re.compile(r"ci-prose:\s*(.+?)\s*$")
COMMENT_START = ("//", "/*", "*")
TRAILING_COMMENT = re.compile(r"\s//.*$")


def excludes(root: Path) -> set:
    with open(root / LIST, encoding="utf-8") as f:
        lines = [line.strip() for line in f]
    return {line[1:] for line in lines if line.startswith("!")}


def scanned(path: str) -> bool:
    if path.rsplit("/", 1)[-1] == "Package.swift":
        return True
    return path.startswith(TREES) and path.endswith(EXTENSIONS)


def tracked(root: Path) -> list:
    out = subprocess.run(["git", "ls-files", "-z"], cwd=root, check=True, capture_output=True).stdout
    return sorted(p for p in out.decode("utf-8").split("\0") if p and scanned(p))


def symlinks(root: Path) -> list:
    """Tracked paths whose index mode is a symlink (120000), whatever the checkout made of them."""
    out = subprocess.run(["git", "ls-files", "-s", "-z"], cwd=root, check=True, capture_output=True).stdout
    entries = [e for e in out.decode("utf-8").split("\0") if e]
    return sorted(e.split("\t", 1)[1] for e in entries if e.startswith("120000 "))


def list_prefix(root: Path) -> list:
    """The paths filter's start that the list gives: `**`, then each pattern negated."""
    with open(root / LIST, encoding="utf-8") as f:
        patterns = [line.strip() for line in f if line.strip() and not line.strip().startswith("#")]
    return ["**"] + [p[1:] if p.startswith("!") else "!" + p for p in patterns]


def workflow_filters(text: str) -> dict:
    """{event: (kind, [patterns])} for the push and pull_request filters of a workflow's `on:` block,
    kind being `paths` or `paths-ignore`."""
    out, in_on, event, kind = {}, False, None, None
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        key = line.strip().split(":", 1)[0]
        if indent == 0:
            in_on, event, kind = key in ("on", "'on'", '"on"'), None, None
        elif not in_on:
            continue
        elif indent == 2:
            event, kind = key, None
        elif indent == 4:
            kind = key if key in ("paths", "paths-ignore") and event in ("push", "pull_request") else None
            if kind:
                out[event] = (kind, [])
        elif kind and line.strip().startswith("-"):
            m = re.fullmatch(r"-\s*(['\"]?)(.*?)\1", line.strip())
            out[event][1].append(m.group(2) if m else line.strip()[1:].strip())
    return out


HEAVY = re.compile(r"^  full-ci:\s*$", re.M)


def filter_problems(root: Path) -> list:
    out = subprocess.run(["git", "ls-files", "-z", "--", ".github/workflows/"], cwd=root, check=True,
                         capture_output=True).stdout
    prefix = list_prefix(root)
    problems = []
    for rel in sorted(p for p in out.decode("utf-8").split("\0") if p.endswith((".yml", ".yaml"))):
        text = (root / rel).read_text(encoding="utf-8")
        if not HEAVY.search(text):
            continue
        for event, (kind, patterns) in sorted(workflow_filters(text).items()):
            where = f"{rel} on.{event}.{kind}"
            if kind == "paths-ignore":
                problems.append(f"{where}: a heavy workflow filters with `paths` built from {LIST} (#1072), not paths-ignore")
            elif patterns[:1] == ["**"]:
                if patterns[:len(prefix)] != prefix:
                    problems.append(f"{where}: must start with {LIST} as a filter: {prefix}")
                own = [p for p in patterns[len(prefix):] if not p.startswith("!")]
                if own:
                    problems.append(f"{where}: after the list's patterns, only negations: {own}")
    return problems


def findings(root: Path) -> list:
    allowed = excludes(root)
    links = symlinks(root)
    problems = [f"{rel}: a tracked symlink; a prose-only delta could change what it points to (#1061)"
                for rel in links] + filter_problems(root)
    for rel in (r for r in tracked(root) if r not in links):
        with open(root / rel, encoding="utf-8", errors="replace") as f:
            for number, line in enumerate(f, 1):
                stripped = line.strip()
                if stripped.startswith(COMMENT_START):
                    continue
                if not LITERAL.search(TRAILING_COMMENT.sub("", stripped)):
                    continue
                note = ANNOTATION.search(stripped)
                if not note:
                    problems.append(f"{rel}:{number}: a .md literal with no `// ci-prose:` annotation: {stripped}")
                elif note.group(1) != "not read" and note.group(1) not in allowed:
                    problems.append(f"{rel}:{number}: `ci-prose: {note.group(1)}` names no exclude of {LIST}")
    return problems


def check(root: Path) -> bool:
    problems = findings(root)
    for p in problems:
        print(p)
    if problems:
        print(f"check-prose-readers: {len(problems)} problem(s): name the exclude of {LIST} that covers "
              f"each reader, or `not read`; replace a symlink with a copy; filter a heavy workflow by the list")
        return False
    print("check-prose-readers: every .md reader names its exclude, and the heavy workflows filter by the list")
    return True


GOOD = ["**", "!Notes/**", "!**/*.md", "**/*.docc/**", "docs/core/resolver*.md"]


def heavy(patterns, kind="paths"):
    """A heavy workflow whose push and pull_request filter by `patterns`."""
    items = "".join(f"      - '{p}'\n" for p in patterns)
    return (f"name: H\non:\n  push:\n    branches: [ main ]\n    {kind}:\n{items}"
            f"  pull_request:\n    types: [ opened ]\n    {kind}:\n{items}  workflow_dispatch:\n"
            "jobs:\n  full-ci:\n    runs-on: ubuntu-22.04\n")


def self_test() -> bool:
    cases = [
        # name, files {path: text}, untracked {path: text}, expected finding count
        ("an unannotated .md path fails", {"Tests/A/T.swift": 'let p = "docs/x.md"\n'}, {}, 1),
        ("hasSuffix(\".md\") fails", {"Tests/A/T.swift": '$0.hasSuffix(".md")\n'}, {}, 1),
        ("pathExtension == \"md\" fails", {"Sources/A/S.swift": 'url.pathExtension == "md"\n'}, {}, 1),
        ("a TypeScript string fails", {"sdk/ts/src/a.ts": "readFileSync('docs/x.md')\n"}, {}, 1),
        ("a Package.swift resource fails", {"Examples/D/Package.swift": 'resources: [.copy("notes.md")]\n'}, {}, 1),
        ("a root Package.swift exclude fails unannotated", {"Package.swift": 'exclude: ["README.md"]\n'}, {}, 1),
        ("an exclude annotation passes", {"Tests/A/T.swift": 'let p = "docs/core/resolver.md" // ci-prose: docs/core/resolver*.md\n'}, {}, 0),
        ("`not read` passes", {"Package.swift": '"README.md", // ci-prose: not read\n'}, {}, 0),
        ("an annotation naming no exclude fails", {"Tests/A/T.swift": 'let p = "docs/y.md" // ci-prose: docs/y.md\n'}, {}, 1),
        ("a comment line is not code", {"Sources/A/S.swift": "/// see `Notes/plans/x.md`\n// and `y.md`\n * `z.md`\n"}, {}, 0),
        ("a trailing comment is not code", {"Sources/A/S.swift": "let x = 1 // plan `Notes/plans/x.md`\n"}, {}, 0),
        ("an untracked file isn't read", {"Tests/A/T.swift": "let x = 1\n"}, {"Examples/D/.build/checkouts/nio/Package.swift": 'exclude: ["README.md"]\n'}, 0),
        ("a file outside the trees isn't read", {"scripts/a.ts": "readFileSync('x.md')\n"}, {}, 0),
        # Symlinks go into the index directly (mode 120000), so these cases run where the checkout
        # can't make one (Windows without symlink rights).
        ("a code path linked into the prose set fails", {"Tests/A/T.swift": "let x = 1\n"},
         {"@link Sources/A/Code.swift": "../../Notes/code.md"}, 1),
        ("a prose path linked anywhere fails", {"Tests/A/T.swift": "let x = 1\n"},
         {"@link Notes/x.md": "../Sources/A/S.swift"}, 1),
        # Heavy workflows' filters (#1072); the test list gives the prefix GOOD_PREFIX.
        ("a heavy workflow filtered by the list passes", {".github/workflows/h.yml": heavy(GOOD + ["!.devcontainer/**"])}, {}, 0),
        ("a heavy workflow with paths-ignore fails (push and pull_request)",
         {".github/workflows/h.yml": heavy(["*.md", "docs/**"], kind="paths-ignore")}, {}, 2),
        ("a missing re-include (a test-read .md hidden) fails", {".github/workflows/h.yml": heavy(GOOD[:-1])}, {}, 2),
        ("the list's patterns out of order fail", {".github/workflows/h.yml": heavy([GOOD[0], GOOD[2], GOOD[1]] + GOOD[3:])}, {}, 2),
        ("a positive pattern after the list fails", {".github/workflows/h.yml": heavy(GOOD + ["Notes/x.md"])}, {}, 2),
        ("a cheap workflow with paths-ignore isn't checked",
         {".github/workflows/c.yml": heavy(["*.md"], kind="paths-ignore").replace("  full-ci:", "  lints:")}, {}, 0),
        ("a heavy workflow with an allowlist isn't checked", {".github/workflows/h.yml": heavy(["Sources/**", "Package.swift"])}, {}, 0),
        ("a comment between an event and its filter doesn't hide the filter",
         {".github/workflows/h.yml": heavy(["*.md"], kind="paths-ignore").replace("  pull_request:\n", "  pull_request:\n  # a note\n")}, {}, 2),
        ("a commented-out paths-ignore isn't read",
         {".github/workflows/h.yml": heavy(GOOD).replace("    paths:", "    # paths-ignore: ['*.md']\n    paths:")}, {}, 0),
    ]
    ok = True
    for name, files, untracked, want in cases:
        links = {k[len("@link "):]: v for k, v in untracked.items() if k.startswith("@link ")}
        untracked = {k: v for k, v in untracked.items() if not k.startswith("@link ")}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / LIST).write_text("Notes/**\n**/*.md\n!**/*.docc/**\n!docs/core/resolver*.md\n", encoding="utf-8")
            for rel, text in {**files, **untracked}.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text, encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(["git", "add", "--", LIST, *files], cwd=root, check=True)
            for rel, target in links.items():
                blob = subprocess.run(["git", "hash-object", "-w", "--stdin"], cwd=root, check=True,
                                      capture_output=True, input=target.encode()).stdout.decode().strip()
                subprocess.run(["git", "update-index", "--add", "--cacheinfo", f"120000,{blob},{rel}"],
                               cwd=root, check=True)
            got = len(findings(root))
        if got == want:
            print(f"ok   self-test: {name}")
        else:
            print(f"FAIL self-test: {name}: {got} finding(s), wanted {want}")
            ok = False
    return ok


def main(argv: list) -> int:
    if argv[:1] == ["--self-test"]:
        return 0 if self_test() else 1
    root = Path(argv[0]) if argv else Path(__file__).resolve().parent.parent
    return 0 if check(root) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
