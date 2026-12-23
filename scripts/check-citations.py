#!/usr/bin/env python3
"""Each citation of a checked document still finds its line (#1720).

A document opts in with a line holding only `<!-- citations: checked -->`. The first is
Notes/design/engine-contracts.md, an index whose rows point at the source lines that do what the
row says. Plans, lessons and research notes don't opt in: each is a snapshot at its own base
commit, and their lines are expected to drift.

A checked document cites code by a token, never by a line number: a number rots with every edit
above it, and every pull request that moves a line would have to edit the shared index too. The
token is what finds the line; `--lines` prints where each citation is now.

A citation is a file, a colon, then one or two backticked strings:
  Flow: `token`                the token occurs exactly once in the file
  Flow: `scope` › `token`      the token occurs exactly once inside the declaration `scope`
The file is an abbreviation the document declares in a list line `- **Flow** `Sources/...``, or a
backticked tracked path (`Sources/X/Y.swift`: `token`). A scope is the name of a Swift
declaration (func, init, var, let, case, struct, class, enum, actor, protocol, extension) that the
file declares exactly once, or that keyword and the name (`func refuse` when a `case refuse` exists
too); its body runs from that line to the brace that closes the first brace
opened on or after it.

It fails on:
  - a citation whose file isn't tracked, whose abbreviation isn't declared, or whose scope isn't
    declared exactly once;
  - a token that occurs never or more than once in its file (or scope);
  - a token shorter than four characters, or one that is only a Swift keyword;
  - a line number in a checked document: `<abbreviation or file>:<digits>`, or a bare `:<digits>`
    after a space, comma or parenthesis;
  - a backticked name ending in `Tests` that no struct, class, enum, actor or extension under
    Tests/ declares;
  - a backticked name after the word "mutant" or "mutants" that no `static let` under Sources/
    declares.

Usage: scripts/check-citations.py [--self-test] [--lines] [repo root]
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

MARKER = "<!-- citations: checked -->"
DOC_TREES = ("Notes/", "docs/")
ABBREVIATION = re.compile(r"^\s*-\s+\*\*([A-Za-z][\w-]*)\*\*\s+`([^`]+)`")
KEYWORDS = {
    "nil", "true", "false", "self", "Self", "let", "var", "func", "case", "else", "guard", "return",
    "if", "for", "in", "while", "switch", "default", "init", "throw", "throws", "try", "await",
    "async", "break", "continue", "defer", "do", "catch", "where", "static", "struct", "class",
    "enum", "actor", "extension", "protocol", "import", "inout", "some", "any",
}
DECLARATION_KINDS = ("func", "init", "var", "let", "case", "struct", "class", "enum", "actor", "protocol", "extension")
DECLARATION = r"\b(?:{kinds})\s+{name}\b"
MIN_TOKEN = 4


def tracked_files(root: Path) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True)
    return [p for p in out.stdout.decode("utf-8", "replace").split("\0") if p]


def read(root: Path, rel: str) -> str | None:
    try:
        return (root / rel).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def body_span(text: str, start: int) -> tuple[int, int]:
    """From the declaration at `start`, the span up to the brace that closes its first brace.
    Braces in `//` comments and in one-line string literals are not counted."""
    depth = 0
    opened = False
    i = start
    n = len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            nl = text.find("\n", i)
            i = n if nl < 0 else nl
            continue
        if c == '"':
            j = i + 1
            while j < n and text[j] not in '"\n':
                j += 2 if text[j] == "\\" else 1
            i = j + 1
            continue
        if c == "{":
            depth += 1
            opened = True
        elif c == "}":
            depth -= 1
            if opened and depth == 0:
                return start, i + 1
        i += 1
    return start, n


def line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def occurrences(text: str, token: str, lo: int = 0, hi: int | None = None) -> list[int]:
    hi = len(text) if hi is None else hi
    found = []
    i = text.find(token, lo, hi)
    while i >= 0:
        found.append(i)
        i = text.find(token, i + len(token), hi)
    return found


class Citation:
    def __init__(self, doc: str, line: int, file: str, scope: str | None, token: str):
        self.doc, self.line, self.file, self.scope, self.token = doc, line, file, scope, token


def parse(doc: str, text: str, tracked: set[str]) -> tuple[list[Citation], list[str], list[tuple[int, str]]]:
    """Citations, findings, and the backticked names with their lines."""
    abbreviations: dict[str, str] = {}
    findings: list[str] = []
    lines = text.splitlines()
    for no, line in enumerate(lines, 1):
        m = ABBREVIATION.match(line)
        if m:
            abbreviations[m.group(1)] = m.group(2)
    names = "|".join(re.escape(a) for a in sorted(abbreviations, key=len, reverse=True))
    file_part = r"`(?P<path>[^`\s]+\.[A-Za-z]+)`" + (rf"|(?P<abbr>\b(?:{names})\b)" if names else "")
    citation = re.compile(
        rf"(?:{file_part}):\s+`(?P<first>[^`]+)`(?:\s*›\s*`(?P<second>[^`]+)`)?")
    numbered = re.compile(
        rf"(?:`?[\w./+-]+\.[A-Za-z]+`?" + (rf"|\b(?:{names})\b" if names else "") + r"):\d+")
    bare = re.compile(r"(?:^|[\s,(]):\d+\b")
    citations: list[Citation] = []
    backticked: list[tuple[int, str]] = []
    in_fence = False
    for no, line in enumerate(lines, 1):
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence or ABBREVIATION.match(line):
            continue
        for m in numbered.finditer(line):
            findings.append(f"{doc}:{no}: a line number ({m.group(0).strip('`')}); cite a token instead")
        for m in bare.finditer(line):
            findings.append(f"{doc}:{no}: a bare line number ({m.group(0).strip(' ,(')}); cite a token instead")
        for m in citation.finditer(line):
            if m.group("path"):
                path = m.group("path")
                if path not in tracked:
                    findings.append(f"{doc}:{no}: `{path}` is not a tracked file")
                    continue
            else:
                path = abbreviations[m.group("abbr")]
            scope, token = (m.group("first"), m.group("second")) if m.group("second") else (None, m.group("first"))
            citations.append(Citation(doc, no, path, scope, token))
        for m in re.finditer(r"`([^`]+)`", line):
            backticked.append((no, m.group(1)))
        for m in re.finditer(r"\bmutants?\b((?:[\s,]*(?:and\s+)?`[^`]+`)+)", line):
            for name in re.findall(r"`([^`]+)`", m.group(1)):
                backticked.append((no, "mutant:" + name))
    for abbr, path in abbreviations.items():
        if path not in tracked:
            findings.append(f"{doc}: the abbreviation {abbr} names `{path}`, which is not a tracked file")
    return citations, findings, backticked


def resolve(root: Path, c: Citation, cache: dict[str, str | None]) -> tuple[list[int], str | None]:
    """The token's lines (one when it holds), or a finding."""
    where = f"{c.doc}:{c.line}"
    if c.file not in cache:
        cache[c.file] = read(root, c.file)
    text = cache[c.file]
    if text is None:
        return [], f"{where}: `{c.file}` can't be read"
    if len(c.token) < MIN_TOKEN or c.token in KEYWORDS:
        return [], f"{where}: the token `{c.token}` is too weak: at least {MIN_TOKEN} characters, not a keyword"
    lo, hi = 0, len(text)
    label = c.file
    if c.scope is not None:
        kind, _, name = c.scope.rpartition(" ")
        if kind and kind not in DECLARATION_KINDS:
            return [], f"{where}: the scope `{c.scope}` must be a name, or a declaration keyword and a name"
        pattern = (rf"\b{kind}\s+{re.escape(name)}\b" if kind
                   else DECLARATION.format(kinds="|".join(DECLARATION_KINDS), name=re.escape(name)))
        decls = list(re.finditer(pattern, text))
        if len(decls) != 1:
            return [], f"{where}: `{c.file}` declares `{c.scope}` {len(decls)} times; a scope must be declared once"
        lo, hi = body_span(text, decls[0].start())
        label = f"{c.file} › {c.scope}"
    hits = occurrences(text, c.token, lo, hi)
    if len(hits) != 1:
        lines = sorted({line_of(text, h) for h in hits})
        shown = ", ".join(str(n) for n in lines[:8]) + (" …" if len(lines) > 8 else "")
        detail = f" (lines {shown})" if hits else ""
        return [line_of(text, h) for h in hits], (
            f"{where}: `{c.token}` occurs {len(hits)} times in {label}{detail}; it must occur once")
    return [line_of(text, hits[0])], None


