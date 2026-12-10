#!/usr/bin/env python3
"""No generic actor on the turn core, and every machine declared with `@TurnMachine` (#1097 §8.1
item 4, #954 step 2b).

The turn core's step path is `@inlinable` and is specialized only where the actor's type is
concrete; a generic machine or actor declared in one module and instantiated from another runs the
generic copy, several times slower per step, with no error (`TurnDiagnostics`). The compiler can't
see it: the declaring module doesn't know where its users instantiate it. `@TurnMachine` (#954,
D25) refuses a generic machine at compile time; this lint reads the sources for what the macro
can't see: actors, a machine conformance written by hand next to a hand-written
`_turnMachineCheck`, and each use of the macro's opt-out.

Three rules, each with an exact list:
- **generic actors**: every generic type that conforms to `TurnActor`, or to a protocol that refines
  it (transitively), on its declaration or on an extension (the inheritance clause, before any
  `where`). A machine's genericity is `@TurnMachine`'s to refuse, at compile time (#954, D25).
- **the machine macro**: every type that conforms to `TurnMachine`, or to a protocol that refines
  it, in a declaration's or an extension's inheritance clause, carries `@TurnMachine` on its
  declaration. A conformance spelled by hand, without the macro, is a finding: `_turnMachineCheck`
  can be written by hand, so the requirement alone doesn't refuse it. A declaration is matched
  by its own attributes; an extension by the macro'd declaration of the same qualified name in
  the same file. A namesake in another file or nested in another type doesn't cover it.
- **the opt-out**: every generic declaration (or one nested in a generic type) that carries
  `@TurnMachine`, which compiles only with `instantiatedInModule: true`, and every declaration that
  spells that argument. It is the one place the compile-time check takes the author's word, so each
  use is listed with its reason. The rule is structural: a generic declaration with the macro is
  an opt-out whatever its argument's spelling (a trailing comma, a line break).

Each list keys on the file and the full qualified name (`Outer.Inner` for a nested one, not
just `Inner`).

A type is generic when it has a generic clause (`struct Name<...>`,
`actor Name<...>`, ...) or is nested in a type that is generic, on the type's own body or in an
extension of it: `LandKeeper<State>`'s nested types were generic that way. Scope: Swift files under
Sources/, Tests/, Benchmarks/ and Examples/ (the packages in the last two depend on this one by
path; CI builds `Benchmarks/TurnsAdopterProbe` in `scripts/check-turns-inlinable.sh`, and an
`Examples/` package is an adopter's shape). `scripts/lint-turns.sh`'s `machine-file` rule and its
Swift twin read the same four trees; a reader added later should too. Comments and string literals are ignored; a declaration whose header spans
several lines is read as one. The core's own `<M: TurnMachine>` helpers (`Turn`, `Runtime`,
`ReleasedWait`, ...) aren't conformers: they are constrained on a machine, and so is an extension
with only a `where` clause.

Known limits of the source scan: a typealias of `TurnMachine`, `TurnActor` or a refining protocol
named in the inheritance clause; backticked or non-ASCII identifiers;
raw strings (`#"..."#`) and nested interpolation, which the string
blanking can misread; a regex literal with an unbalanced brace inside a generic type, which can
hide a nested generic conformer; a module-qualified extension (`extension Module.Box: TurnMachine`),
which isn't matched to `Box` (a false finding if `Box` carries the macro, or a missed generic actor
if the extension adds `TurnActor`); a protocol refinement written `protocol P where Self: TurnMachine`,
which the machine rule doesn't follow; and between `@TurnMachine` and the declaration's keyword,
attributes and modifier words (`public`, `final`, `nonisolated`, ...) are read, but an attribute
whose arguments nest parentheses there makes the macro unseen. Then a machine that also spells
the conformance is reported as lacking the macro (a false finding), and one that spells no
conformance gives no finding at all: a generic one's opt-out goes unlisted. A SwiftSyntax version
would close them.

The allow-list below is exact: a conformer not on it fails, and so does an entry that no
conformer matches any more (a stale entry would let a later one back in). Each entry names its
reason and when it goes.

The detector's canary (`TurnsUnspecializedCanary`, listed) is generic on purpose. A second check
keeps library code from instantiating it: its name may appear in `Sources/` only in its own file
and in `Sources/KeeperStepBench/` (comments aside; a string literal counts, so a use inside an
interpolation can't hide). Its known limit: a typealias or factory added to the canary's own file,
which the check skips, would let library code reach it under another name (a deliberate bypass);
and `//` inside a string literal (a URL) blanks the rest of that line, so a use after it hides.

Usage: scripts/check-turns-generic-machines.py [--self-test] [repo root]
"""
import re
import sys
import tempfile
from pathlib import Path

