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

What it reads: every `.swift` file under the repository root outside `Tests/`, `Notes/` (a
plan's probe sources run as tests), `.build/`, `node_modules/` and hidden directories, with
`//` and `/* */` comments removed. It matches the labeled form `registerSession(sessionID:`
(spaces and newlines allowed between the tokens), which is the adapter's; the transport's
`registerSession(_:for:)` takes its session unlabeled and doesn't match. The adapter's own
declarations (`func registerSession(`) are skipped. It can't see an unapplied reference
(`adapter.registerSession` stored without its labels) or a call built from strings; review
covers those.

Usage: scripts/check-register-session-callers.py [--self-test] [repo root]
Exit: 0 no caller, 1 a caller found (one line each), 2 usage.
"""
import re
import sys
import tempfile
from pathlib import Path

CALL = re.compile(r"\bregisterSession\s*\(\s*sessionID\s*:")
DECLARATION = re.compile(r"\bfunc\s+$")
SKIP_DIRS = {"Tests", "Notes", ".build", "node_modules"}
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
LINE_COMMENT = re.compile(r"//[^\n]*")


def strip_comments(text: str) -> str:
    """Comments blanked, newlines kept, so a finding's line number is the file's."""
    text = BLOCK_COMMENT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)
    return LINE_COMMENT.sub("", text)


def swift_files(root: Path):
    for path in sorted(root.rglob("*.swift")):
        parts = path.relative_to(root).parts[:-1]
        if any(p in SKIP_DIRS or p.startswith(".") for p in parts):
            continue
        yield path


def check(root: Path) -> list[str]:
    findings = []
    for path in swift_files(root):
        text = strip_comments(path.read_text(encoding="utf-8"))
        for match in CALL.finditer(text):
            if DECLARATION.search(text[max(0, match.start() - 16):match.start()]):
                continue
            line = text.count("\n", 0, match.start()) + 1
            findings.append(
                f"{path.relative_to(root).as_posix()}:{line}: calls the adapter's test-only "
                "registerSession(sessionID:...) outside Tests/ (#1312 q2g: a production caller "
                "needs q2g's fix (a) first; see Notes/plans/2026-12-14-action-reply-fence.md)"
            )
    return findings


def self_test() -> int:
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
        ".build/x/Call.swift": ("await adapter.registerSession(sessionID: s, clientID: c, playerID: p, authInfo: nil)\n", 0),
    }
    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for rel, (text, _) in cases.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text, encoding="utf-8")
        findings = check(root)
        for rel, (_, expected) in cases.items():
            got = sum(1 for f in findings if f.startswith(rel + ":"))
            if got != expected:
                print(f"self-test: {rel}: {got} finding(s), expected {expected}", file=sys.stderr)
                failures += 1
        multiline = [f for f in findings if f.startswith("Sources/A/Multiline.swift:")]
        if multiline and not multiline[0].startswith("Sources/A/Multiline.swift:1:"):
            print(f"self-test: the multiline call's line is wrong: {multiline[0]}", file=sys.stderr)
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
    findings = check(root)
    for finding in findings:
        print(finding)
    if findings:
        return 1
    print("check-register-session-callers: no caller outside Tests/")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