def declared_names(root: Path, files: list[str]) -> tuple[set[str], set[str]]:
    suites: set[str] = set()
    statics: set[str] = set()
    for rel in files:
        if not rel.endswith(".swift"):
            continue
        if rel.startswith("Tests/"):
            text = read(root, rel) or ""
            suites.update(re.findall(r"\b(?:struct|class|enum|actor|extension)\s+(\w+Tests)\b", text))
        elif rel.startswith("Sources/"):
            text = read(root, rel) or ""
            statics.update(re.findall(r"\bstatic\s+let\s+(\w+)\b", text))
    return suites, statics


def check(root: Path, show_lines: bool = False) -> list[str]:
    files = tracked_files(root)
    tracked = set(files)
    findings: list[str] = []
    docs = []
    for rel in files:
        if not rel.startswith(DOC_TREES):
            continue
        text = read(root, rel)
        if text is not None and any(l.strip() == MARKER for l in text.splitlines()):
            docs.append((rel, text))
    suites = statics = None
    cache: dict[str, str | None] = {}
    for rel, text in docs:
        citations, parse_findings, backticked = parse(rel, text, tracked)
        findings += parse_findings
        if not citations:
            findings.append(f"{rel}: a checked document with no citation")
        for c in citations:
            lines, problem = resolve(root, c, cache)
            if problem:
                findings.append(problem)
            elif show_lines:
                scope = f" › {c.scope}" if c.scope else ""
                print(f"{rel}:{c.line}: {c.file}:{lines[0]}{scope} `{c.token}`")
        if suites is None:
            suites, statics = declared_names(root, files)
        for no, name in backticked:
            if name.startswith("mutant:"):
                if name[7:] not in statics:
                    findings.append(f"{rel}:{no}: no `static let {name[7:]}` in Sources/ for the mutant")
            elif re.fullmatch(r"[A-Z]\w*Tests", name) and name not in suites:
                findings.append(f"{rel}:{no}: no type `{name}` is declared in Tests/")
    return findings