SCOPE = ["Sources", "Tests", "Benchmarks", "Examples"]
PROTOCOLS = {"TurnActor"}
MACHINE = {"TurnMachine"}

# (file, type) -> reason: generic actors.
ALLOWED = {
    ("Benchmarks/TurnsAdopterProbe/Sources/ProbeLib/ProbeMachine.swift", "GenericLand"):
        "the adopter probe's subject: a generic actor instantiated from another module, to measure the unspecialized step",
    ("Sources/SwiftStateTurns/TurnsUnspecializedCanary.swift", "TurnsUnspecializedCanary"):
        "the unspecialized-step detector's canary: generic on purpose, never instantiated by library code",
    ("Tests/SwiftStateTurnsTests/GeneratedOrderTests.swift", "OrderActor"):
        "the turn core's own generic test machine, which tests the core, not an adopter",
}

# (file, type) -> reason: machines whose conformance is written by hand.
HAND_WRITTEN = {
    ("Benchmarks/TurnsAdopterProbe/Sources/ProbeLib/ProbeMachine.swift", "ProbeMachine"):
        "the adopter probe's subject: generic and instantiated from another module, which @TurnMachine "
        "refuses and its opt-out would misstate",
    ("Sources/SwiftStateTurns/TurnsUnspecializedCanary.swift", "TurnsUnspecializedCanaryMachine"):
        "the unspecialized-step detector's canary: generic on purpose and instantiated from another "
        "module, which @TurnMachine refuses and its opt-out would misstate",
    ("Tests/SwiftStateTurnsTests/Support/DemoActor.swift", "ClassMachine"):
        "the class-machine stop needs a class, which @TurnMachine refuses: the hand-written backstop",
}

# (file, type) -> reason: machines that take the macro's opt-out.
OPT_OUT = {
    ("Tests/SwiftStateTurnsTests/Support/OrderModel.swift", "OrderModel"):
        "the turn core's own generic test machine, instantiated only in its test target",
}

MACRO_BEFORE = re.compile(
    r"@(?:(?:SwiftStateTurns|SwiftStateTree|SwiftStateTreeNIO)(?:::|\.))?TurnMachine\b(?:\s*\([^)]*\))?"
    r"(?:\s+(?:@[A-Za-z_][A-Za-z0-9_.:]*(?:\s*\([^)]*\))?|[a-z][A-Za-z]*))*\s*$"
)

DECL = re.compile(r"\b(actor|struct|class|enum|extension)\s+([A-Za-z_][A-Za-z0-9_.]*)\s*(<)?")
PROTOCOL_DECL = re.compile(r"\bprotocol\s+([A-Za-z_][A-Za-z0-9_]*)")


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
    """The names of a header's inheritance clause: after its first top-level `:`, before `where`."""
    head = re.split(r"\bwhere\b", head)[0]
    depth, colon = 0, -1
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
    return set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", head[colon + 1:]))


def refining(sources: dict[Path, str], roots: set[str] = PROTOCOLS) -> set[str]:
    """`roots` and every protocol that inherits one of them, transitively."""
    parents = {}
    for text in sources.values():
        for m in PROTOCOL_DECL.finditer(text):
            parents.setdefault(m.group(1), set()).update(inherits(header(text, m.start())))
    found = set(roots)
    while True:
        more = {name for name, inherited in parents.items() if inherited & found} - found
        if not more:
            return found
        found |= more


