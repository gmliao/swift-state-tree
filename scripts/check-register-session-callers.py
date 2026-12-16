#!/usr/bin/env python3
"""The adapter's `registerSession(sessionID:...)` has no caller outside Tests/ (#1312 q2g).

`TransportAdapter.registerSession(sessionID:clientID:playerID:authInfo:...)` binds a session
without the router's join. A newer connection registered through it under a joined session's
ID replaces the session's connection generation while the old connection's action answer is
pending; the old connection's disconnect then ends nothing, and that answer reaches the newer
connection (probe P14 in Notes/plans/2026-12-14-action-reply-fence.md, q2g). Through the
router the same window is refused (P15), and a same-player `performJoin` doesn't replace the
generation (P19). The fix for this path, q2g's (a), is not scheduled; what protects production
is that nothing outside the tests calls it. The baseline is zero: any call outside Tests/ is
refused. A production caller takes q2g's (a) and its row with it, and then removes this check.
The method's doc gives a second reason it is test-only (#1105): bound with no keeper entry,
the session's input is unfenced.

It also refuses a call of `_registerSessionQueued(`, the implementation both wrappers call,
anywhere but exactly its two calls in `TransportAdapter+Membership.swift` (Review on #1619).

What it reads: every tracked `.swift` file under the repository root outside `Tests/`, `Notes/` (a
plan's probe sources run as tests), `.build/`, `node_modules/` and hidden directories, with
string literals and `//` and `/* */` comments blanked (one pass in source order, so a `//`
inside a string doesn't hide the rest of its line). It matches the labeled form `registerSession(sessionID:`
(spaces and newlines allowed between the tokens), which is the adapter's; the transport's
`registerSession(_:for:)` takes its session unlabeled and doesn't match. The adapter's own
declarations (`func registerSession(`) are skipped. It can't see an unapplied reference
(`adapter.registerSession` stored without its labels) or a call built from strings; review
covers those.

Usage: scripts/check-register-session-callers.py [--self-test] [repo root]
Exit: 0 no caller, 1 a caller found (one line each), 2 usage or invalid work tree.
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

INVALID_ROOT = "check-register-session-callers: root is not a Git work tree"
CALL = re.compile(r"\bregisterSession\s*\(\s*sessionID\s*:")
# The implementation both wrappers call (Review on #1619): a direct call skips the wrappers but
# not the gap.
QUEUED = re.compile(r"\b_registerSessionQueued\s*\(")
# Exactly the two wrapper calls, `registerSession(...)` and `registerSession(...waitBudget:)`.
QUEUED_ALLOWED = {"Sources/SwiftStateTreeTransport/TransportAdapter+Membership.swift": 2}
DECLARATION = re.compile(r"\bfunc\s+$")
SKIP_DIRS = {"Tests", "Notes", ".build", "node_modules"}
# One pass, in source order: a string literal (triple-quoted first) or a comment, whichever
# starts first, so `//` inside a string doesn't hide the rest of its line, and a quote inside a
# comment doesn't open a string.
LEXEME = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|/\*[\s\S]*?\*/|//[^\n]*')
NOTE = ("(#1312 q2g: a production caller needs q2g's fix (a) first; "
        "see Notes/plans/2026-12-14-action-reply-fence.md)")


def strip_comments(text: str) -> str:
    """Comments and string literals blanked, newlines kept, so a finding's line is the file's."""
    return LEXEME.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)


def swift_files(root: Path):
    out = subprocess.run(["git", "ls-files", "-z", "--", "*.swift"], cwd=root, check=True, capture_output=True).stdout
    for rel in out.decode("utf-8").split("\0"):
        if not rel:
            continue
        path = root / rel
        parts = Path(rel).parts[:-1]
        if any(p in SKIP_DIRS or p.startswith(".") for p in parts):
            continue
        if path.is_file():
            yield path


def calls(pattern: re.Pattern, text: str) -> list[int]:
    """The lines of `pattern`'s calls in `text`, declarations skipped."""
    lines = []
    for match in pattern.finditer(text):
        if DECLARATION.search(text[max(0, match.start() - 16):match.start()]):
            continue
        lines.append(text.count("\n", 0, match.start()) + 1)
    return lines


def check(root: Path) -> list[str]:
    findings = []
    for path in swift_files(root):
        rel = path.relative_to(root).as_posix()
        text = strip_comments(path.read_text(encoding="utf-8"))
        for line in calls(CALL, text):
            findings.append(f"{rel}:{line}: calls the adapter's test-only registerSession(sessionID:...) outside Tests/ {NOTE}")
        queued = calls(QUEUED, text)
        allowed = QUEUED_ALLOWED.get(rel)
        if allowed is None:
            for line in queued:
                findings.append(f"{rel}:{line}: calls _registerSessionQueued, registerSession's implementation, outside its two wrappers {NOTE}")
        elif len(queued) != allowed:
            findings.append(
                f"{rel}: {len(queued)} call(s) of _registerSessionQueued at lines {queued}, expected exactly "
                f"{allowed} (registerSession's two wrappers); a new caller is refused {NOTE}"
            )
    return findings


