#!/usr/bin/env python3
"""The keeper sub-models' rules the compiler can't check (#1382, Notes/design/keeper-submodels.md §5).

`@SubModel` itself refuses a stored property that another file could write. This lint adds:

  file      a file that declares a `@SubModel` struct holds no `fileprivate`, and no reference
            to `KeeperTurnSide`, `KeeperBehavior`, `Logger` or `probe`: a sub-model takes its
            inputs as parameters and returns its effects, so a `fileprivate` member or an
            extension in its file can't reach past its methods.
  replace   no assignment replaces a whole sub-model anywhere under Sources/ or Tests/: a
            replacement skips every method's invariant. A field's name is read from
            `KeeperModel`'s declarations whose type is a sub-model. It counts through a model
            value anywhere (`model.f = …`, `m.f = …`, any `…Model.f`/`…model.f`), and bare or
            through `self.` only inside `KeeperModel`'s declaration or an extension of it, so a
            land's own field of the same name (`state.ticks = …`) isn't one (Review on #1382).
            Not seen: a model value under another name (`k.f = …`).
            Not seen: a replacement through `inout` (`reset(&m.membership)`) or `swap`, and one
            through a key path; a review catches those.
  entry     every machine entry of `KeeperModel` (`handle`, `handleAbandoned`,
            `handleLateResult`, `handleMail`, `handleWaitEnded`, `answer`) under Sources/ opens
            with `defer { reportSubModels(`: the invariant hook runs at the end of every step
            kind, whatever way the step exits (Review on #1394).

Sub-models are read from Sources/ only; the replacement rule reads Sources/ and Tests/.

A line carrying `// submodel: allow <reason>` is skipped. Comments and string literals on a
line are stripped before matching; a block comment that spans lines is read as code (a limit
the self-test pins).

Usage: scripts/lint-submodels.py [--self-test]
"""

import io
import pathlib
import re
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
ALLOW = "// submodel: allow "
FORBIDDEN = re.compile(r"\b(fileprivate|KeeperTurnSide|KeeperBehavior|Logger|probe)\b")
SUBMODEL_DECL = re.compile(r"@SubModel\b[^\n]*?\bstruct\s+(\w+)|@SubModel\s*\n\s*(?:\w+\s+)*struct\s+(\w+)")
STRING = re.compile(r'"(?:\\.|[^"\\])*"')


def code_of(line: str) -> str:
    line = STRING.sub('""', line)
    cut = line.find("//")
    return line if cut < 0 else line[:cut]


def swift_files(root: pathlib.Path):
    for top in ("Sources", "Tests"):
        base = root / top
        if base.is_dir():
            yield from sorted(base.rglob("*.swift"))