def declarations(text: str):
    """Each type declaration or extension with its enclosing types: (kind, name, own generic
    clause, enclosing (kind, name, own generic clause) list, position, header)."""
    scope: list = []  # one entry per open brace: a declaration, or None for any other brace
    pending = None  # a declaration whose brace hasn't opened yet: (entry, brace position)
    events = sorted([(m.start(), "decl", m) for m in DECL.finditer(text)]
                    + [(i, ch, None) for i, ch in enumerate(text) if ch in "{}"], key=lambda e: e[0])
    for pos, kind, m in events:
        if kind == "decl":
            head = header(text, m.start())
            entry = (m.group(1), m.group(2), bool(m.group(3)))
            enclosing = [e for e in scope if e is not None]
            yield entry[0], entry[1], entry[2], enclosing, m.start(), head
            pending = (entry, m.start() + len(head))
        elif kind == "{":
            if pending is not None and pending[1] == pos:
                scope.append(pending[0])
            else:
                scope.append(None)
            pending = None
        elif scope:
            scope.pop()


def scan(root: Path) -> list[tuple[str, str, int]]:
    """Every generic conformer: (file, type, line)."""
    files = [p for s in SCOPE for p in sorted((root / s).rglob("*.swift")) if "/.build" not in p.as_posix()]
    sources = {p: strip(p.read_text(encoding="utf-8")) for p in files}
    protocols = refining(sources)
    decls = [(p, d) for p, text in sources.items() for d in declarations(text)]

    generic = generic_types(decls)
    found = []
    for p, (kind, name, own, enclosing, pos, head) in decls:
        if not inherits(head) & protocols:
            continue
        outer = ".".join(e[1] for e in enclosing)
        full = f"{outer}.{name}" if outer else name
        # An extension may name its type qualified (`extension Outer.Inner`): any generic
        # prefix makes it generic.
        if any(prefix in generic for prefix in prefixes(full)):
            found.append((p.relative_to(root).as_posix(), full, sources[p].count("\n", 0, pos) + 1))
    return found


def generic_types(decls) -> set[str]:
    """The qualified names of the generic types. A type is generic when it, or a type it is nested
    in, has a generic clause. Nested names are qualified by the types around them (an extension's
    own name is already qualified), and the set is grown to a fixed point, since an extension can
    nest a type in a generic one declared in another file."""
    generic: set[str] = set()
    while True:
        before = len(generic)
        for _, (kind, name, own, enclosing, _, _) in decls:
            if kind == "extension":
                continue
            outer = ".".join(e[1] for e in enclosing)
            full = f"{outer}.{name}" if outer else name
            if own or any(prefix in generic for prefix in prefixes(outer)):
                generic.add(full)
        if len(generic) == before:
            return generic


def machine_facts(root: Path):
    """The machine rule's reads: every machine conformance without `@TurnMachine` on its type's
    declaration, and every declaration that takes the macro's opt-out, each as (file, qualified
    type, line). A type that conforms only through the macro spells no conformance, so the first
    list doesn't hold it."""
    files = [p for s in SCOPE for p in sorted((root / s).rglob("*.swift")) if "/.build" not in p.as_posix()]
    sources = {p: strip(p.read_text(encoding="utf-8")) for p in files}
    machines = refining(sources, MACHINE)
    decls = [(p, d) for p, text in sources.items() for d in declarations(text)]

    def qualified(kind, name, enclosing):
        outer = ".".join(e[1] for e in enclosing)
        return f"{outer}.{name}" if outer else name

    generic = generic_types(decls)
    # The macro'd declarations, by file and qualified name.
    with_macro: set[tuple[Path, str]] = set()
    opted_out = []
    for p, (kind, name, _, enclosing, pos, _) in decls:
        if kind == "extension":
            continue
        m = MACRO_BEFORE.search(sources[p][:pos])
        if not m:
            continue
        full = qualified(kind, name, enclosing)
        with_macro.add((p, full))
        # Structural: a generic declaration (or one nested in a generic type) that carries the macro
        # has opted out, since the macro refuses it otherwise, whatever its argument's spelling.
        if any(prefix in generic for prefix in prefixes(full)) or re.search(r"\binstantiatedInModule\s*:\s*true\b", m.group(0)):
            opted_out.append((p.relative_to(root).as_posix(), full, sources[p].count("\n", 0, pos) + 1))
    bare = []
    for p, (kind, name, _, enclosing, pos, head) in decls:
        if not inherits(head) & machines:
            continue
        full = qualified(kind, name, enclosing)
        # A declaration is covered by its own attribute; an extension by the macro'd declaration
        # of the same qualified name in its file.
        if (p, full) in with_macro:
            continue
        bare.append((p.relative_to(root).as_posix(), full, sources[p].count("\n", 0, pos) + 1))
    return bare, opted_out