def track_fixtures(root: Path) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "add", "-f", "--", "."], cwd=root, check=True)


def self_test() -> int:
    # A Git hook can export its index and work tree. Keep fixture writes in the temporary repos.
    for name in subprocess.check_output(["git", "rev-parse", "--local-env-vars"], encoding="utf-8").splitlines():
        os.environ.pop(name, None)
    cases = {
        "Sources/A/Call.swift": ("await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 1),
        "Sources/A/Multiline.swift": ("_ = await adapter.registerSession(\n    sessionID: s,\n    clientID: c\n)\n", 1),
        "Sources/A/Reference.swift": ("let f = adapter.registerSession(sessionID:clientID:playerID:authInfo:)\n", 1),
        "Examples/Demo/Call.swift": ("await a.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 1),
        "Sources/A/Declaration.swift": ("package func registerSession(\n    sessionID: SessionID,\n) async {}\n", 0),
        "Sources/A/Comments.swift": ("// registerSession(sessionID: s)\n/* registerSession(sessionID: s) */\n/// `registerSession(sessionID:)`\n", 0),
        "Sources/A/Transport.swift": ("_ = transport.registerSession(sessionID, for: player)\n", 0),
        "Tests/T/Call.swift": ("await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 0),
        "Notes/plans/probes/P1.swift": ("await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 0),
        "Sources/A/StringThenCall.swift": ('let s = "http://x"; await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n', 1),
        "Sources/A/CallInString.swift": ('let s = "registerSession(sessionID: s) and _registerSessionQueued(sessionID: s)"\n', 0),
        "Sources/A/QueuedCall.swift": ("_ = await adapter._registerSessionQueued(\n    sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 1),
        "Sources/A/QueuedDeclaration.swift": ("func _registerSessionQueued(\n    sessionID: SessionID) async {}\n", 0),
        "Sources/SwiftStateTreeTransport/TransportAdapter+Membership.swift": (
            "func registerSession() async {\n    await _registerSessionQueued(sessionID: s)\n}\n"
            "func registerSession(waitBudget: Duration) async {\n    await _registerSessionQueued(sessionID: s)\n}\n", 0),
        "Tests/T/QueuedCall.swift": ("await adapter._registerSessionQueued(sessionID: s)\n", 0),
        ".build/x/Call.swift": ("await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 0),
    }
    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        result = subprocess.run(
            [sys.executable, str(Path(__file__).resolve()), tmp],
            capture_output=True, encoding="utf-8",
            env={**os.environ, "GIT_CEILING_DIRECTORIES": str(Path(tmp).resolve().parent)},
        )
        if result.returncode != 2 or result.stdout or result.stderr != INVALID_ROOT + "\n":
            print("self-test: expected one diagnostic and exit 2 outside a Git work tree", file=sys.stderr)
            failures += 1
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for rel, (text, _) in cases.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text, encoding="utf-8")
        track_fixtures(root)
        scratch = root / "Sources/A/Scratch.swift"
        scratch.write_text(cases["Sources/A/Call.swift"][0], encoding="utf-8")
        findings = check(root)
        if any(f.startswith("Sources/A/Scratch.swift:") for f in findings):
            print("self-test: scanned an untracked file", file=sys.stderr)
            failures += 1
        for rel, (_, expected) in cases.items():
            got = sum(1 for f in findings if f.startswith(rel + ":"))
            if got != expected:
                print(f"self-test: {rel}: {got} finding(s), expected {expected}", file=sys.stderr)
                failures += 1
        multiline = [f for f in findings if f.startswith("Sources/A/Multiline.swift:")]
        if multiline and not multiline[0].startswith("Sources/A/Multiline.swift:1:"):
            print(f"self-test: the multiline call's line is wrong: {multiline[0]}", file=sys.stderr)
            failures += 1
    # A third call in the wrappers' own file is refused: the allowance is exact.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        rel = "Sources/SwiftStateTreeTransport/TransportAdapter+Membership.swift"
        (root / rel).parent.mkdir(parents=True)
        (root / rel).write_text("".join(f"func w{i}() async {{ await _registerSessionQueued(sessionID: s) }}\n" for i in range(3)), encoding="utf-8")
        track_fixtures(root)
        third = check(root)
        if len(third) != 1 or "3 call(s)" not in third[0]:
            print(f"self-test: a third call in the wrappers' file: {third}", file=sys.stderr)
            failures += 1
    if failures:
        return 1
    print("check-register-session-callers: self-test passed")
    return 0


def main(argv: list[str]) -> int:
    args = argv[1:]
    if args == ["--self-test"]:
        return self_test()
    if len(args) > 1 or (args and args[0].startswith("-")):
        print(__doc__.strip().splitlines()[-2], file=sys.stderr)
        return 2
    root = Path(args[0]) if args else Path(__file__).resolve().parent.parent
    try:
        findings = check(root)
    except (subprocess.CalledProcessError, FileNotFoundError, NotADirectoryError):
        print(INVALID_ROOT, file=sys.stderr)
        return 2
    for finding in findings:
        print(finding)
    if findings:
        return 1
    print("check-register-session-callers: no caller outside Tests/")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
