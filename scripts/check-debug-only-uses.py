#!/usr/bin/env python3
"""A declaration that exists only in debug builds, used from code that release builds compile.

A member, function or type declared only inside `#if DEBUG` is missing from a release build, so
code outside `#if DEBUG` that names it compiles in debug and fails in release. The Mac's local
loop builds tests in debug only, so nothing before a release build sees it (#1711:
`supersedeRefusalForHarness` from an unguarded test extension; #1700: `traceActionsEnded` called
after an `#endif` in Sources).

What counts:
  declared  a `func`, `var`, `let`, `case`, `enum`, `struct`, `class`, `actor`, `protocol` or
            `typealias` at member or file level (not inside a function body) whose every such
            declaration is inside a DEBUG region. Sources declarations reach every file; a test
            file's reach its own test target.
  shadowed  a name that also appears outside a DEBUG region as any declaration (a local, at any
            depth), a parameter or argument label (`name:` in a signature), or a `case` list
            member is not DEBUG-only by this check.
  a use     the name as a word on a code line outside a DEBUG region, `//` comments and
            one-line string literals stripped, unless it is followed by `:` (a label) or the file
            declares the name itself outside a DEBUG region (a local of the same name).

A DEBUG region is the `#if DEBUG` (or `#if DEBUG && …`, `#elseif DEBUG`) branch and the `#else`
of an `#if !DEBUG`, nested blocks included.

Limit: textual, so it only warns before the real gate, a release `--build-tests` (on the mini or
CI) before a review's GO. A use it can't resolve (a same-named member of another type) is
listed in the baseline with a reason.

The baseline has one `<file> <name>  # <reason>` line per reviewed exception: a hit it doesn't
list fails, and so does a line that matches no hit.

Usage: scripts/check-debug-only-uses.py [--self-test] [repo root]
"""

import io
import pathlib
import re
import sys
import tempfile

BASELINE = "scripts/debug-only-uses-baseline.txt"
STRING = re.compile(r'"(?:\\.|[^"\\])*"')
DECL = re.compile(
    r"\b(?:func|var|let|case|enum|struct|class|actor|protocol|typealias)\s+`?([A-Za-z_][A-Za-z0-9_]*)")
CASE_LIST = re.compile(r"\bcase\s+([^(={}:]*)")
BINDING = re.compile(r"(?:\bfor\s+(?:case\s+(?:let|var)\s+)?|\{\s*)\(?([A-Za-z_][A-Za-z0-9_, ]*)\)?\s+in\b")
LABEL = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*:(?!:)")
TYPE_OPENER = re.compile(r"\b(struct|class|enum|extension|actor|protocol)\b")
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def debug_flags(lines):
    """Per line: whether it sits in a DEBUG region (the directive lines themselves count as not)."""
    stack, out = [], []
    for line in lines:
        t = line.strip()
        cut = t.find("//")
        t = t if cut < 0 else t[:cut].strip()
        if t.startswith("#if "):
            cond = t[4:].strip()
            stack.append([cond, False])
            out.append(False)
            continue
        if t.startswith("#elseif ") and stack:
            stack[-1] = [t[8:].strip(), False]
            out.append(False)
            continue
        if t.startswith("#else") and stack:
            stack[-1][1] = True
            out.append(False)
            continue
        if t.startswith("#endif") and stack:
            stack.pop()
            out.append(False)
            continue
        out.append(any(is_debug(cond, in_else) for cond, in_else in stack))
    return out


def is_debug(cond: str, in_else: bool) -> bool:
    positive = re.match(r"^DEBUG\b(\s*&&.*)?$", cond) is not None
    negative = re.match(r"^!\s*DEBUG\s*$", cond) is not None
    return positive if not in_else else negative