def unmacroed(root: Path) -> list[tuple[str, str, int]]:
    return machine_facts(root)[0]


def prefixes(qualified: str) -> list[str]:
    """`A.B.C` -> `A`, `A.B`, `A.B.C`."""
    parts = [x for x in qualified.split(".") if x]
    return [".".join(parts[:i]) for i in range(1, len(parts) + 1)]


def check(root: Path, allowed: dict[tuple[str, str], str] = ALLOWED,
          hand_written: dict[tuple[str, str], str] = HAND_WRITTEN,
          opt_out: dict[tuple[str, str], str] = OPT_OUT) -> list[str]:
    found = scan(root)
    findings = []
    for f, t, line in found:
        if (f, t) not in allowed:
            findings.append(f"{f}:{line}: generic {t} conforms to TurnActor; erase its types at the "
                            "machine's edge (a table of operations, `any P` with `P: PlainData`), or list it with a reason")
    seen = {(f, t) for f, t, _ in found}
    for (f, t), reason in allowed.items():
        if (f, t) not in seen:
            findings.append(f"{f}: allow-list entry {t} ({reason}) matches no generic conformer; remove it")
    bare, opted_out = machine_facts(root)
    for f, t, line in opted_out:
        if (f, t) not in opt_out:
            findings.append(f"{f}:{line}: {t} takes @TurnMachine(instantiatedInModule: true), which the macro "
                            "can't check; make the machine non-generic, or list it with a reason")
    seen_opt = {(f, t) for f, t, _ in opted_out}
    for (f, t), reason in opt_out.items():
        if (f, t) not in seen_opt:
            findings.append(f"{f}: opt-out entry {t} ({reason}) matches no @TurnMachine(instantiatedInModule: true); remove it")
    for f, t, line in bare:
        if (f, t) not in hand_written:
            findings.append(f"{f}:{line}: {t} conforms to TurnMachine without @TurnMachine; declare it with "
                            "@TurnMachine (#954), which writes the conformance, or list it with a reason")
    seen_bare = {(f, t) for f, t, _ in bare}
    for (f, t), reason in hand_written.items():
        if (f, t) not in seen_bare:
            findings.append(f"{f}: hand-written entry {t} ({reason}) matches no conformance without @TurnMachine; remove it")
    return findings


# The detector's canary is generic on purpose (listed above); only its own file and the bench that
# runs it may name it, so no library code instantiates it.
CANARY = "TurnsUnspecializedCanary"
CANARY_ALLOWED = ("Sources/SwiftStateTurns/TurnsUnspecializedCanary.swift", "Sources/KeeperStepBench/")


def strip_comments(text: str) -> str:
    """Blank `//` and `/* */` comments only. Strings stay: a name inside an interpolation or after
    a raw string is code the string blanking would hide, and a false hit in a literal costs little."""
    out = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", out)


def check_canary_uses(root: Path) -> list[str]:
    findings = []
    for path in sorted((root / "Sources").rglob("*.swift")):
        rel = path.relative_to(root).as_posix()
        if rel == CANARY_ALLOWED[0] or rel.startswith(CANARY_ALLOWED[1]):
            continue
        for number, line in enumerate(strip_comments(path.read_text(encoding="utf-8")).splitlines(), 1):
            if re.search(rf"\b{CANARY}", line):
                findings.append(f"{rel}:{number}: {CANARY} named outside its file and KeeperStepBench; "
                                "it is the detector's canary, never instantiated by library code")
    return findings


