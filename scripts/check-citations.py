#!/usr/bin/env python3
"""Each citation of a checked document still finds its line (#1720).

A document under Notes/design/ opts in with a line holding only `<!-- citations: checked -->`.
REQUIRED names the documents that must be checked: Notes/design/engine-contracts.md, an index whose
rows point at the source lines that do what the row says. A required document that is missing,
unreadable or unmarked fails, and so does a run that checks no document; the last line says how
many documents and citations were checked, so a skip shows. Plans, lessons and research notes
don't opt in: each is a snapshot at its own base commit, and their lines are expected to drift.

A checked document cites code by a token, never by a line number: a number rots with every edit
above it, and every pull request that moves a line would have to edit the shared index too. The
token is what finds the line; `--lines` prints where each citation is now.

A citation is a file, a colon and a space, then one or two backticked strings:
  Flow: `token`                the token occurs exactly once in the file's code
  Flow: `scope` › `token`      the token occurs exactly once inside the declaration `scope`
  Flow: `token` (comment)      the citation is of a comment: comment lines count too
The file is an abbreviation the document declares once in a list line `- **Flow** `Sources/...``,
or a backticked tracked path (`Sources/X/Y.swift`: `token`). Without `(comment)`, a hit on a line
that starts with `//` doesn't count: a contract about behavior cites code, and a commented-out
line isn't code.

A scope is the name of a Swift declaration (func, init, var, let, case, struct, class, enum,
actor, protocol, extension) that the file declares exactly once, or that keyword and the name
(`func refuse` when a `case refuse` exists too). Its body runs from the first `{` after the
declaration's parameter list to the brace that closes it; a declaration with no body (a protocol
requirement, a `case`) fails. Braces in `//` comments and in one-line string literals aren't
counted; block comments, multi-line strings and nested interpolations are read as code, which a
scope's body may then get wrong.

It fails on:
  - a citation whose file isn't tracked, whose scope isn't declared exactly once or has no body;
  - `Word: `…`` or `Word:`…`` whose Word is not a declared abbreviation (a misspelt or undeclared
    one, or a deleted declaration line), unless the backticked text is a path that starts a
    citation of its own; and an abbreviation declared twice;
  - a token that occurs never or more than once in its file (or scope);
  - a token shorter than four characters, or one that is only a Swift keyword;
  - a line number in a checked document, in these forms only: `<abbreviation or file>:<digits>`
    (backticked or not), and a bare `:<digits>` after a space, comma or parenthesis. Other forms
    (`Flow: 3726`, `line 3726`, `#L3726`) pass;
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
DOC_TREE = "Notes/design/"
# A prose-only change to these runs plan-index.yml's citations job (Swift Build & Test skips it).
REQUIRED = ("Notes/design/engine-contracts.md",)  # ci-prose: workflow plan-index.yml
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


def skip_parameters(text: str, i: int) -> int:
    """After a declaration's name at `i`: past its generic clause and parameter list, if any."""
    n = len(text)
    j = i
    while j < n and text[j] in " \t":
        j += 1
    for open_, close in (("<", ">"), ("(", ")")):
        if j < n and text[j] == open_:
            depth = 0
            while j < n:
                if text[j] == open_:
                    depth += 1
                elif text[j] == close:
                    depth -= 1
                    if depth == 0:
                        j += 1
                        break
                j += 1
            while j < n and text[j] in " \t":
                j += 1
    return j


# A line that starts another declaration or ends a scope: the declaration before it had no body.
NO_BODY = re.compile(r"\n[ \t]*(?:\n|//|@|\}|(?:(?:public|package|private|fileprivate|internal|static|"
                     r"mutating|nonisolated|override|final|open)\s+)*(?:func|init|var|let|case|struct|class|enum|"
                     r"actor|protocol|extension|typealias|subscript)\b)", re.M)


def body_span(text: str, start: int) -> tuple[int, int] | None:
    """From `start` (after the declaration's name and parameters), the span up to the brace that
    closes its first brace, or None when the declaration has no body. Braces in `//` comments and
    in one-line string literals are not counted."""
    brace = text.find("{", start)
    if brace < 0 or NO_BODY.search(text, start, brace):
        return None
    depth = 0
    opened = False
    i = brace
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
                return brace, i + 1
        i += 1
    return brace, n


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