def member_level(code):
    """Per line: whether a declaration on it is at file or member level (not in a body)."""
    stack, out = [], []
    for line in code:
        out.append(all(kind == "type" for kind in stack))
        kind = "type" if TYPE_OPENER.search(line) else "body"
        for ch in line:
            if ch == "{":
                stack.append(kind)
                kind = "body"
            elif ch == "}" and stack:
                stack.pop()
    return out


def read(root: pathlib.Path, path: pathlib.Path):
    lines = path.read_text(encoding="utf-8").splitlines()
    code = [code_of(line) for line in lines]
    return code, debug_flags(lines), member_level(code)


def unguarded_names(code, debug):
    """Names a file declares, labels or lists as cases outside a DEBUG region."""
    names = set()
    for line, d in zip(code, debug):
        if d:
            continue
        names.update(m.group(1) for m in DECL.finditer(line))
        names.update(m.group(1) for m in LABEL.finditer(line))
        for case in CASE_LIST.finditer(line):
            names.update(WORD.findall(case.group(1)))
        for binding in BINDING.finditer(line):
            names.update(WORD.findall(binding.group(1)))
    return names


def target_of(relative: str) -> str:
    parts = relative.split("/")
    return "Sources" if parts[0] == "Sources" else "/".join(parts[:2])


def hits(root: pathlib.Path):
    files = {}
    for top in ("Sources", "Tests"):
        for path in sorted((root / top).rglob("*.swift")) if (root / top).is_dir() else []:
            files[path.relative_to(root).as_posix()] = read(root, path)
    guarded, unguarded = {}, {}
    for relative, (code, debug, member) in files.items():
        scope = target_of(relative)
        unguarded.setdefault(scope, set()).update(unguarded_names(code, debug))
        for line, d, m in zip(code, debug, member):
            if d and m:
                for match in DECL.finditer(line):
                    guarded.setdefault(scope, set()).add(match.group(1))
    only = {scope: names - unguarded.get(scope, set()) - unguarded.get("Sources", set())
            for scope, names in guarded.items()}
    found = []
    for relative, (code, debug, _) in files.items():
        scope = target_of(relative)
        names = only.get("Sources", set()) | (only.get(scope, set()) if scope != "Sources" else set())
        if not names:
            continue
        own = unguarded_names(code, debug)
        for number, (line, d) in enumerate(zip(code, debug), start=1):
            if d:
                continue
            for match in WORD.finditer(line):
                name = match.group(0)
                if name not in names or name in own:
                    continue
                if re.match(r"\s*:(?!:)", line[match.end():]):
                    continue
                found.append((relative, number, name))
    return found


def check(root: pathlib.Path, out=sys.stdout) -> int:
    baseline_path = root / BASELINE
    allowed = {}
    if baseline_path.exists():
        for raw in baseline_path.read_text(encoding="utf-8").splitlines():
            entry = raw.split("#", 1)[0].split()
            if not entry:
                continue
            if len(entry) != 2 or "#" not in raw:
                print(f"{BASELINE}: malformed line (want `<file> <name>  # <reason>`): {raw}", file=out)
                return 1
            allowed[(entry[0], entry[1])] = False
    rc = 0
    for relative, number, name in hits(root):
        if (relative, name) in allowed:
            allowed[(relative, name)] = True
            continue
        print(f"{relative}:{number}: `{name}` is declared only under #if DEBUG, used outside it"
              " (a release build fails): declare it in both configurations, or guard this use", file=out)
        rc = 1
    for (relative, name), used in allowed.items():
        if not used:
            print(f"{BASELINE}: `{relative} {name}` matches no use: remove the line", file=out)
            rc = 1
    return rc


GUARDED = """struct Adapter {
    #if DEBUG
    var refusalForHarness: Int?
    func traceEnded() {}
    #endif
    func run() {
        BODY
    }
}
"""