def self_test() -> int:
    # Path -> (source, the generic conformers the scan must find).
    cases = {
        "Sources/A/Generic.swift": ("actor Room<S: Sendable>: TurnActor {\n}\n", 1),
        # A generic machine is @TurnMachine's to refuse, not this scan's.
        "Sources/A/Ext.swift": ("struct M<S> {}\n// extension N: TurnActor {}\nextension M: TurnActor {\n}\n", 1),
        "Sources/A/Where.swift": ("struct W<S> {}\nextension W: Equatable where S: TurnMachine {}\n", 0),
        "Sources/A/WhereOnly.swift": ("struct V<S> {}\nextension V where S: TurnMachine {\n  func f() {}\n}\n", 0),
        "Sources/A/Concrete.swift": ("actor C: TurnActor {}\nstruct T<M: TurnMachine> {}\n", 0),
        "Sources/A/Multi.swift": ("public actor Multi<\n  S: Sendable\n>:\n  TurnActor\n{\n}\n", 1),
        "Sources/A/Str.swift": ('let s = "actor Q<X>: TurnActor {"\n', 0),
        # A type nested in a generic one is generic through it (LandKeeper<State>'s nested types).
        "Sources/A/Nested.swift": ("struct Outer<T> {\n  actor Inner: TurnActor {}\n}\n", 1),
        "Sources/A/GenericMachine.swift": ("struct Outer<T> {\n  struct Inner: TurnMachine {}\n}\n", 0),
        "Sources/A/NestedExt.swift": ("struct Box<T> {}\nextension Box {\n  actor Cell: TurnActor {}\n}\n", 1),
        "Sources/A/NestedLater.swift": ("struct Holder<T> {\n  actor Part {}\n}\nextension Holder.Part: TurnActor {}\n", 1),
        "Sources/A/NestedConcrete.swift": ("struct Plain {\n  actor Inner: TurnActor {}\n}\n", 0),
        # A conformance through a protocol that refines TurnMachine or TurnActor, transitively.
        "Sources/A/Refined.swift": ("protocol LandActor: TurnActor {}\nprotocol Deeper: Sendable, LandActor {}\n"
                                    "actor R<T>: Deeper {}\nactor Q: LandActor {}\n", 1),
    }
    # Path -> (source, the machine conformances without @TurnMachine the scan must find).
    macro_cases = {
        "Sources/A/Bare.swift": ("struct M: TurnMachine {}\n", 1),
        "Sources/A/Macro.swift": ("@PlainData\n@TurnMachine\nstruct M {}\n", 0),
        "Sources/A/MacroAndColon.swift": ("@TurnMachine\npackage struct M: TurnMachine {}\n", 0),
        "Sources/A/OptOut.swift": ("@TurnMachine(instantiatedInModule: true)\nstruct M<T> {}\n", 0),
        "Sources/A/Qualified.swift": ("@SwiftStateTurns::TurnMachine\nstruct M: TurnMachine {}\n", 0),
        "Sources/A/Foreign.swift": ("@Other::TurnMachine\nstruct M: TurnMachine {}\n", 1),
        "Sources/A/ExtBare.swift": ("struct M {}\nextension M: TurnMachine {}\n", 1),
        "Sources/A/ExtMacro.swift": ("@TurnMachine\nstruct M {}\nextension M: Equatable {}\n", 0),
        "Sources/A/Commented.swift": ("// @TurnMachine\nstruct M: TurnMachine {}\n", 1),
        "Sources/A/RefinedMachine.swift": ("protocol Host: TurnMachine {}\nstruct H: Host {}\n", 1),
        "Sources/A/RefinedMacro.swift": ("protocol Host: TurnMachine {}\n@TurnMachine\nstruct H: Host {}\n", 0),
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
    for path, (text, expected) in macro_cases.items():
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / path).parent.mkdir(parents=True)
            (root / path).write_text(text, encoding="utf-8")
            (root / "Tests").mkdir()
            got = len(unmacroed(root))
            if got != expected:
                print(f"self-test: {path}: expected {expected} machine(s) without @TurnMachine, found {got}")
                failures += 1
    # The allow-list's two failures: an unlisted conformer, and an entry that matches nothing.
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "Sources/A").mkdir(parents=True)
        (root / "Tests").mkdir()
        (root / "Sources/A/Room.swift").write_text("actor Room<S>: TurnActor {}\n", encoding="utf-8")
        listed = {("Sources/A/Room.swift", "Room"): "a reason"}
        if check(root, listed, {}, {}):
            print("self-test: a listed conformer still fails")
            failures += 1
        unlisted = check(root, {}, {}, {})
        if len(unlisted) != 1 or "generic Room conforms" not in unlisted[0]:
            print(f"self-test: an unlisted conformer: expected one finding, got {unlisted}")
            failures += 1
        stale = check(root, {**listed, ("Sources/A/Gone.swift", "Gone"): "a reason"}, {}, {})
        if len(stale) != 1 or "matches no generic conformer" not in stale[0]:
            print(f"self-test: a stale entry: expected one finding, got {stale}")
            failures += 1
    # The machine rule's list outcomes, and its two collisions: a macro'd namesake in another file
    # or nested in another type doesn't cover a hand-written conformance.
    def tree(files: dict[str, str]):
        d = tempfile.TemporaryDirectory()
        root = Path(d.name)
        (root / "Tests").mkdir()
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text, encoding="utf-8")
        return d, root

    def expect(name: str, got: list[str], count: int, needle: str = "") -> int:
        if len(got) != count or (needle and needle not in got[0]):
            print(f"self-test: {name}: expected {count} finding(s){' with ' + repr(needle) if needle else ''}, got {got}")
            return 1
        return 0

    d, root = tree({"Sources/A/Bare.swift": "struct M: TurnMachine {\n  static func _turnMachineCheck() {}\n}\n"})
    entry = {("Sources/A/Bare.swift", "M"): "a reason"}
    failures += expect("a listed hand-written machine", check(root, {}, entry, {}), 0)
    failures += expect("an unlisted hand-written machine", check(root, {}, {}, {}), 1, "conforms to TurnMachine without @TurnMachine")
    failures += expect("a stale hand-written entry",
                       check(root, {}, {**entry, ("Sources/A/Gone.swift", "Gone"): "a reason"}, {}), 1,
                       "matches no conformance without @TurnMachine")
    d.cleanup()
    d, root = tree({"Sources/A/Macro.swift": "@TurnMachine\nstruct Room {}\n",
                    "Tests/B/Other.swift": "struct Room: TurnMachine {}\n"})
    failures += expect("a macro'd namesake in another file", check(root, {}, {}, {}), 1, "Tests/B/Other.swift:1: Room conforms")
    d.cleanup()
    d, root = tree({"Sources/A/Nested.swift": "enum A {\n  @TurnMachine\n  struct Model {}\n}\nenum B {\n  struct Model: TurnMachine {}\n}\n"})
    failures += expect("a macro'd namesake nested in another type", check(root, {}, {}, {}), 1, "B.Model conforms")
    failures += expect("a nested conformer listed by its qualified name",
                       check(root, {}, {("Sources/A/Nested.swift", "B.Model"): "a reason"}, {}), 0)
    d.cleanup()
    d, root = tree({"Sources/A/Ext.swift": "@TurnMachine\nstruct M {}\nextension M: TurnMachine {}\n",
                    "Sources/A/Elsewhere.swift": "extension M: TurnMachine {}\n"})
    failures += expect("an extension in another file than the macro'd declaration", check(root, {}, {}, {}), 1, "Sources/A/Elsewhere.swift:1")
    d.cleanup()
    # The opt-out's list: listed, unlisted, stale.
    d, root = tree({"Tests/A/Generic.swift": "@PlainData\n@TurnMachine(instantiatedInModule: true)\nstruct G<T> {}\n"})
    opted = {("Tests/A/Generic.swift", "G"): "a reason"}
    failures += expect("a listed opt-out", check(root, {}, {}, opted), 0)
    failures += expect("an unlisted opt-out", check(root, {}, {}, {}), 1, "takes @TurnMachine(instantiatedInModule: true)")
    failures += expect("a stale opt-out entry", check(root, {}, {}, {**opted, ("Tests/A/Gone.swift", "Gone"): "a reason"}), 1,
                       "matches no @TurnMachine(instantiatedInModule: true)")
    d.cleanup()
    # #1148 follow-ups. The opt-out is structural: a generic declaration with the macro is an
    # opt-out whatever its arguments' spelling, and a modifier word may sit between the attribute
    # and the keyword (`nonisolated`, SE-0449).
    for name, text in (("a modifier word after the attribute", "@TurnMachine(instantiatedInModule: true) nonisolated struct G<T> {}\n"),
                       ("a trailing comma in the argument", "@TurnMachine(instantiatedInModule: true,)\nstruct G<T> {}\n"),
                       ("a generic declaration with the bare macro", "@TurnMachine\nstruct G<T> {}\n"),
                       ("a type nested in a generic one", "struct Outer<T> {\n  @TurnMachine\n  struct G {}\n}\n")):
        d, root = tree({"Tests/A/Generic.swift": text})
        full = "Outer.G" if "Outer" in text else "G"
        failures += expect(f"an unlisted opt-out, {name}", check(root, {}, {}, {}), 1, "takes @TurnMachine(instantiatedInModule: true)")
        failures += expect(f"a listed opt-out, {name}", check(root, {}, {}, {("Tests/A/Generic.swift", full): "a reason"}), 0)
        d.cleanup()
    # A machine in an extension isn't seen as generic, so only the argument's reader takes its
    # opt-out: with any spelling the parser accepts (a trailing comma).
    d, root = tree({"Tests/A/Ext.swift": "struct Outer {}\nextension Outer {\n  @TurnMachine(instantiatedInModule: true,)\n  struct G {}\n}\n"})
    failures += expect("an unlisted opt-out in an extension, with a trailing comma", check(root, {}, {}, {}), 1,
                       "takes @TurnMachine(instantiatedInModule: true)")
    failures += expect("a listed opt-out in an extension, with a trailing comma",
                       check(root, {}, {}, {("Tests/A/Ext.swift", "Outer.G"): "a reason"}), 0)
    d.cleanup()
    # The generic actors are listed by qualified name, as the machines are.
    d, root = tree({"Sources/A/Nested.swift": "struct Outer<T> {\n  actor Inner: TurnActor {}\n}\n"})
    failures += expect("a nested generic actor listed by its qualified name",
                       check(root, {("Sources/A/Nested.swift", "Outer.Inner"): "a reason"}, {}, {}), 0)
    failures += expect("a nested generic actor unlisted names its qualified name", check(root, {}, {}, {}), 1, "generic Outer.Inner conforms")
    d.cleanup()
    # Examples/ is in scope: an adopter's package there is the macro-less actor's shape.
    d, root = tree({"Examples/Demo/Sources/App/Room.swift": "actor Room<S>: TurnActor {}\n"})
    failures += expect("a generic actor under Examples/", check(root, {}, {}, {}), 1, "Examples/Demo/Sources/App/Room.swift:1: generic Room conforms")
    d.cleanup()
    # The canary may be named only in its own file and in KeeperStepBench.
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        for rel, text in {
            "Sources/SwiftStateTurns/TurnsUnspecializedCanary.swift": "package actor TurnsUnspecializedCanary<V> {}\n",
            "Sources/KeeperStepBench/main.swift": "let c = TurnsUnspecializedCanary<Int>()\n",
            "Sources/A/Doc.swift": "// TurnsUnspecializedCanary in a comment\n",
        }.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text, encoding="utf-8")
        if check_canary_uses(root):
            print(f"self-test: the canary's allowed uses fail: {check_canary_uses(root)}")
            failures += 1
        # A plain use, one inside an interpolation, and one after a raw string holding `\"`.
        for rel, text in {
            "Sources/A/Use.swift": "let c = TurnsUnspecializedCanary<Int>()\n",
            "Sources/A/Interp.swift": 'let x = "\\(TurnsUnspecializedCanary<Int>())"\n',
            "Sources/A/Raw.swift": 'let s = #"\\"#; let c = TurnsUnspecializedCanary<Int>()\n',
        }.items():
            (root / rel).write_text(text, encoding="utf-8")
        if len(check_canary_uses(root)) != 3:
            print(f"self-test: library uses of the canary: expected three findings, got {check_canary_uses(root)}")
            failures += 1
    print("check-turns-generic-machines: self-test", "failed" if failures else "passed")
    return 1 if failures else 0


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--self-test":
        return self_test()
    root = Path(args[0] if args else Path(__file__).resolve().parent.parent)
    findings = check(root) + check_canary_uses(root)
    for f in findings:
        print(f)
    if findings:
        print(f"check-turns-generic-machines: FAILED ({len(findings)})")
        return 1
    print(f"check-turns-generic-machines: passed ({len(ALLOWED)} generic actors listed, {len(HAND_WRITTEN)} hand-written machines, {len(OPT_OUT)} opt-out)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