def self_test() -> bool:
    ok = True

    def expect(label: str, findings: list[str], wanted: list[str]) -> None:
        nonlocal ok
        missing = [w for w in wanted if not any(w in f for f in findings)]
        if missing or (not wanted and findings) or (wanted and len(findings) != len(wanted)):
            print(f"self-test {label}: wanted {wanted or 'no finding'}, got {findings}")
            ok = False

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        (root / "Sources/M").mkdir(parents=True)
        (root / "Tests/MT").mkdir(parents=True)
        (root / "Notes/design").mkdir(parents=True)
        (root / "Sources/M/Flow.swift").write_text(
            "enum Dup { case dup }\nfunc dup() {}\n"
            "struct Engine {\n"
            "    static let staleAnswerRunsOwes = 1\n"
            "    func settle() {\n"
            "        // a link body's writes stay\n"
            "        let brace = \"}\"\n"
            "        dropStaging()\n"
            "    }\n"
            "    func commit() {\n"
            "        dropStaging()\n"
            "        for command in owes { owe(command) }\n"
            "    }\n"
            "}\n", encoding="utf-8")
        (root / "Tests/MT/FlowTests.swift").write_text("struct FlowCommitTests {}\n", encoding="utf-8")
        doc = root / "Notes/design/index.md"
        head = MARKER + "\n- **Flow** `Sources/M/Flow.swift`\n\n"

        def run(body: str) -> list[str]:
            doc.write_text(head + body, encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            return check(root)

        # ci-prose: fixtures begin
        expect("unique token", run("| F1 | Flow: `for command in owes` | `FlowCommitTests` |\n"), [])
        expect("scoped token", run("Flow: `settle` › `dropStaging()`\n"), [])
        expect("path citation", run("`Sources/M/Flow.swift`: `a link body's writes`\n"), [])
        expect("brace in a string doesn't end the scope",
               run("Flow: `settle` › `dropStaging()`; Flow: `commit` › `owe(command)`\n"), [])
        expect("token twice", run("Flow: `dropStaging()`\n"), ["occurs 2 times"])
        expect("token absent", run("Flow: `rollBack()`\n"), ["occurs 0 times"])
        expect("token absent in scope", run("Flow: `settle` › `owe(command)`\n"), ["occurs 0 times in Sources/M/Flow.swift › settle"])
        expect("scope by kind", run("Flow: `struct Engine` › `staleAnswerRunsOwes`\n"), [])
        expect("scope twice", run("Flow: `dup` › `staleAnswerRunsOwes`\n"), ["declares `dup` 2 times"])
        expect("scope undeclared", run("Flow: `rollback` › `dropStaging()`\n"), ["declares `rollback` 0 times"])
        expect("weak token", run("Flow: `else`\n"), ["too weak"])
        expect("short token", run("Flow: `owe`\n"), ["too weak"])
        expect("line number by abbreviation", run("Flow:10 and Flow: `for command in owes`\n"), ["a line number (Flow:10)"])
        expect("line number by path", run("`Sources/M/Flow.swift:3` and Flow: `for command in owes`\n"), ["a line number (Sources/M/Flow.swift:3)"])
        expect("bare line number", run("Flow: `for command in owes`, :12\n"), ["a bare line number (:12)"])
        expect("untracked path", run("`Sources/M/Gone.swift`: `settle`; Flow: `for command in owes`\n"), ["not a tracked file"])
        expect("unknown suite", run("Flow: `for command in owes`; `FlowGoneTests`\n"), ["no type `FlowGoneTests`"])
        expect("mutant declared", run("Flow: `for command in owes`; mutant `staleAnswerRunsOwes`\n"), [])
        expect("mutant undeclared", run("Flow: `for command in owes`; mutants `staleAnswerRunsOwes`, `goneMutant`\n"),
               ["no `static let goneMutant`"])
        expect("no citation", run("Only prose.\n"), ["no citation"])
        doc.write_text("No marker. Flow:10\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        expect("unmarked document is skipped", check(root), [])
        # ci-prose: fixtures end
    if ok:
        print("check-citations: self-test passed")
    return ok


def main(argv: list[str]) -> int:
    args = argv[1:]
    if "--self-test" in args:
        return 0 if self_test() else 1
    show = "--lines" in args
    rest = [a for a in args if a != "--lines"]
    if any(a.startswith("-") for a in rest) or len(rest) > 1:
        print(__doc__)
        return 2
    root = Path(rest[0]) if rest else Path(".")
    findings = check(root, show_lines=show)
    for f in findings:
        print(f)
    if findings:
        print(f"check-citations: {len(findings)} problem(s); a token must occur once in its file or scope")
        return 1
    if not show:
        print("check-citations: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