def comment_line(text: str, offset: int) -> bool:
    start = text.rfind("\n", 0, offset) + 1
    return text[start:offset + 1].lstrip().startswith("//")


class Citation:
    def __init__(self, doc: str, line: int, file: str, scope: str | None, token: str, comment: bool):
        self.doc, self.line, self.file, self.scope, self.token = doc, line, file, scope, token
        self.comment = comment


def parse(doc: str, text: str, tracked: set[str]) -> tuple[list[Citation], list[str], list[tuple[int, str]]]:
    """Citations, findings, and the backticked names with their lines."""
    abbreviations: dict[str, str] = {}
    findings: list[str] = []
    lines = text.splitlines()
    for no, line in enumerate(lines, 1):
        m = ABBREVIATION.match(line)
        if m:
            if m.group(1) in abbreviations:
                findings.append(f"{doc}:{no}: the abbreviation {m.group(1)} is declared twice")
            abbreviations[m.group(1)] = m.group(2)
    names = "|".join(re.escape(a) for a in sorted(abbreviations, key=len, reverse=True))
    file_part = r"`(?P<path>[^`\s]+\.[A-Za-z]+)`" + (rf"|(?P<abbr>\b(?:{names})\b)" if names else "")
    citation = re.compile(
        rf"(?:{file_part}):\s+`(?P<first>[^`]+)`(?:\s*›\s*`(?P<second>[^`]+)`)?(?P<comment>\s*\(comment\))?")
    # Anything that looks like a citation: a word, a colon, then a backtick. A word that isn't a
    # declared abbreviation fails, so a misspelt or undeclared one can't drop its citation.
    lookalike = re.compile(r"(?<![\w`])([A-Za-z][\w-]*):(\s*)`([^`]*)`(:?)")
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
        for m in lookalike.finditer(line):
            if line.count("`", 0, m.start()) % 2:
                continue  # the word is inside a backticked string (`func f(label:`)
            word, space, inner, colon = m.groups()
            if colon and re.fullmatch(r"[^`\s]+\.[A-Za-z]+", inner):
                continue  # `word: `path`: …`: the path starts a citation of its own
            if word not in abbreviations:
                findings.append(f"{doc}:{no}: `{word}:` before a backtick is not a declared abbreviation: "
                                "declare it, or reword so no colon stands before the backtick")
            elif not space:
                findings.append(f"{doc}:{no}: `{word}:` needs a space before its token")
        for m in citation.finditer(line):
            if m.group("path"):
                path = m.group("path")
                if path not in tracked:
                    findings.append(f"{doc}:{no}: `{path}` is not a tracked file")
                    continue
            else:
                path = abbreviations[m.group("abbr")]
            scope, token = (m.group("first"), m.group("second")) if m.group("second") else (None, m.group("first"))
            citations.append(Citation(doc, no, path, scope, token, bool(m.group("comment"))))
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
        span = body_span(text, skip_parameters(text, decls[0].end()))
        if span is None:
            return [], f"{where}: `{c.scope}` in `{c.file}` has no body; a scope needs one"
        lo, hi = span
        label = f"{c.file} › {c.scope}"
    hits = occurrences(text, c.token, lo, hi)
    if not c.comment:
        hits = [h for h in hits if not comment_line(text, h)]
    if len(hits) != 1:
        if not c.comment:
            label += "'s code"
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


