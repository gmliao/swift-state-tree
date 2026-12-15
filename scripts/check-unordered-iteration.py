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

An iteration is `for … in <expr>` where the expression names a candidate; a call of map,
compactMap, flatMap, filter, forEach, reduce, first(where:), contains(where:), allSatisfy, min,
max, mapValues, enumerated, lazy or a `.keys`/`.values` read on a candidate, or on a candidate
function's result (`f(…).map`); `Array(<candidate>…)` or `[T](<candidate>…)`; a `zip(…)` that
names a candidate; and a chain split across lines (a line that starts with `.map` and the like
after a line that ends with a candidate, its `.keys` or its `.values`).

The candidates are names declared in Sources/SwiftStateTreeTransport, and the `public`,
`package` or `open` properties and functions of the modules it imports (SwiftStateTurns,
SwiftStateTree, SwiftStateTreeMessagePack: AdapterMachine's `flows.retiring`), unless the module
itself declares that spelling only as something else (an array, another type):
- properties, locals and parameters with a dictionary type (`[K: V]`, nested or tuple values
  included, `Dictionary<`), a Set type (`Set<`), or an initializer of one (`[:]`, `Set(`,
  `Dictionary(`, `Dictionary(grouping:)` included);
- an alias: `let x = <candidate>` (also `self.<candidate>`, `a.b.<candidate>` for a property,
  `.keys`, `.values`), and a binding to a chain that keeps a dictionary or a Set: `.filter`,
  `.mapValues` and `.merging` on a candidate, its closures and continuation lines included
  (`let hashed = digest.perPlayerPatches` then `.filter { … }` on the next line), followed to a
  fixed point (#1584 review F1: WebSocketTransport.stop's `let queues = sessionQueues`; #1105 n3);
- a function whose declared result is a dictionary or a Set.
A binding whose chain sorts, maps or reduces isn't one.

Scope: a name declared outside any function body (a property, a file-level binding) is a
candidate in every file. A local or a parameter is one only inside its own function (`func`,
`init`, `deinit`, `subscript`, nested ones included), and only where it's read bare: a member read
of the same spelling (`digest.recipients`) is someone else's. So a local Set in one function
doesn't make another function's array parameter of the same spelling read as one. The other way
round, a function's own parameter or local declared as an array, with another type or bound to a
value that isn't a candidate shadows a candidate of that spelling in that function only; at file
level it does so in the whole file.

Known limits of the source scan: the names are matched by spelling, not by type, so an array
property that shares a name with a dictionary property elsewhere in the module is read as one
(tag it, or rename it), unless the scanned file declares that name as an array, with another type
or binds it to something else; a local inside a computed property's or a closure's body is read
as file-level, and a call's argument label (`f(name: [1])`) reads as an array parameter. A
closure's parameter that shares a spelling with a module dictionary reads as that dictionary
(`{ entries in … entries.map … }`): tag it, or rename it.

Receivers (#1591): a member read `x.name` (also `self.x.name`, `x?.name`, `a.b.name`) is decided by
`name` on x's declared type when that type is known: `x` is `self`, a parameter or local with a
declared type or bound to a type's initializer (`let x = Foo(…)`), or a stored or computed
property of the enclosing type, extensions and the imported modules' types included. On an
optional dictionary member a call after a plain `.` is Optional's (`plan.heldEvents.flatMap`),
`?.` reaches the dictionary. A typealias of a type (`Foo`, `Foo<T>`) is followed one level; an
alias of an alias, or of a collection or a tuple, falls back. A member read isn't shadowed by a
local of its spelling. Otherwise (a receiver that is a call, a subscript, `$0`, a closure
parameter, a local whose type is inferred from anything but an initializer, a member the type
inherits or gets from a protocol, or a generic parameter's member) the spelling decides, with the precedence above: one module
declaration of `name` as something else then still hides a dependency's dictionary `name` read
through that receiver; the self-test pins that fallback.
Shapes it still misses (#1105 n2; none occurs in the module today): a typealias'd dictionary, a
bare `: Set =`, `reduce(into: [:])`, `[K: V](…)` with arguments and `.union` results, tuple
destructuring, and a dictionary passed to a generic `Sequence` function. A chain split by more
than one line break or through a closure's body is missed too; comments and one-line string
literals are ignored, a block comment is read as code. A SwiftSyntax version would close them.

Files still being rewritten by another change are listed in PENDING, each with a reason that
names its issue (`#n`): they are skipped, by name, until that change merges. An entry for a file
that doesn't exist fails, and so does one whose reason names no issue.

Usage: scripts/check-unordered-iteration.py [--self-test] [repo root]
"""

import pathlib
import re
import sys
import tempfile

MODULE = "Sources/SwiftStateTreeTransport"
# The modules the scope imports: their properties are read through it (`flows.retiring`).
DEPENDENCIES = ["Sources/SwiftStateTurns", "Sources/SwiftStateTree", "Sources/SwiftStateTreeMessagePack"]
# A dependency's declaration the scope can read.
VISIBLE = re.compile(r"\b(?:public|package|open)\b")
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
# A dictionary type is a key type then a colon (`[K: V]`, `[K: [L: V]]`, `[K: (a: A, b: B)]`).
UNORDERED_TYPE = r"(?:\[\s*[\w.]+(?:<[\w.,\s]*>)?\s*:|Dictionary<|\bSet<)"
DECL_TYPED = re.compile(r"\b(?:var|let)\s+(\w+)\s*:\s*(?:\w+\.)?" + UNORDERED_TYPE)
DECL_INIT = re.compile(r"\b(?:var|let)\s+(\w+)\s*=\s*(?:\[:\]|Set\(|Set<|Dictionary\(|Dictionary<|\[[\w.]+\s*:\s*[\w.\[\]]+\]\(\))")
# A parameter's ownership modifier (`inout`, `consuming`, `borrowing`, `sending`).
OWNERSHIP = r"(?:(?:inout|consuming|borrowing|sending|__owned|__shared)\s+)?"
PARAM = re.compile(r"[(,]\s*(?:\w+\s+)?(\w+)\s*:\s*" + OWNERSHIP + UNORDERED_TYPE)
# A name the scanned file itself declares as an array (`name: [T]`) or binds with `let`/`var`
# to something that isn't a dictionary or Set is that file's own (a local `entries` beside a
# module's `entries: [K: V]`).
ORDERED_TYPED = re.compile(r"(?:\b(?:var|let)\s+|[(,]\s*(?:\w+\s+)?|^\s*(?:\w+\s+)?)(\w+)\s*:\s*" + OWNERSHIP
                           + r"\[[\w.?]+(?:<[\w.,\s<>?]*>)?\??\](?!\s*:)")
# A binding, and one operand of its value (each side of a `??`) once every group is emptied: a
# dotted path (`x`, `self.x`, `a.b.x`, `x.keys`, `x.filter`), maybe a call (`a.f()`), then a tail.
BINDING = re.compile(r"\b(?:var|let)\s+(\w+)\s*=\s*")
OPERAND = re.compile(r"\s*(?:(?:try[?!]?|await)\s+)*((?:\w+\??\.)*\w+)\s*(\(\))?(.*)", re.S)
# The calls whose result is still a dictionary or a Set (#1105 n3), and the views of one.
KEEPS = {"keys", "values", "filter", "mapValues", "merging"}
# What may follow the source once every group is emptied: `.filter {}`, `.merging() {}`, `.keys`.
CHAIN_KEEPS = re.compile(r"\s*(?:\??\.(?:" + "|".join(sorted(KEEPS)) + r")\s*(?:\(\))?\s*(?:\{\})?\s*)*")
# A declaration that has a body: its locals and parameters are scoped to it.
FUNC_HEAD = re.compile(r"\bfunc\s+\w+|(?<![.\w])(?:init[?!]?\s*[(<]|deinit\b|subscript\s*[(<])")
# A line that starts another declaration (or closes the type): a pending `func` with no body yet
# was a requirement.
DECL_START = re.compile(
    r"^\s*(?:\}|(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|package|open|static"
    r"|class|final|override|mutating|nonisolated|convenience|required|lazy|weak|unowned)(?:\(\w+\))?\s+)*"
    r"(?:func|var|let|case|init|deinit|subscript|typealias|associatedtype|struct|enum|class|actor"
    r"|protocol|extension)\b)")
FUNC_RESULT = re.compile(r"\bfunc\s+(\w+)\b[^{]*->\s*(?:\w+\.)?" + UNORDERED_TYPE)
WRAP = re.compile(r"(?:\bArray|\[[\w.]+\])\(\s*(?:self\.)?(\w+)")
ZIP = re.compile(r"\bzip\(([^)]*)\)")
CHAIN_END = re.compile(r"\b(\w+)(?:\??\.(?:keys|values))?\s*$")
ISSUE = re.compile(r"#\d+")
BOUND = re.compile(r"\b(?:var|let)\s+(\w+)\s*=")
# A declaration with any other explicit type (`let snapshot: StateSnapshot`).
OTHER_TYPED = re.compile(r"\b(?:var|let)\s+(\w+)\s*:\s*(?!(?:\w+\.)?" + UNORDERED_TYPE + r")[\w(\[]")
CALLS = (r"map|compactMap|flatMap|filter|forEach|reduce|first\(where|contains\(where|allSatisfy"
         r"|min|max|mapValues|enumerated|lazy|keys|values")


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def empty_groups(s: str):
    """`s` with every balanced (…) and {…} emptied (`.filter { a }` -> `.filter {}`), or None
    when they don't balance."""
    out, depth = [], 0
    for ch in s:
        if ch in "({":
            if depth == 0:
                out.append(ch)
            depth += 1
        elif ch in ")}":
            depth -= 1
            if depth < 0:
                return None
            if depth == 0:
                out.append(ch)
        elif depth == 0:
            out.append(ch)
    return "".join(out) if depth == 0 else None


def alias_at(codes, i):
    """(alias, source, read through a member path) for a binding on line `i` whose value is a
    source's dictionary or Set, its views, a dictionary function's result (`f()`, `a.f()`) or a
    chain that keeps one (#1105 n3), its closures and continuation lines included, on either side
    of a `??`; None for any other binding. The first operand that qualifies is the source."""
    m = BINDING.search(codes[i])
    if not m:
        return None
    rest = codes[i][m.end():]
    j = i
    for _ in range(40):
        if j + 1 >= len(codes):
            break
        depth = sum(rest.count(c) for c in "({") - sum(rest.count(c) for c in ")}")
        if depth > 0 or re.match(r"\s*(?:\??\.\w|\?\?)", codes[j + 1]):
            j += 1
            rest += " " + codes[j]
        else:
            break
    flat = empty_groups(rest)
    if flat is None:
        return None
    for part in flat.split("??"):
        o = OPERAND.fullmatch(part)
        if not o:
            continue
        path = [p.rstrip("?") for p in o.group(1).split(".")]
        call, lead = o.group(2), ""
        if call and path[-1] in KEEPS:  # `x.merging() {}`: the call is the chain's
            lead, call = "." + path.pop() + "()", None
        while not call and len(path) > 1 and path[-1] in KEEPS:
            lead = "." + path.pop() + lead
        if path and path[0] == "self":
            path.pop(0)
        if path and CHAIN_KEEPS.fullmatch(lead + o.group(3)):
            # A call's source is the function, a candidate only by its declared result.
            return m.group(1), path[-1], len(path) > 1 or bool(call)
    return None


def function_ranges(codes):
    """(first line, last line) of every function with a body, its signature included."""
    ranges, open_, pending, depth = [], [], None, 0
    for i, code in enumerate(codes):
        if pending is not None and i != pending[0] and depth == pending[1] and DECL_START.match(code):
            pending = None
        if pending is None and FUNC_HEAD.search(code):
            pending = (i, depth)
        for ch in code:
            if ch == "{":
                if pending is not None and depth == pending[1]:
                    open_.append(pending)
                    pending = None
                depth += 1
            elif ch == "}":
                depth -= 1
                if open_ and depth == open_[-1][1]:
                    ranges.append((open_.pop()[0], i))
    return ranges


def scopes_of(codes):
    """For each line, the functions whose range holds it, innermost last."""
    holding = [[] for _ in codes]
    for r in sorted(function_ranges(codes)):
        for i in range(r[0], r[1] + 1):
            holding[i].append(r)
    return holding


def declarations(code: str, with_results: bool = True):
    if SORTED.search(code):
        return set()
    rxs = (DECL_TYPED, DECL_INIT, PARAM, FUNC_RESULT) if with_results else (DECL_TYPED, DECL_INIT, PARAM)
    return {m.group(1) for rx in rxs for m in rx.finditer(code)}


def declared_names(texts, dependency_texts=()) -> set:
    """The names that are candidates in every file: the ones declared outside any function body,
    and every function whose result is a dictionary or a Set; from a dependency, only the
    `public`, `package` or `open` ones, the ones the scope can read."""
    names, aliases, borrowed, own_other = set(), [], set(), set()
    for text in dependency_texts:
        codes = [code_of(line) for line in text.splitlines()]
        holding = scopes_of(codes)
        for i, code in enumerate(codes):
            if VISIBLE.search(code):
                borrowed.update(m.group(1) for m in FUNC_RESULT.finditer(code))
                if not holding[i]:
                    borrowed.update(declarations(code))
    for text in texts:
        codes = [code_of(line) for line in text.splitlines()]
        holding = scopes_of(codes)
        for i, code in enumerate(codes):
            if holding[i]:
                names.update(m.group(1) for m in FUNC_RESULT.finditer(code))
                continue
            names.update(declarations(code))
            own_other.update(m.group(1) for rx in (ORDERED_TYPED, OTHER_TYPED) for m in rx.finditer(code))
            alias = alias_at(codes, i)
            if alias:
                aliases.append(alias)
    # The module's own declaration of a spelling outranks a dependency's: a dependency's name
    # the module declares only as something else is the module's.
    names |= borrowed - (own_other - names)
    # An alias of a candidate is one, through any chain of aliases.
    grew = True
    while grew:
        grew = False
        for alias, source, _ in aliases:
            if source in names and alias not in names:
                names.add(alias)
                grew = True
    return names - set(CALLS.replace("\\(", "(").replace("(where", "").split("|"))


def local_names(codes, holding, names: set):
    """Each function's own candidates (its parameters, locals and their aliases), and the names
    it declares as arrays or binds to anything else (they shadow a global of that spelling in
    that function), by range."""
    local, bound, aliases = {}, {}, []
    for i, code in enumerate(codes):
        if not holding[i]:
            continue
        local.setdefault(holding[i][-1], set()).update(declarations(code, with_results=False))
        own = bound.setdefault(holding[i][-1], set())
        own.update(m.group(1) for rx in (ORDERED_TYPED, OTHER_TYPED) for m in rx.finditer(code))
        own.update(m.group(1) for m in BOUND.finditer(code))
        alias = alias_at(codes, i)
        if alias:
            aliases.append((i, alias))
    grew = True
    while grew:
        grew = False
        for i, (alias, source, member) in aliases:
            seen = names if member else names.union(*(local.get(r, set()) for r in holding[i]))
            own = local.setdefault(holding[i][-1], set())
            if source in seen and alias not in own:
                own.add(alias)
                grew = True
    shadow = {r: names_ - local.get(r, set()) for r, names_ in bound.items()}
    return local, shadow


def own_ordered_names(text: str, names: set) -> set:
    """Names this file declares as arrays, or binds to a non-dictionary, non-Set value, outside
    any function body (a function's own are scoped to it: `local_names`)."""
    ordered, unordered = set(), set()
    codes = [code_of(line) for line in text.splitlines()]
    holding = scopes_of(codes)
    for i, code in enumerate(codes):
        if holding[i]:
            continue
        ordered.update(m.group(1) for rx in (ORDERED_TYPED, OTHER_TYPED) for m in rx.finditer(code))
        ordered.update(m.group(1) for m in BOUND.finditer(code))
        unordered.update(declarations(code, with_results=False))
        alias = alias_at(codes, i)
        if alias and alias[1] in names:
            unordered.add(alias[0])
    return ordered - unordered


# Receiver-scoped resolution (#1591): a type's head, its stored or computed members, a typed
# parameter, and a local bound to a type's initializer.
TYPE_HEAD = re.compile(r"\b(?:struct|class|actor|enum|extension|protocol)\s+([\w.]+)")
TYPED = re.compile(r"\b(?:var|let)\s+(\w+)\s*:\s*([^={]+?)\s*(?:[={]|$)")
CONSTRUCTED = re.compile(r"\b(?:var|let)\s+(\w+)\s*=\s*(?:try\s+|await\s+)*([A-Z]\w*)(?:<[^>]*>)?\(")
TYPEALIAS = re.compile(r"\btypealias\s+(\w+)(?:<[^>]*>)?\s*=\s*(.+)")
PARAM_TYPED = re.compile(r"[(,]\s*(?:\w+\s+)?(\w+)\s*:\s*" + OWNERSHIP + r"(?:@\w+\s+)*([^,()={]+)")


def block_ranges(codes, head):
    """(first line, last line, the head's match, the depth outside it) of every block whose head
    `head` matches."""
    ranges, open_, pending, depth = [], [], None, 0
    for i, code in enumerate(codes):
        if pending is not None and i != pending[0] and depth == pending[1] and DECL_START.match(code):
            pending = None
        m = head.search(code)
        if pending is None and m:
            pending = (i, depth, m)
        for ch in code:
            if ch == "{":
                if pending is not None and depth == pending[1]:
                    open_.append(pending)
                    pending = None
                depth += 1
            elif ch == "}":
                depth -= 1
                if open_ and depth == open_[-1][1]:
                    start, outside, match = open_.pop()
                    ranges.append((start, i, match, outside))
    return ranges


def type_name(text: str):
    """A declared type's name (`Foo` from `Foo<T>?`, `any Mod.Foo`), or None for a collection, a
    tuple, a function type or anything else."""
    t = re.sub(r"^\s*(?:(?:any|some|borrowing|consuming|inout|sending)\s+|@\w+\s+)*", "", text).strip()
    t = t.rstrip("?! ")
    t = t.split("<", 1)[0].strip()
    if not re.fullmatch(r"[\w.]+", t):
        return None
    return t.split(".")[-1]


def member_kind(code: str):
    """(name, 'unordered', 'unordered?' (an optional one) or 'other', its type's name or None) for
    each member declared on a line."""
    out = []
    if SORTED.search(code):
        return out
    for m in TYPED.finditer(code):
        kind = "unordered" if re.match(r"\s*(?:\w+\.)?" + UNORDERED_TYPE, m.group(2)) else "other"
        if kind == "unordered" and m.group(2).rstrip().endswith("?"):
            kind = "unordered?"
        out.append((m.group(1), kind, None if kind != "other" else type_name(m.group(2))))
    for m in DECL_INIT.finditer(code):
        out.append((m.group(1), "unordered", None))
    for m in CONSTRUCTED.finditer(code):
        out.append((m.group(1), "other", m.group(2)))
    return out


def type_scopes(codes):
    """Each type block (a declaration or an extension) and, per line, the innermost one holding it."""
    blocks = sorted(block_ranges(codes, TYPE_HEAD))
    inner = [None] * len(codes)
    for b in blocks:
        for i in range(b[0], b[1] + 1):
            inner[i] = b
    return blocks, inner


def index_types(texts):
    """Every type's members across `texts`, extensions merged: {type: {member: (kind, type)}}. A
    typealias of a type reads as that type, one level (`typealias LA = L`)."""
    types, aliases = {}, {}
    for text in texts:
        codes = [code_of(line) for line in text.splitlines()]
        blocks, inner = type_scopes(codes)
        holding = scopes_of(codes)
        depth = 0
        for i, code in enumerate(codes):
            b = inner[i]
            for m in TYPEALIAS.finditer(code):
                target = type_name(m.group(2))
                if target:
                    aliases.setdefault(m.group(1), target)
            if b is not None and i != b[0] and depth == b[3] + 1 and not holding[i]:
                members = types.setdefault(b[2].group(1).split(".")[-1], {})
                for name, kind, of in member_kind(code):
                    members.setdefault(name, (kind, of))
            depth += code.count("{") - code.count("}")
    for alias, target in aliases.items():
        if alias not in types and target in types:
            types[alias] = types[target]
    return types


def local_types(codes, holding):
    """Each function's typed parameters and locals: {range: {name: type}}."""
    out = {}
    for r in {r for rs in holding for r in rs}:
        own = out.setdefault(r, {})
        signature = True
        for i in range(r[0], r[1] + 1):
            if holding[i][-1] != r:
                continue
            code = codes[i]
            if signature:
                head = code.split("{", 1)[0] if "{" in code else code
                for m in PARAM_TYPED.finditer(head):
                    t = type_name(m.group(2))
                    if t:
                        own.setdefault(m.group(1), t)
                signature = "{" not in code
            for m in TYPED.finditer(code):
                t = type_name(m.group(2))
                if t:
                    own.setdefault(m.group(1), t)
            for m in CONSTRUCTED.finditer(code):
                own.setdefault(m.group(1), m.group(2))
    return out


def receiver_path(line: str, at: int):
    """The bare dotted path before the member read at `at` (`s?.list` for `s?.list.byID`), or None
    when it starts at a call, a subscript, a literal or `$0`."""
    path, k = [], at - 1
    while k >= 0 and line[k] == ".":
        k -= 1
        while k >= 0 and line[k] in "?!":
            k -= 1
        end = k + 1
        while k >= 0 and (line[k].isalnum() or line[k] == "_"):
            k -= 1
        ident = line[k + 1:end]
        if not ident or ident[0].isdigit() or (k >= 0 and line[k] == "$"):
            return None
        path.insert(0, ident)
    return path or None


class Receivers:
    """Resolves `x.name` on a line: whether `name` on x's declared type is a dictionary or a Set
    (True), something else (False), or unknown (None: the spelling decides)."""

    def __init__(self, types, codes, holding):
        self.types = types
        self.locals = local_types(codes, holding)
        _, self.inner = type_scopes(codes)
        self.holding = holding

    def __call__(self, line: str, at: int, row: int, name: str):
        path = receiver_path(line, at)
        if not path or not self.types:
            return None
        enclosing = self.inner[row]
        enclosing = enclosing[2].group(1).split(".")[-1] if enclosing else None
        head, t = path[0], None
        if head == "self":
            t = enclosing
        else:
            for r in reversed(self.holding[row]):
                t = self.locals.get(r, {}).get(head)
                if t:
                    break
            if not t and enclosing:
                member = self.types.get(enclosing, {}).get(head)
                t = member[1] if member else None
        for part in path[1:]:
            member = self.types.get(t, {}).get(part) if t else None
            t = member[1] if member else None
        member = self.types.get(t, {}).get(name) if t else None
        if member is None:
            return None
        if member[0] == "unordered?":
            # A call after a plain `.` is Optional's (`map`, `flatMap`); `?.` reaches the value.
            return line[at + len(name):at + len(name) + 1] != "."
        return member[0] == "unordered"


def iterates(code: str, names: set, prev: str = "", local: set = frozenset(), receivers=None,
             row: int = 0, prev_row: int = 0) -> bool:
    """Whether `code` iterates a candidate: a name in `names` read anywhere, or one in `local`
    read bare (a member read of its spelling is another value's). A member read whose receiver's
    type is known is decided by that type's member instead (`receivers`, #1591)."""
    def named(name: str, at: int, line: str) -> bool:
        if at > 0 and line[at - 1] == "." and receivers is not None:
            known = receivers(line, at, row if line is code else prev_row, name)
            if known is not None:
                return known
        return name in names or (name in local and (at == 0 or line[at - 1] != "."))

    if re.match(r"\s*\??\.(?:" + CALLS + r")\b", code):
        end = CHAIN_END.search(prev)
        if end and named(end.group(1), end.start(1), prev):
            return True
    if any(named(m.group(1), m.start(1), code) for m in WRAP.finditer(code)):
        return True
    for m in ZIP.finditer(code):
        if any(named(i.group(0), m.start(1) + i.start(), code) for i in re.finditer(r"\b\w+\b", m.group(1))):
            return True
    for m in re.finditer(r"\b(\w+)\([^()]*\)\??\.(" + CALLS + r")\b", code):
        if m.group(1) in names:
            return True
    for m in re.finditer(r"\bfor\b[^{]*?\bin\s+(.+?)\s*(?:\bwhere\b|\{|$)", code):
        if any(named(i.group(0), m.start(1) + i.start(), code) for i in re.finditer(r"\b\w+\b", m.group(1))):
            return True
    for m in re.finditer(r"\b(\w+)\??\.(" + CALLS + r")\b", code):
        if named(m.group(1), m.start(1), code):
            return True
    return False


def scan(text: str, names: set, types=None):
    """(untagged iteration lines, lines whose tag is outside the set or on no iteration)."""
    untagged, bad = [], []
    names = names - own_ordered_names(text, names)
    codes = [code_of(line) for line in text.splitlines()]
    holding = scopes_of(codes)
    local, shadow = local_names(codes, holding, names)
    receivers = Receivers(types, codes, holding) if types else None
    prev, prev_row = "", 0
    for i, line in enumerate(text.splitlines(), 1):
        code = codes[i - 1]
        tag = TAG.search(line)
        scopes = holding[i - 1]
        visible = set().union(*(local.get(r, set()) for r in scopes))
        hidden = set().union(*(shadow.get(r, set()) for r in scopes)) - visible
        found = iterates(code, names - hidden if hidden else names, prev, visible, receivers, i - 1, prev_row)
        if tag:
            if tag.group(1) not in TAGS or not found:
                bad.append(i)
        elif found and not SORTED.search(code):
            untagged.append(i)
        if code.strip():
            prev, prev_row = code, i - 1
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
    dependencies = [root / d for d in DEPENDENCIES if (root / d).is_dir()]
    dependency_texts = [p.read_text(encoding="utf-8") for d in dependencies for p in sorted(d.rglob("*.swift"))]
    names = declared_names(texts, dependency_texts)
    types = index_types(texts + dependency_texts)
    failures = 0
    for name in sorted(PENDING):
        if not (module / name).exists():
            print(f"FAIL: PENDING names {MODULE}/{name}, which doesn't exist", file=out)
            failures += 1
        if not ISSUE.search(PENDING[name]):
            print(f"FAIL: PENDING's entry for {name} names no issue (`#n`) in its reason", file=out)
            failures += 1
    for path in scope_files(root):
        if path.name in PENDING:
            continue
        untagged, bad = scan(path.read_text(encoding="utf-8"), names, types)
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
             "func f(_ m: [Int: String]) {}\nfunc table() -> [Int: Int] { [:] }\n"
             "var nested: [String: [Int: Bool]] = [:]\nvar pairs: [String: (a: Int, b: Int)] = [:]\n")
    # Body -> (untagged count, bad-tag count).
    cases = {
        "for (k, v) in byID { use(k, v) }\n": (1, 0),
        "for k in byID.keys.sorted() { use(k) }\n": (0, 0),
        "let a = byID.map { $0.key }.sorted(by: <)\n": (0, 0),
        "for x in seen { use(x) } // unordered: count-contains\n": (0, 0),
        "for x in seen { use(x) } // unordered: because\n": (0, 1),
        "for x in list { use(x) }\n": (0, 0),
        "let y = 1 // unordered: sorted-after\n": (0, 1),
        "func k(_ m: [Int: String]) { let n = m.filter { $0.key > 1 } }\n": (1, 0),
        "let n = byID.count\n": (0, 0),
        "let s = \"for x in byID\"\n": (0, 0),
        "let first = byID.first(where: { $0.value == 1 })\n": (1, 0),
        "for x in Array(seen) { use(x) }\n": (1, 0),
        # #1584 review F1: an alias of a candidate is one, through a chain of aliases.
        "let q = byID\nfor (k, v) in q { use(k, v) }\n": (1, 0),
        "let q = self.byID.keys\nlet r = q\nlet a = r.map { $0 }\n": (2, 0),  # the `.keys` read, and the map
        "let all = Array(seen)\n": (1, 0),
        "let all = [Int](seen)\n": (1, 0),
        "zip(seen, list).forEach { use($0) }\n": (1, 0),
        "let a = table().map { $0 }\n": (1, 0),
        "let a = byID\n    .map { $0.key }\n": (1, 0),
        "let a = list\n    .map { $0 }\n": (0, 0),
        "let n = nested.values.reduce(0) { $0 + $1.count }\n": (1, 0),
        "let n = pairs.map { $0 }\n": (1, 0),
        # The file's own array shadows a module dictionary of the same name.
        "let byID = items.sorted(by: <)\nfor x in byID { use(x) }\n": (0, 0),
        "let byID = Set(xs).sorted()\nfor x in byID { use(x) }\n": (0, 0),
        "func g(byID: [Int]) { for x in byID { use(x) } }\n": (0, 0),
        # #1105 n3: a `.filter`, `.mapValues` or `.merging` result is a candidate (the binding
        # line's own filter or mapValues is an iteration too).
        "let h = byID.filter { $0.value > 1 }\nfor (k, v) in h { use(k, v) }\n": (2, 0),
        "let h = byID.mapValues { $0 + 1 }\nfor (k, v) in h { use(k, v) }\n": (2, 0),
        "let h = byID.merging(other) { a, _ in a }\nfor (k, v) in h { use(k, v) }\n": (1, 0),
        # A dictionary inferred through a member path and a continuation line (#1580, TA:5871).
        "let h = digest.byID\n    .filter { $0.value > 1 }\nfor (k, v) in h { use(k, v) }\n": (2, 0),
        "let h = digest.byID\n    .filter { entry in\n        entry.value > 1\n    }\nfor (k, v) in h { }\n": (2, 0),
        # A chain that maps or sorts isn't a candidate.
        "let a = byID.filter { $0.value > 1 }.map(\\.key).sorted()\nfor x in a { use(x) }\n": (0, 0),
        # Scope: a local Set in one function doesn't make another's array parameter one, and a
        # member read of the local's spelling isn't the local (#1580: TA's `recipients`).
        "func g() { let names = Set<Int>() }\nfunc h(names: [Int]) { for x in names { use(x) } }\n": (0, 0),
        "func g(d: D) {\n    let ids = Set(d.ids)\n    let r = d.ids.filter { $0 > 1 }\n}\n": (0, 0),
        "func g() {\n    let ids = Set<Int>()\n    for x in ids { use(x) }\n}\n": (1, 0),
        "func g() {\n    let ids = Set<Int>()\n    func inner() { for x in ids { use(x) } }\n}\n": (1, 0),
        # The `.values` read is g's site; h's `waiters` is its own array (#1580: LandRouter:495).
        "func g() {\n    let waiters = byID.values\n}\nfunc h() {\n    let waiters = list\n    for w in waiters { w() }\n}\n": (1, 0),
        "let n = other.byID.map { $0 }\n": (1, 0),
        # A `??` whose operand is a candidate, a dictionary function's result included (TA:6283's
        # `held`, an L site the old spelling match caught only by another function's local).
        "func g() {\n    let held = plan.cached.flatMap { $0 } ?? plan.table()\n    for (k, v) in held { use(k, v) }\n}\n": (1, 0),
        "let all = try table()\nfor (k, v) in all { use(k, v) }\n": (1, 0),
        "func g() {\n    let held = plan.cached.flatMap { $0 }\n        ?? plan.table()\n    for (k, v) in held { use(k, v) }\n}\n": (1, 0),
        # A function's own array parameter or non-dictionary local shadows a global of its
        # spelling in that function only (TransportAdapter+TurnActor's `consuming` `outputs`).
        "func g(_ byID: consuming [Int]) { for x in byID { use(x) } }\n": (0, 0),
        "func g(byID: [Int]) { }\nfunc h() { for x in byID { use(x) } }\n": (1, 0),
        "func g(_ seen: [Int]) { for x in seen { use(x) } }\nfunc h() { for x in seen { use(x) } }\n": (1, 0),
        # An array of a generic with two arguments is an array (OutboundWriter's `waiters`).
        "func g() {\n    var seen: [Pair<Int, Int>] = []\n    for x in seen { use(x) }\n}\n": (0, 0),
        # Any other declared type is "something else" too: in a function (scoped) and at file
        # level (file-wide), as TA's `let snapshot: StateSnapshot` beside a module dictionary.
        "func g() {\n    let seen: Snapshot = s\n    for x in seen.values { use(x) }\n}\n": (0, 0),
        "struct S {\n    let byID: Snapshot\n}\nfunc g(s: S) { for x in s.byID.values { use(x) } }\n": (0, 0),
        # #1591, receiver-scoped: `x.name` reads `name` on x's declared type when that is known.
        # Through a computed property: L's `byID` is an array, whatever Other's is.
        "struct L {\n    var byID: [Int]\n}\nstruct Other {\n    var byID: [Int: Int]\n}\nstruct S {\n    var list: L { L() }\n}\n"
        "func g(s: S) {\n    for x in s.list.byID { use(x) }\n}\n": (0, 0),
        # Through an optional receiver.
        "struct L {\n    var byID: [Int]\n}\nstruct Other {\n    var byID: [Int: Int]\n}\n"
        "func g(s: L?) {\n    for x in s?.byID ?? [] { use(x) }\n}\n": (0, 0),
        # A member read isn't shadowed by a local of its spelling: P's `events` is a dictionary.
        "struct P {\n    var events: [Int: Int]\n}\nfunc g(p: P) {\n    let events = 1\n    for (k, v) in p.events { use(k, v) }\n}\n": (1, 0),
        # Through self and an implicit self, in an extension of the type.
        "struct L {\n    var byID: [Int]\n}\nstruct Other {\n    var byID: [Int: Int]\n}\nstruct T {\n    var list: L\n}\n"
        "extension T {\n    func g() {\n        for x in self.list.byID { use(x) }\n        for x in list.byID { use(x) }\n    }\n}\n": (0, 0),
        # An optional dictionary member: a call after a plain `.` is Optional's, `?.` reaches the
        # dictionary (TA's `plan.heldEvents.flatMap { … }`).
        "struct Q {\n    var held: [Int: Int]?\n}\nfunc g(q: Q) {\n    let a = q.held.flatMap { $0 }\n}\n": (0, 0),
        "struct Q {\n    var held: [Int: Int]?\n}\nfunc g(q: Q) {\n    let a = q.held?.map { $0 }\n}\n": (1, 0),
        # A typealias of a type is followed one level (#1594 review n1).
        "struct L {\n    var byID: [Int]\n}\nstruct Other {\n    var byID: [Int: Int]\n}\ntypealias LA = L\n"
        "func g(l: LA) {\n    for x in l.byID { use(x) }\n}\n": (0, 0),
        # An unknown receiver, or a known type without the member, falls back to the spelling.
        "func g() {\n    for (k, v) in mystery.byID { use(k, v) }\n}\n": (1, 0),
        "struct L {\n    var n: Int\n}\nfunc g(l: L) {\n    for (k, v) in l.byID { use(k, v) }\n}\n": (1, 0),
    }
    failures = 0
    for body, expected in cases.items():
        names = declared_names([decls, body])
        untagged, bad = scan(body, names, index_types([decls, body]))
        got = (len(untagged), len(bad))
        if got != expected:
            print(f"self-test FAIL: {body!r}: expected {expected}, got {got}")
            failures += 1
    # The pending list is pinned: an entry added or dropped changes this test (#1584 review S2).
    pinned = {"TransportAdapter.swift", "TransportAdapter+Flows.swift", "AdapterMachine.swift",
              "AdapterMachine+Membership.swift", "AdapterMachine+Lag.swift", "LandRouter.swift"}
    if set(PENDING) != pinned:
        print(f"self-test FAIL: PENDING is {sorted(PENDING)}, pinned {sorted(pinned)}")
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
        (root / MODULE / "LandRouter.swift").write_text("", encoding="utf-8")
        # A package or public property of a module the scope depends on is a candidate
        # (AdapterMachine's `flows.retiring`, declared in SwiftStateTurns); an internal one or a
        # local there isn't, since the scope can't read it (`result`, `events` in SwiftStateTree).
        (root / DEPENDENCIES[0]).mkdir(parents=True)
        (root / DEPENDENCIES[0] / "Pool.swift").write_text(
            "struct P {\n    package var pool: [Int: Int] = [:]\n    var events: [Int: Int] = [:]\n"
            "    func f() { var result: [Int: Int] = [:] }\n}\n", encoding="utf-8")
        (root / MODULE / "SyncPlanning.swift").write_text("func g() { for (k, v) in flows.pool { } }\n", encoding="utf-8")
        if check(root, sink) != 1:
            print("self-test FAIL: an iteration of a dependency's dictionary property passed")
            failures += 1
        (root / MODULE / "SyncPlanning.swift").write_text(
            "func g() {\n    let a = d.events.map { $0 }\n    let b = d.result.map { $0 }\n}\n", encoding="utf-8")
        if check(root, sink) != 0:
            print("self-test FAIL: a dependency's internal property or local read as a candidate")
            failures += 1
        # The module's own declaration of a spelling outranks a dependency's (TA's
        # `digest.events`, an array in SyncPhaseTypes, beside SwiftStateTree's public dictionary).
        (root / DEPENDENCIES[0] / "Pool.swift").write_text("public struct P {\n    public var events: [Int: Int] = [:]\n}\n", encoding="utf-8")
        (root / MODULE / "Digest.swift").write_text("struct D {\n    var events: [Int]?\n}\n", encoding="utf-8")
        (root / MODULE / "SyncPlanning.swift").write_text("func g() {\n    let a = d.events.map { $0 }\n}\n", encoding="utf-8")
        if check(root, sink) != 0:
            print("self-test FAIL: a dependency's dictionary outranked the module's own array of its spelling")
            failures += 1
        # Receiver-scoped (#1591): the module's unrelated array of the spelling doesn't hide a
        # dependency's dictionary read through a receiver of the dependency's type.
        (root / MODULE / "SyncPlanning.swift").write_text(
            "func g(flows: P) {\n    let a = flows.events.values.map { $0 }\n}\n", encoding="utf-8")
        if check(root, sink) != 1:
            print("self-test FAIL: a dependency's dictionary read through a receiver of its type was hidden")
            failures += 1
        # An untyped receiver keeps the spelling's precedence (the documented fallback).
        (root / MODULE / "SyncPlanning.swift").write_text(
            "func g() {\n    let a = flows.events.values.map { $0 }\n}\n", encoding="utf-8")
        if check(root, sink) != 0:
            print("self-test FAIL: an untyped receiver's fallback changed; update the header")
            failures += 1
        (root / MODULE / "Digest.swift").unlink()
        (root / MODULE / "SyncPlanning.swift").write_text(decls, encoding="utf-8")
        if check(root, sink) != 0:
            print("self-test FAIL: a clean tree with every pending file failed")
            failures += 1
        saved = PENDING["LandRouter.swift"]
        PENDING["LandRouter.swift"] = ""
        try:
            if check(root, sink) != 1:
                print("self-test FAIL: a pending entry with no issue in its reason passed")
                failures += 1
        finally:
            PENDING["LandRouter.swift"] = saved
        sink.close()
    print("unordered-iteration self-test: " + ("FAIL" if failures else f"OK ({len(cases) + 10} cases)"))
    return 1 if failures else 0


def main(argv) -> int:
    if "--self-test" in argv:
        return self_test()
    args = [a for a in argv[1:] if not a.startswith("--")]
    root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parent.parent
    return check(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