def lint(root: pathlib.Path, out) -> int:
    files = list(swift_files(root))
    texts = {path: path.read_text(encoding="utf-8") for path in files}
    submodels = {}
    for path, text in texts.items():
        # Sub-models are declared under Sources/: a test's multi-line string literal that holds
        # one (the macro's expansion tests) isn't a declaration.
        if path.relative_to(root).parts[0] != "Sources":
            continue
        for match in SUBMODEL_DECL.finditer(text):
            submodels[match.group(1) or match.group(2)] = path
    fields = set()
    for text in texts.values():
        if "struct KeeperModel" not in text:
            continue
        for name, type_name in re.findall(r"\bvar\s+(\w+)\s*:\s*(\w+)", text):
            if type_name in submodels:
                fields.add(name)
    failures = 0
    entry = re.compile(r"\bmutating func (handle|handleAbandoned|handleLateResult|handleMail|handleWaitEnded|answer)\(")
    for path, text in texts.items():
        if path.relative_to(root).parts[0] != "Sources" or "Turn<KeeperModel>" not in text:
            continue
        lines = text.splitlines()
        for number, line in enumerate(lines, 1):
            match = entry.search(code_of(line))
            if not match or "KeeperModel>" not in line or ALLOW in line:
                continue
            following = next((l.strip() for l in lines[number:] if l.strip() and not l.strip().startswith("//")), "")
            if not following.startswith("defer { reportSubModels("):
                print(f"{path.relative_to(root)}:{number}: entry: '{match.group(1)}' doesn't open with `defer {{ reportSubModels(`", file=out)
                failures += 1
    for type_name, path in sorted(submodels.items()):
        for number, line in enumerate(texts[path].splitlines(), 1):
            if ALLOW in line:
                continue
            hit = FORBIDDEN.search(code_of(line))
            if hit:
                print(f"{path.relative_to(root)}:{number}: file: a sub-model's file ({type_name}) refers to '{hit.group(1)}'", file=out)
                failures += 1
    if fields:
        names = "|".join(sorted(fields))
        # Through a model value anywhere: `model.`, `m.`, or any `…Model.`/`…model.` receiver.
        through_value = re.compile(r"(?:\b\w*[Mm]odel|\bm)\.(" + names + r")\s*=(?!=)")
        # Bare or through `self.`: only inside `KeeperModel`'s own scope (its declaration or an
        # extension), where the name is the model's field and not another type's.
        in_scope = re.compile(r"(?:^|[^\w.]|\bself\.)(" + names + r")\s*=(?!=)")
        opens_model = re.compile(r"\b(?:struct|extension)\s+KeeperModel\b")
        for path, text in texts.items():
            depth = 0
            model_depth = None  # the brace depth `KeeperModel`'s scope opened at, while inside it
            opened = False      # its `{` has been seen (it may come on a later line)
            for number, line in enumerate(text.splitlines(), 1):
                code = code_of(line)
                if model_depth is None and opens_model.search(code):
                    model_depth, opened = depth, False
                inside = model_depth is not None
                depth += code.count("{") - code.count("}")
                if model_depth is not None:
                    opened = opened or depth > model_depth
                    if opened and depth <= model_depth:
                        model_depth = None
                if ALLOW in line:
                    continue
                match = through_value.search(code) or (in_scope.search(code) if inside else None)
                if not match:
                    continue
                # A declaration (`var membership = …`, `let membership = …`) isn't a replacement.
                if re.search(r"\b(var|let)\s+" + match.group(1) + r"\b", code):
                    continue
                print(f"{path.relative_to(root)}:{number}: replace: '{match.group(1)}' replaced whole; change it through its methods", file=out)
                failures += 1
    if failures:
        print(f"lint-submodels: {failures} violation(s); a deliberate line carries `{ALLOW}<reason>`", file=out)
        return 1
    print(f"lint-submodels: {len(submodels)} sub-model(s), {len(fields)} model field(s), no violation", file=out)
    return 0