def check(root: Path, show_lines: bool = False, required: tuple[str, ...] = REQUIRED) -> tuple[list[str], int, int]:
    """Findings, documents checked, citations checked."""
    files = tracked_files(root)
    tracked = set(files)
    findings: list[str] = []
    docs = []
    for rel in files:
        if not rel.startswith(DOC_TREE):
            continue
        text = read(root, rel)
        if text is None:
            if rel in required:
                findings.append(f"{rel}: a required document can't be read as UTF-8")
            continue
        if any(l.strip().lstrip("\ufeff") == MARKER for l in text.splitlines()):
            docs.append((rel, text))
        elif rel in required:
            findings.append(f"{rel}: a required document has no `{MARKER}` line")
    for rel in required:
        if rel not in tracked:
            findings.append(f"{rel}: a required document is not a tracked file")
    if not docs:
        findings.append("no checked document: nothing was checked")
    counted = 0
    suites = statics = None
    cache: dict[str, str | None] = {}
    for rel, text in docs:
        citations, parse_findings, backticked = parse(rel, text, tracked)
        findings += parse_findings
        if not citations:
            findings.append(f"{rel}: a checked document with no citation")
        counted += len(citations)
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
    return findings, len(docs), counted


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
            "        // for command in owes { owe(command) }\n"
            "        let brace = \"}\"\n"
            "        dropStaging()\n"
            "    }\n"
            "    func commit() {\n"
            "        dropStaging()\n"
            "        for command in owes { owe(command) }\n"
            "    }\n"
            "}\n"
            "protocol Port {\n"
            "    func notify(_ x: Int)\n"
            "}\n"
            "func braced()\n"
            "{\n"
            "    callBraced()\n"
            "}\n"
            "func notified(_ f: () -> Void = {}) {\n"
            "    callNotify()\n"
            "}\n", encoding="utf-8")
        (root / "Tests/MT/FlowTests.swift").write_text("struct FlowCommitTests {}\n", encoding="utf-8")
        # ci-prose: fixtures begin
        doc = root / "Notes/design/index.md"
        head = MARKER + "\n- **Flow** `Sources/M/Flow.swift`\n\n"

        def run(body: str, header: str | None = None) -> list[str]:
            doc.write_text((head if header is None else header) + body, encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            return check(root, required=("Notes/design/index.md",))[0]

        expect("unique token", run("| F1 | Flow: `for command in owes` | `FlowCommitTests` |\n"), [])
        expect("scoped token", run("Flow: `settle` › `dropStaging()`\n"), [])
        expect("path citation", run("`Sources/M/Flow.swift`: `func commit()`\n"), [])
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
        expect("undeclared abbreviation", run("Flow: `for command in owes`; Flwo: `rollBack()`\n"),
               ["`Flwo:` before a backtick is not a declared abbreviation"])
        expect("deleted declaration line", run("Flow: `for command in owes`\n", header=MARKER + "\n\n"),
               ["`Flow:` before a backtick", "no citation"])
        expect("no space before the token", run("Flow: `for command in owes`; Flow:`rollBack()`\n"), ["needs a space"])
        expect("a label inside a backticked token", run("Flow: `settle` › `dropStaging()`; the `owes:` list and the `then` list\n"), [])
        expect("a brace on its own line", run("Flow: `braced` › `callBraced()`\n"), [])
        expect("prose before a path citation", run("its stop: `Sources/M/Flow.swift`: `for command in owes`\n"), [])
        expect("abbreviation declared twice", run("Flow: `for command in owes`\n", header=head + "- **Flow** `Sources/M/Flow.swift`\n"),
               ["declared twice"])
        expect("a hit in a comment doesn't count", run("Flow: `settle` › `owe(command)`\n"), ["occurs 0 times in Sources/M/Flow.swift › settle's code"])
        expect("a comment citation counts it", run("Flow: `a link body's writes stay` (comment)\n"), [])
        expect("an uncommented comment citation", run("Flow: `a link body's writes stay`\n"), ["occurs 0 times"])
        expect("a scope with no body", run("Flow: `func notify` › `callNotify()`\n"), ["has no body"])
        expect("a closure default doesn't end the scope", run("Flow: `notified` › `callNotify()`\n"), [])
        expect("unmarked required document", run("Flow: `for command in owes`\n", header="- **Flow** `Sources/M/Flow.swift`\n"),
               ["has no `<!-- citations: checked -->` line", "no checked document"])
        doc.write_bytes(b"\xff\xfe" + MARKER.encode())
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        expect("unreadable required document", check(root, required=("Notes/design/index.md",))[0],
               ["can't be read", "no checked document"])
        doc.unlink()
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        expect("missing required document", check(root, required=("Notes/design/index.md",))[0],
               ["not a tracked file", "no checked document"])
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
    if rest:
        root = Path(rest[0])
    else:
        top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, encoding="utf-8")
        if top.returncode != 0:
            print("check-citations: not inside a git checkout")
            return 2
        root = Path(top.stdout.strip())
    findings, docs, citations = check(root, show_lines=show)
    for f in findings:
        print(f)
    if findings:
        print(f"check-citations: {len(findings)} problem(s) in {docs} document(s), {citations} citation(s); "
              "a token must occur once in its file's code or its scope")
        return 1
    print(f"check-citations: ok, {docs} document(s), {citations} citation(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
