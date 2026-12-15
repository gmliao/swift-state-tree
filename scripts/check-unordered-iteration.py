#!/usr/bin/env python3
"""No unexplained iteration of a Dictionary or Set on the framework's output paths (#1580).

A stdlib Dictionary or Set iterates in an order that follows the process's hash seed. Where that
order reaches the wire (the recipients of a sync, the order sessions are closed or joins failed),
two processes given the same inputs send different frames (#1105). The census on #1580 found
every such iteration in the output-path files with the compiler; this lint keeps the next one
from coming in unexplained.

Rule: in a scope file, every iteration of a name declared as a Dictionary or Set either reads
`.sorted(` or `.sorted {` on the same line, or carries `// unordered: <tag>` on that line, with a tag from:

  sorted-after                        the result is sorted before anything reads its order
  into-set-or-dict                    the result goes into a Set or a Dictionary
  count-contains                      only a count, an emptiness or a membership is read
  per-session-bookkeeping             each element's work touches only that element's own state
  concurrent-order-not-observable     the elements' work runs concurrently, so the wire order is
                                      the scheduler's whatever the iteration order

A tag outside the set fails, and so does a tag on a line with no iteration (a stale tag would
let a later site in unexplained).

An iteration is `for … in <name>` (also `<name>.keys`, `.values`, `Array(<name>…)`), or a call of
map, compactMap, flatMap, filter, forEach, reduce, first(where:), contains(where:), allSatisfy,
min, max, mapValues, enumerated, lazy or a `.keys`/`.values` read on `<name>`. The names are the
properties, locals and parameters declared anywhere in Sources/SwiftStateTreeTransport with a
dictionary type (`[K: V]`, `Dictionary<`), a Set type (`Set<`), or an initializer of one (`[:]`,
`Set(`, `Dictionary(`).

Known limits of the source scan: the names are matched by spelling, not by type, so an array that
shares a name with a dictionary elsewhere in the module is read as one (tag it, or rename it); a
dictionary reached through a call's result, a type inferred from a function's return, or an
iteration split across lines is missed; comments and one-line string literals are ignored, a
block comment is read as code. A SwiftSyntax version would close them.

Files still being rewritten by another change are listed in PENDING with their reason: they are
skipped, by name, until that change merges; an entry for a file that doesn't exist fails.

Usage: scripts/check-unordered-iteration.py [--self-test] [repo root]
"""

import pathlib
import re
import sys
import tempfile

MODULE = "Sources/SwiftStateTreeTransport"
SCOPE = [
    "TransportAdapter*.swift",
    "AdapterMachine*.swift",
    "MembershipCoordinator.swift",
    "SyncPlanning.swift",
    "SyncPhaseTypes.swift",
    "RowEntryPlan.swift",
    "OutboundWriter.swift",
    "PendingEventManager.swift",
    "LandRouter.swift",
    "WebSocketTransport.swift",
]
_REWRITE = "until #546 2c/2d merge: that change rewrites this file; its sites are tagged or fixed after"
PENDING = {
    "TransportAdapter.swift": _REWRITE,
    "TransportAdapter+Flows.swift": _REWRITE,
    "AdapterMachine.swift": _REWRITE,
    "AdapterMachine+Membership.swift": _REWRITE,
    "AdapterMachine+Lag.swift": _REWRITE,
    "LandRouter.swift": _REWRITE,
}
TAGS = {
    "sorted-after",
    "into-set-or-dict",
    "count-contains",
    "per-session-bookkeeping",
    "concurrent-order-not-observable",
}

STRING = re.compile(r'"(?:\\.|[^"\\])*"')
SORTED = re.compile(r"\.sorted\s*[({]")
TAG = re.compile(r"//\s*unordered:\s*([\w-]*)")
UNORDERED_TYPE = r"(?:\[\s*[\w.]+(?:<[\w.,\s]*>)?\s*:\s*[\w.\[\]<>?,\s]+?\]|Dictionary<|\bSet<)"
DECL_TYPED = re.compile(r"\b(?:var|let)\s+(\w+)\s*:\s*(?:\w+\.)?" + UNORDERED_TYPE)
DECL_INIT = re.compile(r"\b(?:var|let)\s+(\w+)\s*=\s*(?:\[:\]|Set\(|Set<|Dictionary\(|Dictionary<|\[[\w.]+\s*:\s*[\w.\[\]]+\]\(\))")
PARAM = re.compile(r"[(,]\s*(?:\w+\s+)?(\w+)\s*:\s*(?:inout\s+)?" + UNORDERED_TYPE)
# A name the scanned file itself declares as an array (`name: [T]`) or binds with `let`/`var`
# to something that isn't a dictionary or Set is that file's own (a local `entries` beside a
# module's `entries: [K: V]`).
ORDERED_TYPED = re.compile(r"(?:\b(?:var|let)\s+|[(,]\s*(?:\w+\s+)?|^\s*(?:\w+\s+)?)(\w+)\s*:\s*\[[\w.<>?]+\](?!\s*:)")
BOUND = re.compile(r"\b(?:var|let)\s+(\w+)\s*=")
CALLS = (r"map|compactMap|flatMap|filter|forEach|reduce|first\(where|contains\(where|allSatisfy"
         r"|min|max|mapValues|enumerated|lazy|keys|values")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def declared_names(texts) -> set:
    names = set()
    for text in texts:
        for line in text.splitlines():
            code = code_of(line)
            if SORTED.search(code):
                continue
            for rx in (DECL_TYPED, DECL_INIT, PARAM):
                names.update(m.group(1) for m in rx.finditer(code))
    return names - set(CALLS.replace("\\(", "(").replace("(where", "").split("|"))