def self_test() -> int:
    model = "struct KeeperModel {\n    var membership: KeeperMembership = KeeperMembership()\n}\n"
    sub = "@PlainData @SubModel\nstruct KeeperMembership {\n    private(set) var a = 0\n}\n"
    tick_model = "struct KeeperModel {\n    var ticks: KeeperTicks = KeeperTicks()\n}\n"
    tick_sub = "@PlainData @SubModel\nstruct KeeperTicks {\n    private(set) var a = 0\n}\n"
    cases = [
        ("clean", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "func f(m: inout KeeperModel) { m.membership.endAllLeaves() }\n"}, 0),
        ("replace through a model value", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "func f(m: inout KeeperModel) { m.membership = KeeperMembership() }\n"}, 1),
        ("replace bare, inside a model method", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "extension KeeperModel { mutating func f() { membership = .init() } }\n"}, 1),
        ("a comparison isn't a replacement", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "func f(m: KeeperModel) -> Bool { m.membership == m.membership }\n"}, 0),
        ("a local of that name isn't a replacement", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Tests/T.swift": "func f() { let membership = 1; _ = membership }\n"}, 0),
        ("allowed", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Tests/T.swift": "func f(m: inout KeeperModel) { m.membership = .init() } // submodel: allow a test's reset\n"}, 0),
        ("a comment or a string isn't code", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "// m.membership = x\nlet s = \"membership = x\"\n"}, 0),
        ("fileprivate in the sub-model's file", {"Sources/M.swift": model,
                   "Sources/S.swift": sub + "extension KeeperMembership { fileprivate func g() {} }\n"}, 1),
        ("a side reference in the sub-model's file", {"Sources/M.swift": model,
                   "Sources/S.swift": sub.replace("private(set) var a = 0", "func g(_ side: inout KeeperTurnSide) {}")}, 1),
        ("a logger in the sub-model's file", {"Sources/M.swift": model,
                   "Sources/S.swift": sub.replace("private(set) var a = 0", "let log: Logger")}, 1),
        ("a side reference in a doc comment is fine", {"Sources/M.swift": model,
                   "Sources/S.swift": "/// Holds no KeeperTurnSide.\n" + sub}, 0),
        ("the attribute on its own line", {"Sources/M.swift": model,
                   "Sources/S.swift": "@PlainData\n@SubModel\nstruct KeeperMembership { let a: Logger }\n"}, 1),
        ("a sub-model in a test's string literal isn't one", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Tests/T.swift": 'let source = """\n@PlainData @SubModel\nstruct X { fileprivate var a = 0 }\n"""\n'}, 0),
        ("an entry that opens with the hook", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/E.swift": "extension KeeperModel {\n    mutating func handleAbandoned(_ r: RequestID, _ turn: inout Turn<KeeperModel>) {\n        // why\n        defer { reportSubModels(turn.behavior, route: \"abandoned\") }\n    }\n}\n"}, 0),
        ("an entry without the hook", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/E.swift": "extension KeeperModel {\n    mutating func handleMail(_ m: KeeperMail, _ turn: inout MailTurn<KeeperModel>) {\n        work()\n    }\n}\n"}, 1),
        ("another machine's entry isn't the keeper's", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/E.swift": "// Turn<KeeperModel>\nextension Demo {\n    mutating func handle(_ i: Int, _ turn: inout Turn<Demo>) {\n        work()\n    }\n}\n"}, 0),
        # The replacement rule reads the keeper model's receiver, not the bare name (Review on
        # #1382): a land's own state field of a sub-model's name is the land's.
        ("a land's state field of that name isn't the model's", {"Sources/M.swift": tick_model, "Sources/S.swift": tick_sub,
                   "Tests/T.swift": "func f(state: inout Demo) { state.ticks = 1 }\n"}, 0),
        ("bare, outside the model's scope, isn't the model's", {"Sources/M.swift": tick_model, "Sources/S.swift": tick_sub,
                   "Tests/T.swift": "struct Demo { var ticks = 0; mutating func f() { ticks = 1 } }\n"}, 0),
        ("replace through `model.`", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "func f(model: inout KeeperModel, x: KeeperMembership) { model.membership = x }\n"}, 1),
        ("replace through `m.`", {"Sources/M.swift": tick_model, "Sources/S.swift": tick_sub,
                   "Tests/T.swift": "func f(m: inout KeeperModel, y: KeeperTicks) { m.ticks = y }\n"}, 1),
        ("replace through another model value (`twinModel.`)", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Tests/T.swift": "func f(twinModel: inout KeeperModel) { twinModel.membership = .init() }\n"}, 1),
        ("replace through `self.` in a model extension", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "extension KeeperModel {\n    mutating func f() {\n        self.membership = .init()\n    }\n}\n"}, 1),
        ("`self.` in another type isn't the model's", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "struct Other {\n    var membership = 0\n    mutating func f() { self.membership = 1 }\n}\n"}, 0),
        ("bare in a model extension after another type's scope closed", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "struct Other { var a = 0 }\nextension KeeperModel {\n    mutating func f() {\n        membership = .init()\n    }\n}\n"}, 1),
        ("bare in a model extension whose brace is on the next line", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "extension KeeperModel\n{\n    mutating func f() {\n        membership = .init()\n    }\n}\n"}, 1),
        ("bare after the model's extension closed isn't the model's", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "extension KeeperModel {\n    func g() {}\n}\nstruct Other {\n    var membership = 0\n    mutating func f() { membership = 1 }\n}\n"}, 0),
        # Limit: a block comment spanning lines is read as code.
        ("limit: a multi-line block comment is code", {"Sources/M.swift": model, "Sources/S.swift": sub,
                   "Sources/U.swift": "/*\nm.membership = x\n*/\n"}, 1),
    ]
    for name, tree, expected in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for relative, text in tree.items():
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                (root / relative).write_text(text, encoding="utf-8")
            out = io.StringIO()
            got = lint(root, out)
            if got != expected:
                print(f"self-test FAILED: {name}: exit {got}, expected {expected}\n{out.getvalue()}", file=sys.stderr)
                return 1
    print(f"lint-submodels self-test: {len(cases)} cases passed")
    return 0


def main(args) -> int:
    if "--self-test" in args:
        return self_test()
    return lint(ROOT, sys.stdout)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
