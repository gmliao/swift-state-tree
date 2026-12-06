#!/usr/bin/env python3
"""No generic machine or actor on the turn core, except the listed ones (#1097 §8.1 item 4).

The turn core's step path is `@inlinable` and is specialized only where the actor's type is
concrete; a generic machine or actor declared in one module and instantiated from another runs the
generic copy, several times slower per step, with no error (`TurnDiagnostics`). The compiler can't
see it: the declaring module doesn't know where its users instantiate it. Until a macro that writes
the conformance can reject a generic clause (#954, D25), this lint reads the sources.

It finds every type declared with a generic clause (`struct Name<...>`, `actor Name<...>`, ...)
that conforms to `TurnMachine` or `TurnActor`, on its declaration or on an extension (the
inheritance clause, before any `where`). Scope: Swift files under Sources/ and Tests/. Comments
and string literals are ignored; a declaration whose header spans several lines is read as one.
The core's own `<M: TurnMachine>` helpers (`Turn`, `Runtime`, `ReleasedWait`, ...) aren't
conformers: they are constrained on a machine.

The allow-list below is exact: a conformer not on it fails, and so does an entry that no
conformer matches any more (a stale entry would let a later one back in). Each entry names its
reason and when it goes.

Usage: scripts/check-turns-generic-machines.py [--self-test] [repo root]
"""
import re
import sys
import tempfile
from pathlib import Path

SCOPE = ["Sources", "Tests"]
PROTOCOLS = {"TurnMachine", "TurnActor"}

# (file, type) -> reason
ALLOWED = {
    ("Sources/SwiftStateTree/Runtime/KeeperMachine.swift", "KeeperModel"): "#1097 PR C erases them",
    ("Sources/SwiftStateTree/Runtime/LiveLandTurns.swift", "LiveLandTurns"): "#1097 PR C erases them",
    ("Tests/SwiftStateTurnsTests/Support/OrderModel.swift", "OrderModel"):
        "the turn core's own generic test machine, which tests the core, not an adopter",
    ("Tests/SwiftStateTurnsTests/GeneratedOrderTests.swift", "OrderActor"):
        "the turn core's own generic test machine, which tests the core, not an adopter",
}

DECL = re.compile(r"\b(actor|struct|class|enum|extension)\s+([A-Za-z_][A-Za-z0-9_.]*)\s*(<)?")


def strip(text: str) -> str:
    """The source with comments and string literals blanked (newlines kept)."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            i = j
        elif text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif c == '"':
            if text.startswith('"""', i):
                j = text.find('"""', i + 3)
                j = n if j < 0 else j + 3
            else:
                j = i + 1
                while j < n and text[j] not in '"\n':
                    j += 2 if text[j] == "\\" else 1
                j += 1
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def header(text: str, start: int) -> str:
    """From a declaration's keyword to its opening brace."""
    j = text.find("{", start)
    return text[start:] if j < 0 else text[start:j]


def inherits(head: str) -> set[str]:
    """The protocol names of a header's inheritance clause, before any `where`."""
    # Drop the generic clause, keeping nested brackets balanced.
    depth, k, colon = 0, 0, -1
    for k, ch in enumerate(head):
        if ch == "<":
            depth += 1
        elif ch == ">":
            depth -= 1
        elif ch == ":" and depth == 0:
            colon = k
            break
    if colon < 0:
        return set()
    clause = re.split(r"\bwhere\b", head[colon + 1:])[0]
    return set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", clause))


def scan(root: Path) -> list[tuple[str, str, int]]:
    """Every generic conformer: (file, type, line)."""
    files = [p for s in SCOPE for p in sorted((root / s).rglob("*.swift")) if "/.build" not in str(p)]
    sources = {p: strip(p.read_text(encoding="utf-8")) for p in files}
    generic, conforms = set(), []
    for p, text in sources.items():
        for m in DECL.finditer(text):
            kind, name, bracket = m.group(1), m.group(2).split(".")[-1], m.group(3)
            if kind != "extension" and bracket:
                generic.add(name)
            head = header(text, m.start())
            if inherits(head) & PROTOCOLS:
                rel = str(p.relative_to(root))
                conforms.append((rel, name, text.count("\n", 0, m.start()) + 1, kind != "extension" and bool(bracket)))
    return [(f, t, line) for f, t, line, declared_generic in conforms if declared_generic or t in generic]


def check(root: Path) -> list[str]:
    found = scan(root)
    findings = []
    for f, t, line in found:
        if (f, t) not in ALLOWED:
            findings.append(f"{f}:{line}: generic {t} conforms to TurnMachine or TurnActor; erase its types at the "
                            "machine's edge (a table of operations, `any P` with `P: PlainData`), or list it with a reason")
    seen = {(f, t) for f, t, _ in found}
    for (f, t), reason in ALLOWED.items():
        if (f, t) not in seen:
            findings.append(f"{f}: allow-list entry {t} ({reason}) matches no generic conformer; remove it")
    return findings


def self_test() -> int:
    cases = {
        "Sources/A/Generic.swift": ("actor Room<S: Sendable>: TurnActor {\n}\n", 1),
        "Sources/A/Ext.swift": ("struct M<S> {}\n// extension N: TurnMachine {}\nextension M: TurnMachine {\n}\n", 1),
        "Sources/A/Where.swift": ("struct W<S> {}\nextension W: Equatable where S: TurnMachine {}\n", 0),
        "Sources/A/Concrete.swift": ("actor C: TurnActor {}\nstruct T<M: TurnMachine> {}\n", 0),
        "Sources/A/Multi.swift": ("public actor Multi<\n  S: Sendable\n>:\n  TurnActor\n{\n}\n", 1),
        "Sources/A/Str.swift": ('let s = "actor Q<X>: TurnActor {"\n', 0),
    }
    failures = 0
    for path, (text, expected) in cases.items():
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / path).parent.mkdir(parents=True)
            (root / path).write_text(text, encoding="utf-8")
            (root / "Tests").mkdir()
            got = len(scan(root))
            if got != expected:
                print(f"self-test: {path}: expected {expected} conformer(s), found {got}")
                failures += 1
    print("check-turns-generic-machines: self-test", "failed" if failures else "passed")
    return 1 if failures else 0


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--self-test":
        return self_test()
    root = Path(args[0] if args else Path(__file__).resolve().parent.parent)
    findings = check(root)
    for f in findings:
        print(f)
    if findings:
        print(f"check-turns-generic-machines: FAILED ({len(findings)})")
        return 1
    print(f"check-turns-generic-machines: passed ({len(ALLOWED)} listed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
