#!/usr/bin/env python3
"""Every reader of a prose-looking file names the exclude that keeps it out of the prose set.

A push whose delta is prose only (scripts/ci-prose-paths.txt) reuses the previous head's full CI
run (#1061). A `.md` file that a test, a build or a CI check reads isn't prose: a change to it must
run the jobs that read it. So every line that could name such a file must say which exclude of the
list covers it, and a new reader then needs a decision, not a pattern match.

The lint walks tracked files only (`git ls-files`; an untracked .build/checkouts holds dependency
code full of `.md` literals). It reads:
  - Swift and TypeScript/JavaScript files under Tests/, Sources/, Examples/, sdk/ts/ and Tools/CLI/;
  - every Package.swift (a `resources: [.copy("x.md")]` makes a .md file a build input);
  - Python under deep-research/ (topic tests and `regenerate.py --check` read their README), and
    the Python and shell files under scripts/ (CI checks).

A line is flagged when its code, outside a comment, holds a string that ends in `.md` (`".md"`
included) or is `"md"` (`pathExtension == "md"`); a backtick delimits a string in JavaScript and
TypeScript only. Comment lines (`//`, `/*`, `*`; `#` in Python and shell) and a trailing comment
(` // …`; ` # …`) are not code. A flagged line passes only with an annotation in that line:
  ci-prose: <an exclude of scripts/ci-prose-paths.txt, without its `!`>
  ci-prose: not read     (a literal that names no file the code opens, e.g. a manifest exclude)
  ci-prose: workflow <file>  (the reader runs only in .github/workflows/<file>, which must be
                         neither heavy nor filtered by the list, so the prose set gates nothing
                         there; e.g. plan-index.yml's checks of Notes/plans and Notes/solutions)
Self-test fixtures are skipped between a `ci-prose: fixtures begin` and a `ci-prose: fixtures end`
comment line. A block must open and close inside one self-test function (named `self_test`,
`test_*` or `*_test`, as a whole name: `load_latest` isn't one); a block
that isn't closed, is nested, ends without a begin, or opens outside such a function is a problem,
and its lines are read as code, so a marker can't hide a real reader.

Any tracked symlink fails, wherever it points: a code path linked into the prose set (or a prose
path linked to code) would let a prose-only delta change what builds. The repository has none, so
the rule is all symlinks rather than resolving where each one points.

A heavy workflow (one with a `full-ci` job) filters its push and pull_request paths by the list
(#1072). Its filters are read by scripts/pr-ci-status.sh's strict reader (the block between its
`the workflow filter reader` markers), so a layout that reader can't read is a problem, never a
pass. For each of the two events it has: a `paths-ignore` filter is a problem, and so is no
filter on pull_request (a push with none, a tag push, runs on every change: safe); a
`paths` filter that starts with `'**'` must go on with the list's patterns in order, each negated
(an exclude re-included), and then only negations of its own. A test-read .md file the list
excludes then triggers the workflow, and a nested .md file doesn't. A `paths` filter that doesn't
start with `'**'` is an allowlist: it triggers only on the paths it names, so it can't hide a
reader the list excludes, and it isn't compared with the list.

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
HASH_TREES = (("deep-research/", (".py",)), ("scripts/", (".py", ".sh")))
LITERAL = re.compile(r"""\.md["'`]|["'`]md["'`]""")
LITERAL_HASH = re.compile(r"""\.md["']|["']md["']""")
ANNOTATION = re.compile(r"ci-prose:\s*(.+?)\s*$")
COMMENT_START = ("//", "/*", "*")
TRAILING_COMMENT = re.compile(r"\s//.*$")
TRAILING_HASH = re.compile(r"\s#.*$")
BEGIN, END = "ci-prose: fixtures begin", "ci-prose: fixtures end"
HEAVY = re.compile(r"(?m)^  full-ci:\s*(?:#.*)?$")
DEF = re.compile(r"(?:async\s+)?def\s+(\w+)")
TEST_NAME = re.compile(r"(?:self_test|test_\w+|\w+_test)$")  # whole names, not a substring


class Unreadable(Exception):
    """A workflow layout the strict reader refuses."""


def load_reader():
    """pr-ci-status.sh's strict workflow filter reader, from this script's own repository."""
    text = (Path(__file__).resolve().parent / "pr-ci-status.sh").read_text(encoding="utf-8")
    start = text.index("# --- the workflow filter reader")
    end = text.index("# --- end of the workflow filter reader")
    namespace = {"re": re, "Unreadable": Unreadable}
    exec(compile(text[start:end], "pr-ci-status.sh (workflow filter reader)", "exec"), namespace)  # noqa: S102
    return namespace["pull_request_filters"]


def excludes(root: Path) -> set:
    with open(root / LIST, encoding="utf-8") as f:
        lines = [line.strip() for line in f]
    return {line[1:] for line in lines if line.startswith("!")}


def hashed(path: str) -> bool:
    """A Python or shell file the lint reads, with `#` comments."""
    return any(path.startswith(tree) and path.endswith(ext) for tree, ext in HASH_TREES)


def scanned(path: str) -> bool:
    if path.rsplit("/", 1)[-1] == "Package.swift" or hashed(path):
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


def workflow_problems(root: Path, rel: str, reader) -> list:
    """Why .github/workflows/<file> can't host a `ci-prose: workflow <file>` reader: it must exist,
    be readable, have no full-ci job, and filter by no `'**'` (list-derived) paths filter.

    Not checked: that the workflow's paths cover the file the reader reads (a change to it must
    trigger the workflow), and that no heavy workflow also runs the script (a heavy job that runs
    it would read a file the prose set hides). Both are on the annotation's author."""
    path = root / ".github/workflows" / rel
    if "/" in rel or not path.is_file():
        return [f"no workflow .github/workflows/{rel}"]
    text = path.read_text(encoding="utf-8")
    if HEAVY.search(text):
        return [f".github/workflows/{rel} is heavy (a full-ci job): the prose set gates it"]
    out = []
    for event in ("push", "pull_request"):
        try:
            f = reader(text, event)
        except Unreadable as error:
            return [f".github/workflows/{rel} on.{event}: {error}"]
        if f["trigger"] and (f["paths"] or [""])[0] == "**":
            out.append(f".github/workflows/{rel} on.{event} is filtered by the list ('**' first)")
        if f["trigger"] and f["paths-ignore"] is not None:
            out.append(f".github/workflows/{rel} on.{event} has paths-ignore: it may ignore what it reads")
    return out


def filter_problems(root: Path, reader) -> list:
    out = subprocess.run(["git", "ls-files", "-z", "--", ".github/workflows/"], cwd=root, check=True,
                         capture_output=True).stdout
    prefix = list_prefix(root)
    problems = []
    for rel in sorted(p for p in out.decode("utf-8").split("\0") if p.endswith((".yml", ".yaml"))):
        text = (root / rel).read_text(encoding="utf-8")
        if not HEAVY.search(text):
            continue
        for event in ("push", "pull_request"):
            where = f"{rel} on.{event}"
            try:
                f = reader(text, event)
            except Unreadable as error:
                problems.append(f"{where}: the strict reader can't read it ({error}); a heavy workflow's filter must be readable")
                continue
            if not f["trigger"]:
                continue
            if f["paths-ignore"] is not None:
                problems.append(f"{where}: a heavy workflow filters with `paths` built from {LIST} (#1072), not paths-ignore")
            elif f["paths"] is None and event == "pull_request":
                # No filter runs on every change, the safe direction; but a heavy workflow's pull
                # request trigger filters out prose (a push may have none: a tag push, as the nightly's).
                problems.append(f"{where}: no paths filter: a heavy workflow filters with `paths` built from {LIST} (#1072)")
            elif f["paths"] is not None and f["paths"][:1] == ["**"]:
                patterns = f["paths"]
                if patterns[:len(prefix)] != prefix:
                    problems.append(f"{where}.paths: must start with {LIST} as a filter: {prefix}")
                own = [p for p in patterns[len(prefix):] if not p.startswith("!")]
                if own:
                    problems.append(f"{where}.paths: after the list's patterns, only negations: {own}")
    return problems


TRIPLE = re.compile("\"{3}|'{3}")  # written without the sequences, so this line opens no string


def code_parts(lines: list) -> list:
    """For a `#`-comment file, each line's (code outside triple-quoted strings, whether the line
    began inside one): a docstring or a text fixture is string content, not code that reads a file."""
    out, quote = [], None
    for line in lines:
        code, rest, began = "", line, quote is not None
        while rest:
            m = TRIPLE.search(rest)
            if quote is None:
                if not m:
                    code += rest
                    break
                code += rest[:m.start()]
                quote, rest = m.group(0), rest[m.end():]
            else:
                end = rest.find(quote)
                if end < 0:
                    break
                quote, rest = None, rest[end + 3:]
        out.append((code, began))
    return out


def code_indent(line: str):
    """The indent of a code line, or None for a blank or comment line."""
    s = line.strip()
    if not s or s.startswith("#"):
        return None
    return len(line) - len(line.lstrip(" "))


def fixture_blocks(rel: str, lines: list):
    """(skipped line numbers, problems) for the fixture blocks of a `#`-comment file."""
    problems, skipped = [], set()
    scopes = []  # (indent, def name) of the defs enclosing the current line
    block = None  # (begin line, the enclosing def's (indent, name)) of the open block
    for number, (line, (_, began)) in enumerate(zip(lines, code_parts(lines)), 1):
        stripped = line.strip()
        # A line that begins inside a triple-quoted string has no indent of its own.
        indent = None if began else code_indent(line)
        if indent is not None:
            while scopes and indent <= scopes[-1][0]:
                scopes.pop()
            if block and block[1] not in scopes:
                problems.append(f"{rel}:{block[0]}: a fixtures block that leaves its function at line {number}")
                block = None
            m = DEF.match(stripped)
            if m:
                scopes.append((indent, m.group(1)))
        if stripped.startswith("#") and BEGIN in stripped:
            if block:
                problems.append(f"{rel}:{number}: a fixtures block opened inside the one from line {block[0]}")
                continue
            # The marker's own indent decides: a comment just before a dedent is already outside
            # the nested function it follows.
            marker_indent = len(line) - len(line.lstrip(" "))
            while scopes and marker_indent <= scopes[-1][0]:
                scopes.pop()
            enclosing = scopes[-1] if scopes else None
            if enclosing is None or not TEST_NAME.match(enclosing[1]):
                where = f"`{enclosing[1]}`" if enclosing else "module level"
                problems.append(f"{rel}:{number}: a fixtures block outside a self-test function ({where})")
                continue
            block = (number, enclosing)
        elif stripped.startswith("#") and END in stripped:
            if not block:
                problems.append(f"{rel}:{number}: a fixtures end with no open block")
                continue
            skipped.update(range(block[0], number + 1))
            block = None
    if block:
        problems.append(f"{rel}:{block[0]}: a fixtures block with no end")
    return skipped, problems


def findings(root: Path) -> list:
    allowed = excludes(root)
    reader = load_reader()
    links = symlinks(root)
    problems = [f"{rel}: a tracked symlink; a prose-only delta could change what it points to (#1061)"
                for rel in links] + filter_problems(root, reader)
    workflows = {}
    for rel in (r for r in tracked(root) if r not in links):
        with open(root / rel, encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
        hash_file = hashed(rel)
        skipped, block_problems = fixture_blocks(rel, lines) if hash_file else (set(), [])
        problems += block_problems
        comment_start = ("#",) if hash_file else COMMENT_START
        literal, trailing = (LITERAL_HASH, TRAILING_HASH) if hash_file else (LITERAL, TRAILING_COMMENT)
        codes = [c for c, _ in code_parts(lines)] if hash_file else lines
        for number, (line, code) in enumerate(zip(lines, codes), 1):
            stripped = line.strip()
            if number in skipped or stripped.startswith(comment_start):
                continue
            if not literal.search(trailing.sub("", code.strip())):
                continue
            note = ANNOTATION.search(stripped)
            if not note:
                problems.append(f"{rel}:{number}: a .md literal with no `ci-prose:` annotation: {stripped}")
            elif note.group(1).startswith("workflow "):
                name = note.group(1)[len("workflow "):].strip()
                if name not in workflows:
                    workflows[name] = workflow_problems(root, name, reader)
                problems += [f"{rel}:{number}: `ci-prose: workflow {name}`: {p}" for p in workflows[name]]
            elif note.group(1) != "not read" and note.group(1) not in allowed:
                problems.append(f"{rel}:{number}: `ci-prose: {note.group(1)}` names no exclude of {LIST}")
    return problems


def check(root: Path) -> bool:
    problems = findings(root)
    for p in problems:
        print(p)
    if problems:
        print(f"check-prose-readers: {len(problems)} problem(s): name the exclude of {LIST} that covers "
              f"each reader, `not read`, or the light workflow it runs in; replace a symlink with a copy; "
              f"filter a heavy workflow by the list")
        return False
    print("check-prose-readers: every .md reader names its exclude, and the heavy workflows filter by the list")
    return True


GOOD = ["**", "!Notes/**", "!**/*.md", "**/*.docc/**", "docs/core/resolver*.md"]  # ci-prose: not read


def heavy(patterns, kind="paths", job="full-ci"):
    """A workflow whose push and pull_request filter by `patterns`; heavy with the default job."""
    items = "".join(f"      - '{p}'\n" for p in patterns)
    return (f"name: H\non:\n  push:\n    branches: [ main ]\n    {kind}:\n{items}"
            f"  pull_request:\n    types: [ opened ]\n    {kind}:\n{items}  workflow_dispatch:\n"
            f"jobs:\n  {job}:\n    runs-on: ubuntu-22.04\n")


def self_test() -> bool:
    # ci-prose: fixtures begin
    light = heavy(["Notes/plans/*.md"], job="plan-index")
    wf = ".github/workflows/h.yml"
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
        ("a file outside the trees isn't read", {"Tools/x/a.py": "open('x.md')\n"}, {}, 0),
        # Symlinks go into the index directly (mode 120000), so these cases run where the checkout
        # can't make one (Windows without symlink rights).
        ("a code path linked into the prose set fails", {"Tests/A/T.swift": "let x = 1\n"},
         {"@link Sources/A/Code.swift": "../../Notes/code.md"}, 1),
        ("a prose path linked anywhere fails", {"Tests/A/T.swift": "let x = 1\n"},
         {"@link Notes/x.md": "../Sources/A/S.swift"}, 1),
        # Python and shell (#1073 review): deep-research/ Python, scripts/ Python and shell.
        ("a deep-research reader fails unannotated", {"deep-research/t/test_topic.py": 'readme = (TOPIC / "README.md").read_text()\n'}, {}, 1),
        ("a deep-research reader with its exclude passes",
         {"deep-research/t/regenerate.py": 'README = HERE / "README.md"  # ci-prose: docs/core/resolver*.md\n'}, {}, 0),
        ("a scripts/ shell reader fails unannotated", {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"\n'}, {}, 1),
        ("a # comment and a trailing # comment are not code", {"scripts/x.py": "# `a.md`\nx = 1  # 'b.md'\n"}, {}, 0),
        ("a backtick isn't a Python string", {"scripts/x.py": 'p.add_argument(help="writes `results.md` here")\n'}, {}, 0),
        ("a fixtures block in a self-test function is skipped",
         {"scripts/x.py": f"def self_test():\n    # {BEGIN}\n    cases = ['a.md']\n    # {END}\n    return cases\n"}, {}, 0),
        ("an unclosed fixtures block fails, and its lines are read",
         {"scripts/x.py": f"def self_test():\n    # {BEGIN}\n    cases = ['a.md']\n"}, {}, 2),
        ("a fixtures block in a function without `test` fails",
         {"scripts/x.py": f"def load():\n    # {BEGIN}\n    p = 'README.md'\n    # {END}\n"}, {}, 3),
        ("`test` inside a name isn't a self-test function (load_latest) (#1073 review)",
         {"scripts/x.py": f"def load_latest():\n    # {BEGIN}\n    p = 'README.md'\n    # {END}\n"}, {}, 3),
        ("`_test` must end the name (load_tests_from)",
         {"scripts/x.py": f"def load_tests_from():\n    # {BEGIN}\n    p = 'README.md'\n    # {END}\n"}, {}, 3),
        ("`test_*` and `*_test` names host a block",
         {"scripts/x.py": f"def test_x():\n    # {BEGIN}\n    a = 'a.md'\n    # {END}\ndef merge_test():\n    # {BEGIN}\n    b = 'b.md'\n    # {END}\n"}, {}, 0),
        ("an empty fixtures block at module level fails", {"scripts/x.py": f"# {BEGIN}\n# {END}\n"}, {}, 2),
        ("a fixtures block at module level fails",{"scripts/x.py": f"# {BEGIN}\nP = 'README.md'\n# {END}\n"}, {}, 3),
        ("a fixtures block that leaves its function fails",
         {"scripts/x.py": f"def self_test():\n    # {BEGIN}\n    x = 1\ndef load():\n    p = 'README.md'\n    # {END}\n"}, {}, 3),
        ("a nested fixtures begin fails",
         {"scripts/x.py": f"def self_test():\n    # {BEGIN}\n    # {BEGIN}\n    c = ['a.md']\n    # {END}\n"}, {}, 1),
        ("a fixtures end without a begin fails", {"scripts/x.py": f"x = 1\n# {END}\n"}, {}, 1),
        ("a block after a nested function, in the self-test, passes",
         {"scripts/x.py": f"def self_test():\n    def check(x):\n        return x\n    # {BEGIN}\n    check('a.md')\n    # {END}\n"}, {}, 0),
        ("a triple-quoted string's lines are not code",
         {"scripts/x.py": 'DOC = """\nreads README.md\'s table\n- \'*.md\'\n"""\n'}, {}, 0),
        ("code after a closing triple quote is read",
         {"scripts/x.py": 'DOC = """\ntext\n"""; p = "README.md"\n'}, {}, 1),
        ("`workflow` naming a light, unfiltered workflow passes",
         {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"  # ci-prose: workflow p.yml\n', ".github/workflows/p.yml": light}, {}, 0),
        ("`workflow` naming a heavy workflow fails",
         {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"  # ci-prose: workflow h.yml\n', wf: heavy(GOOD)}, {}, 1),
        ("`workflow` naming a list-filtered workflow fails",
         {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"  # ci-prose: workflow p.yml\n',
          ".github/workflows/p.yml": heavy(GOOD, job="plan-index")}, {}, 2),
        ("`workflow` naming a paths-ignore workflow fails",
         {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"  # ci-prose: workflow p.yml\n',
          ".github/workflows/p.yml": heavy(["Notes/**"], kind="paths-ignore", job="plan-index")}, {}, 2),
        ("`workflow` naming no workflow fails", {"scripts/x.sh": 'INDEX = "Notes/plans/README.md"  # ci-prose: workflow p.yml\n'}, {}, 1),
        # Heavy workflows' filters (#1072), read by pr-ci-status.sh's strict reader.
        ("a heavy workflow filtered by the list passes", {wf: heavy(GOOD + ["!.devcontainer/**"])}, {}, 0),
        ("a heavy workflow with paths-ignore fails (push and pull_request)", {wf: heavy(["*.md", "docs/**"], kind="paths-ignore")}, {}, 2),
        ("a missing re-include (a test-read .md hidden) fails", {wf: heavy(GOOD[:-1])}, {}, 2),
        ("the list's patterns out of order fail", {wf: heavy([GOOD[0], GOOD[2], GOOD[1]] + GOOD[3:])}, {}, 2),
        ("a positive pattern after the list fails", {wf: heavy(GOOD + ["Notes/x.md"])}, {}, 2),
        ("a cheap workflow with paths-ignore isn't checked", {".github/workflows/c.yml": heavy(["*.md"], kind="paths-ignore", job="lints")}, {}, 0),
        ("a heavy workflow with an allowlist isn't compared", {wf: heavy(["Sources/**", "Package.swift"])}, {}, 0),
        ("a comment between an event and its filter doesn't hide the filter",
         {wf: heavy(["*.md"], kind="paths-ignore").replace("  pull_request:\n", "  pull_request:\n  # a note\n")}, {}, 2),
        ("a commented-out paths-ignore isn't read", {wf: heavy(GOOD).replace("    paths:", "    # paths-ignore: ['*.md']\n    paths:")}, {}, 0),
        ("a flow-list paths-ignore fails", {wf: heavy(["x"], kind="paths-ignore").replace(
            "    paths-ignore:\n      - 'x'\n", "    paths-ignore: [ '*.md', 'docs/**' ]\n")}, {}, 2),
        ("a flow-list paths filter by the list passes", {wf: heavy(["x"]).replace(
            "    paths:\n      - 'x'\n", "    paths: [ " + ", ".join(f"'{p}'" for p in GOOD) + " ]\n")}, {}, 0),
        ("an alias item is unreadable: a problem", {wf: heavy(GOOD).replace("      - '**'\n", "      - *all\n")}, {}, 2),
        ("a filter at another indent is unreadable: a problem", {wf: heavy(GOOD).replace("    paths:", "     paths:")}, {}, 2),
        ("an empty filter is unreadable: a problem", {wf: heavy(["x"]).replace("      - 'x'\n", "")}, {}, 2),
        ("a heavy workflow with no filter fails on pull_request; push may have none", {wf: heavy(["x"]).replace("    paths:\n      - 'x'\n", "")}, {}, 1),
    ]
    # ci-prose: fixtures end
    ok = True
    for name, files, untracked, want in cases:
        links = {k[len("@link "):]: v for k, v in untracked.items() if k.startswith("@link ")}
        untracked = {k: v for k, v in untracked.items() if not k.startswith("@link ")}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / LIST).write_text("Notes/**\n**/*.md\n!**/*.docc/**\n!docs/core/resolver*.md\n", encoding="utf-8")  # ci-prose: not read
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
            got = findings(root)
        if len(got) == want:
            print(f"ok   self-test: {name}")
        else:
            print(f"FAIL self-test: {name}: {len(got)} finding(s), wanted {want}: {got}")
            ok = False
    return ok


def main(argv: list) -> int:
    if argv[:1] == ["--self-test"]:
        return 0 if self_test() else 1
    root = Path(argv[0]) if argv else Path(__file__).resolve().parent.parent
    return 0 if check(root) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