def self_test() -> int:
    def src(body, extra=""):
        return {"Sources/M/Adapter.swift": GUARDED.replace("BODY", body) + extra}

    cases = [
        ("a guarded func called after its #endif (#1700)", src("traceEnded()"), "", 1),
        ("the call guarded", src("#if DEBUG\n        traceEnded()\n        #endif"), "", 0),
        ("a guarded var read unguarded (#1711)", src("_ = refusalForHarness == nil"), "", 1),
        ("the #else of #if DEBUG is release code", src("#if DEBUG\n        #else\n        traceEnded()\n        #endif"), "", 1),
        ("the #else of #if !DEBUG is debug code", src("#if !DEBUG\n        #else\n        traceEnded()\n        #endif"), "", 0),
        ("#if DEBUG && X is debug code", src("#if DEBUG && canImport(Foundation)\n        traceEnded()\n        #endif"), "", 0),
        ("a nested #if inside DEBUG is debug code", src("#if DEBUG\n        #if os(Linux)\n        traceEnded()\n        #endif\n        #endif"), "", 0),
        ("an argument label of the same name", src("call(refusalForHarness: 1)"), "", 0),
        ("a parameter of the same name elsewhere", src("_ = 1", "func f(traceEnded: Int) { _ = traceEnded }\n"), "", 0),
        ("an unguarded enum case of the same name", src("_ = 1", "enum E { case a, traceEnded }\n"), "", 0),
        ("a local of the same name in the using file", {
            "Sources/M/Adapter.swift": GUARDED.replace("BODY", "_ = 1"),
            "Tests/T/Row.swift": "func row() { let traceEnded = 1; _ = traceEnded }\n"}, "", 0),
        ("an unguarded test extension using the hook (#1711)", {
            "Sources/M/Adapter.swift": GUARDED.replace("BODY", "_ = 1"),
            "Tests/T/Row.swift": "extension Adapter {\n    func refuse() { refusalForHarness = 1 }\n}\n"}, "", 1),
        ("the test extension guarded", {
            "Sources/M/Adapter.swift": GUARDED.replace("BODY", "_ = 1"),
            "Tests/T/Row.swift": "#if DEBUG\nextension Adapter {\n    func refuse() { refusalForHarness = 1 }\n}\n#endif\n"}, "", 0),
        ("a test target's DEBUG-only helper used unguarded in its target", {
            "Tests/T/Support.swift": "#if DEBUG\nfunc helperForTesting() {}\n#endif\n",
            "Tests/T/Row.swift": "func row() { helperForTesting() }\n"}, "", 1),
        ("a test helper's name in another target is not its use", {
            "Tests/T/Support.swift": "#if DEBUG\nfunc helperForTesting() {}\n#endif\n",
            "Tests/U/Row.swift": "func row() { helperForTesting() }\n"}, "", 0),
        ("a local inside a guarded body is not a declaration", src("_ = scratch", "#if DEBUG\nfunc g() { let scratch = 1; _ = scratch }\n#endif\nlet scratch = 2\n"), "", 0),
        ("a #if DEBUG line with a trailing comment", src("#if DEBUG  // debug only\n        traceEnded()\n        #endif"), "", 0),
        ("a for-in binding of the same name", src("for traceEnded in [1] { _ = traceEnded }"), "", 0),
        ("a closure parameter of the same name", src("_ = [1].map { traceEnded in traceEnded }"), "", 0),
        ("comments and strings aren't code", src('// traceEnded()\n        _ = "traceEnded()"'), "", 0),
        ("a baselined use", src("traceEnded()"), "Sources/M/Adapter.swift traceEnded  # reviewed\n", 0),
        ("a baseline line with no use", src("_ = 1"), "Sources/M/Adapter.swift traceEnded  # reviewed\n", 1),
        ("a baseline line without a reason", src("traceEnded()"), "Sources/M/Adapter.swift traceEnded\n", 1),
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
    print(f"check-debug-only-uses self-test: {len(cases)} cases passed")
    return 0


def main(args) -> int:
    if args and args[0] == "--self-test":
        return self_test()
    root = pathlib.Path(args[0] if args else ".").resolve()
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