def own_ordered_names(text: str) -> set:
    """Names this file declares as arrays, or binds to a non-dictionary, non-Set value."""
    ordered, unordered = set(), set()
    for line in text.splitlines():
        code = code_of(line)
        ordered.update(m.group(1) for m in ORDERED_TYPED.finditer(code))
        ordered.update(m.group(1) for m in BOUND.finditer(code))
        if SORTED.search(code):
            continue
        for rx in (DECL_TYPED, DECL_INIT, PARAM):
            unordered.update(m.group(1) for m in rx.finditer(code))
    return ordered - unordered


def iterates(code: str, names: set) -> bool:
    for m in re.finditer(r"\bfor\b[^{]*?\bin\s+(.+?)\s*(?:\bwhere\b|\{|$)", code):
        expr = m.group(1)
        idents = re.findall(r"\b\w+\b", expr)
        if any(i in names for i in idents):
            return True
    for m in re.finditer(r"\b(\w+)\??\.(" + CALLS + r")\b", code):
        if m.group(1) in names:
            return True
    return False


def scan(text: str, names: set):
    """(untagged iteration lines, lines whose tag is outside the set or on no iteration)."""
    untagged, bad = [], []
    names = names - own_ordered_names(text)
    for i, line in enumerate(text.splitlines(), 1):
        code = code_of(line)
        tag = TAG.search(line)
        hit = iterates(code, names) and not SORTED.search(code)
        if tag:
            if tag.group(1) not in TAGS or not iterates(code, names):
                bad.append(i)
        elif hit:
            untagged.append(i)
    return untagged, bad


def scope_files(root: pathlib.Path):
    module = root / MODULE
    seen = []
    for pattern in SCOPE:
        for path in sorted(module.glob(pattern)):
            if path not in seen:
                seen.append(path)
    return seen


def check(root: pathlib.Path, out=sys.stdout) -> int:
    module = root / MODULE
    texts = [p.read_text(encoding="utf-8") for p in sorted(module.rglob("*.swift"))]
    names = declared_names(texts)
    failures = 0
    for name in sorted(PENDING):
        if not (module / name).exists():
            print(f"FAIL: PENDING names {MODULE}/{name}, which doesn't exist", file=out)
            failures += 1
    for path in scope_files(root):
        if path.name in PENDING:
            continue
        untagged, bad = scan(path.read_text(encoding="utf-8"), names)
        rel = path.relative_to(root)
        for n in untagged:
            print(f"FAIL: {rel}:{n}: unordered iteration without `.sorted(` or `// unordered: <tag>`", file=out)
        for n in bad:
            print(f"FAIL: {rel}:{n}: `// unordered:` tag outside {sorted(TAGS)} or on no iteration", file=out)
        failures += len(untagged) + len(bad)
    if failures == 0:
        print(f"unordered-iteration: OK ({len(PENDING)} pending file(s) skipped)", file=out)
    return 1 if failures else 0


def self_test() -> int:
    decls = ("var byID: [String: Int] = [:]\nlet seen = Set<Int>()\nvar list: [Int] = []\n"
             "func f(_ m: [Int: String]) {}\n")
    # Body -> (untagged count, bad-tag count).
    cases = {
        "for (k, v) in byID { use(k, v) }\n": (1, 0),
        "for k in byID.keys.sorted() { use(k) }\n": (0, 0),
        "let a = byID.map { $0.key }.sorted(by: <)\n": (0, 0),
        "for x in seen { use(x) } // unordered: count-contains\n": (0, 0),
        "for x in seen { use(x) } // unordered: because\n": (0, 1),
        "for x in list { use(x) }\n": (0, 0),
        "let y = 1 // unordered: sorted-after\n": (0, 1),
        "let n = m.filter { $0.key > 1 }\n": (1, 0),
        "let n = byID.count\n": (0, 0),
        "let s = \"for x in byID\"\n": (0, 0),
        "let first = byID.first(where: { $0.value == 1 })\n": (1, 0),
        "for x in Array(seen) { use(x) }\n": (1, 0),
        # The file's own array shadows a module dictionary of the same name.
        "let byID = items.sorted(by: <)\nfor x in byID { use(x) }\n": (0, 0),
        "let byID = Set(xs).sorted()\nfor x in byID { use(x) }\n": (0, 0),
        "func g(byID: [Int]) { for x in byID { use(x) } }\n": (0, 0),
    }
    failures = 0
    for body, expected in cases.items():
        names = declared_names([decls, body])
        untagged, bad = scan(body, names)
        got = (len(untagged), len(bad))
        if got != expected:
            print(f"self-test FAIL: {body!r}: expected {expected}, got {got}")
            failures += 1
    # A pending entry for a missing file fails; the scope's own files are read.
    with tempfile.TemporaryDirectory() as d:
        root = pathlib.Path(d)
        (root / MODULE).mkdir(parents=True)
        for name in PENDING:
            (root / MODULE / name).write_text("", encoding="utf-8")
        (root / MODULE / "SyncPlanning.swift").write_text(decls + "for k in byID { }\n", encoding="utf-8")
        sink = open("/dev/null", "w", encoding="utf-8")
        if check(root, sink) != 1:
            print("self-test FAIL: an untagged site in a scope file passed")
            failures += 1
        (root / MODULE / "LandRouter.swift").unlink()
        (root / MODULE / "SyncPlanning.swift").write_text(decls, encoding="utf-8")
        if check(root, sink) != 1:
            print("self-test FAIL: a pending entry for a missing file passed")
            failures += 1
        sink.close()
    print("unordered-iteration self-test: " + ("FAIL" if failures else f"OK ({len(cases) + 2} cases)"))
    return 1 if failures else 0


def main(argv) -> int:
    if "--self-test" in argv:
        return self_test()
    args = [a for a in argv[1:] if not a.startswith("--")]
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
