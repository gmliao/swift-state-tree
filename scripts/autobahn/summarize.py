#!/usr/bin/env python3
"""Summarizes an Autobahn|Testsuite report: cases by result, by section, and the FAILED ids.

A case's result is the worse of its `behavior` (the data exchange) and its `behaviorClose` (the
closing handshake), in the order FAILED, UNIMPLEMENTED, NON-STRICT, INFORMATIONAL, OK.
`behaviorClose` can carry Autobahn's close-specific verdicts (`WRONG CODE`, `UNCLEAN`,
`FAILED BY CLIENT`); these are normalized to their severity equivalents before the comparison.

The script also validates the index: it exits non-zero unless the index contains exactly one
agent (EXPECTED_AGENT), that agent has exactly EXPECTED_CASE_COUNT cases, and every case has
both `behavior` and `behaviorClose`.

Usage: summarize.py <reports/servers/index.json>
           [--failed-only | --expected-failures [--current <file>] [--output <file>]
            | --check-expected <expected-failures.txt>]
With --failed-only it prints just the FAILED case ids, one per line, sorted by section.
With --expected-failures it prints the FAILED cases as "<case id> <cause>" lines, the format of
expected-failures.txt. A cause is a guess from the case's report file (next to index.json):
  text-as-binary       the echo has the right payload in a binary frame where the case sent text
                       (the server sends every frame as binary, #798), and nothing else differs;
  guess:reserved-bits  section 3: a frame with RSV bits set wasn't failed;
  guess:reserved-opcode  section 4: a frame with a reserved opcode wasn't failed;
  guess:fragmentation  section 5: a bad fragment sequence wasn't failed, or fragments with pings
                       between them came back differently;
  guess:utf8           section 6: invalid UTF-8 in a text message wasn't failed with 1007;
  guess:close-code     section 7: an invalid close code or payload wasn't answered with 1002;
  guess:utf8-close-reason  section 7, specifically an invalid UTF-8 close reason;
  other                anything else.
It also keeps the `timing` lines of the current list (--current, by default expected-failures.txt
next to this script), whether their case failed in this run or not: a timing case passes on most
runs (#1014), and its line is needed for the runs where it fails. An empty current list file is
an error (exit 2): it is what `... > expected-failures.txt` leaves, since the shell truncates the
file before this script reads it. To write the list again, use --output <file>: the script reads
the current list first, keeps the file's leading `#` comments, and replaces the file through a
temporary file in the same directory. --current and --output go with --expected-failures only. A
case id listed twice is a warning; the last line's cause counts.
With --check-expected <file> it is the gate: it prints nothing on success and exits GATE_EXIT (10)
when a FAILED case isn't listed in <file> (the first token of each line; blank lines and `#`
comments are skipped). A listed case that isn't FAILED is a warning on stderr, not a failure, so a
fix doesn't need the list edited in the same run (drop it in the same change). A listed `timing`
case that isn't FAILED is only a note: it passes on most runs, and its line stays. A listed
`timing` case that isn't in the run at all (renamed or removed upstream) gets its own note, since
nothing else would tell you to drop that line by hand. NON-STRICT,
INFORMATIONAL and UNIMPLEMENTED never fail it.
Causes prefixed `guess:` are derived from the section number, not from the case report; they may
be wrong for individual cases.
"""
import json
import os
import sys
import tempfile
from collections import Counter, defaultdict

SEVERITY = ["FAILED", "UNIMPLEMENTED", "NON-STRICT", "INFORMATIONAL", "OK"]

# Autobahn close-specific verdicts not in SEVERITY; mapped to their severity equivalent.
CLOSE_VERDICT_MAP = {
    "WRONG CODE": "NON-STRICT",   # wrong close code, but connection closed
    "UNCLEAN": "FAILED",          # close handshake not completed
    "FAILED BY CLIENT": "NON-STRICT",  # Autobahn client couldn't complete close
}

# Cases that run today with the config in fuzzingclient.json (all except 9.*, 12.*, 13.*).
EXPECTED_CASE_COUNT = 247
# Agent name configured in fuzzingclient.json.
EXPECTED_AGENT = "SwiftStateTreeNIO"
# Exit status of --check-expected when a FAILED case isn't listed. (7 is run.sh's "the harness
# exited mid-suite", 8 and 9 are the index validation below.)
GATE_EXIT = 10
# The cause of a case that fails only on some runs (#1014): its line stays when the case passes.
TIMING = "timing"
DEFAULT_LIST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "expected-failures.txt")


def case_key(case_id: str):
    return [int(part) for part in case_id.split(".")]


def case_key_or_zero(case_id: str):
    try:
        return case_key(case_id)
    except ValueError:
        return [0]


def result_of(entry: dict) -> str:
    behavior = entry.get("behavior", "OK")
    close = entry.get("behaviorClose", "OK")
    close = CLOSE_VERDICT_MAP.get(close, close)
    results = [behavior, close]
    for result in SEVERITY:
        if result in results:
            return result
    return results[0]


SECTION_CAUSE = {
    "3": "guess:reserved-bits",
    "4": "guess:reserved-opcode",
    "5": "guess:fragmentation",
    "6": "guess:utf8",
    "7": "guess:close-code",
}

# Per-case overrides that contradict the section-level guess.
CASE_OVERRIDES = {
    # 7.5.1: code 1000 with an invalid UTF-8 reason; expected 1007/1002, not 1002 alone.
    "7.5.1": "guess:utf8-close-reason",
}


def cause_of(case_id: str, entry: dict, index_dir: str) -> str:
    """A guess at why a FAILED case failed; see the module's docstring."""
    if case_id in CASE_OVERRIDES:
        return CASE_OVERRIDES[case_id]
    try:
        with open(os.path.join(index_dir, entry["reportfile"]), encoding="utf-8") as f:
            report = json.load(f)
        expected = report["expected"].get("OK", [])
        received = report["received"]
        pairs = lambda events: [tuple(event[:2]) for event in events]
        flags = lambda events: [event[2] for event in events if event[0] == "message"]
        if (expected and pairs(expected) == pairs(received)
                and flags(expected) != flags(received)):
            return "text-as-binary"
    except (OSError, KeyError, ValueError):
        pass
    return SECTION_CAUSE.get(case_id.split(".")[0], "other")


def read_listed(path: str) -> dict[str, str]:
    """The cases of an expected-failures file, id -> cause: the first token of each non-comment
    line, and its second ("" if none). An id listed twice is a warning on stderr; the last line's
    cause counts."""
    listed = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            tokens = line.split()
            if tokens and not tokens[0].startswith("#"):
                cause = tokens[1] if len(tokens) > 1 else ""
                if tokens[0] in listed:
                    print(f"summarize: warning: {os.path.basename(path)} lists {tokens[0]} twice "
                          f"({listed[tokens[0]] or 'no cause'}, then {cause or 'no cause'}); "
                          f"the last line counts", file=sys.stderr)
                listed[tokens[0]] = cause
    return listed


def leading_comments(path: str) -> list[str]:
    """The `#` comment and blank lines at the top of a list file, before its first case line."""
    header = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.strip() and not line.lstrip().startswith("#"):
                break
            header.append(line.rstrip("\n"))
    return header


def write_replacing(path: str, lines: list[str]) -> None:
    """Writes `lines` to `path` through a temporary file in its directory, then renames it over
    `path`: the old file stays whole until the new one is complete."""
    directory = os.path.dirname(os.path.abspath(path))
    fd, temporary = tempfile.mkstemp(prefix=".expected-failures.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write("".join(f"{line}\n" for line in lines))
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def main(argv: list[str]) -> int:
    check_path = None
    if "--check-expected" in argv:
        position = argv.index("--check-expected")
        if position + 1 >= len(argv):
            print(__doc__, file=sys.stderr)
            return 2
        check_path = argv[position + 1]
        argv = argv[:position] + argv[position + 2:]
    current_path = None
    if "--current" in argv:
        position = argv.index("--current")
        if position + 1 >= len(argv):
            print(__doc__, file=sys.stderr)
            return 2
        current_path = argv[position + 1]
        argv = argv[:position] + argv[position + 2:]
    output_path = None
    if "--output" in argv:
        position = argv.index("--output")
        if position + 1 >= len(argv):
            print(__doc__, file=sys.stderr)
            return 2
        output_path = argv[position + 1]
        argv = argv[:position] + argv[position + 2:]
    failed_only = "--failed-only" in argv
    expected_failures = "--expected-failures" in argv
    if (current_path is not None or output_path is not None) and not expected_failures:
        print("summarize: --current and --output go with --expected-failures only", file=sys.stderr)
        return 2
    paths = [arg for arg in argv[1:] if not arg.startswith("--")]
    if len(paths) != 1:
        print(__doc__, file=sys.stderr)
        return 2
    with open(paths[0], encoding="utf-8") as f:
        index = json.load(f)

    agents = list(index.keys())
    if agents != [EXPECTED_AGENT]:
        print(
            f"summarize: expected one agent ({EXPECTED_AGENT!r}), got {agents!r}",
            file=sys.stderr,
        )
        return 8

    for agent, cases in index.items():
        # Validate completeness before summarizing.
        if len(cases) != EXPECTED_CASE_COUNT:
            print(
                f"summarize: {agent}: expected {EXPECTED_CASE_COUNT} cases, got {len(cases)}",
                file=sys.stderr,
            )
            return 8
        missing = [
            cid for cid, entry in cases.items()
            if "behavior" not in entry or "behaviorClose" not in entry
        ]
        if missing:
            print(
                f"summarize: {agent}: missing behavior/behaviorClose in {missing[:5]}"
                + (" ..." if len(missing) > 5 else ""),
                file=sys.stderr,
            )
            return 9

    for agent, cases in index.items():
        results = {case_id: result_of(entry) for case_id, entry in cases.items()}
        failed = sorted((c for c, r in results.items() if r == "FAILED"), key=case_key)
        if failed_only:
            print("\n".join(failed))
            continue
        if check_path is not None:
            try:
                listed = read_listed(check_path)
            except OSError as error:
                print(f"summarize: can't read {check_path}: {error}", file=sys.stderr)
                return 2
            unlisted = [c for c in failed if c not in listed]
            passed = [c for c in listed if results.get(c) != "FAILED"]
            timing = sorted((c for c in passed if listed[c] == TIMING and c in results),
                            key=case_key_or_zero)
            absent = sorted((c for c in passed if listed[c] == TIMING and c not in results),
                            key=case_key_or_zero)
            fixed = sorted((c for c in passed if listed[c] != TIMING), key=case_key_or_zero)
            if timing:
                print(f"summarize: note: timing lines in {os.path.basename(check_path)} not FAILED "
                      f"this run: {', '.join(timing)} (they fail on some runs only; keep them)",
                      file=sys.stderr)
            if absent:
                print(f"summarize: note: timing lines in {os.path.basename(check_path)} whose case "
                      f"isn't in this run at all: {', '.join(absent)} (renamed or removed upstream? "
                      f"drop them by hand)", file=sys.stderr)
            if fixed:
                print(f"summarize: warning: listed in {os.path.basename(check_path)} but not "
                      f"FAILED: {', '.join(fixed)} (drop them from the list in the same change)",
                      file=sys.stderr)
            if unlisted:
                print(f"summarize: FAILED and not listed in {os.path.basename(check_path)}: "
                      f"{', '.join(unlisted)}", file=sys.stderr)
                return GATE_EXIT
            continue
        if expected_failures:
            index_dir = os.path.dirname(os.path.abspath(paths[0]))
            source = current_path if current_path is not None else (
                DEFAULT_LIST if os.path.exists(DEFAULT_LIST) else None)
            try:
                if source is not None and os.path.getsize(source) == 0:
                    print(f"summarize: {source} is empty: a shell redirect into the list truncates "
                          f"it before this script reads it; write it with --output instead",
                          file=sys.stderr)
                    return 2
                current = read_listed(source) if source is not None else {}
                header = leading_comments(source) if source is not None else []
            except OSError as error:
                print(f"summarize: can't read {source}: {error}", file=sys.stderr)
                return 2
            # The current list's timing lines stay, failed this run or not, with their cause.
            timing = {c for c, cause in current.items() if cause == TIMING}
            lines = []
            for case_id in sorted(set(failed) | timing, key=case_key_or_zero):
                cause = TIMING if case_id in timing else cause_of(case_id, cases[case_id], index_dir)
                lines.append(f"{case_id} {cause}")
            if output_path is None:
                for line in lines:
                    print(line)
            else:
                try:
                    write_replacing(output_path, header + lines)
                except OSError as error:
                    print(f"summarize: can't write {output_path}: {error}", file=sys.stderr)
                    return 2
            continue
        total = Counter(results.values())
        by_section: dict[str, Counter] = defaultdict(Counter)
        for case_id, result in results.items():
            by_section[case_id.split(".")[0]][result] += 1

        print(f"Autobahn|Testsuite summary for {agent}: {len(results)} cases")
        print("  " + ", ".join(f"{name}: {total.get(name, 0)}" for name in SEVERITY))
        print()
        print("  section  cases  " + "  ".join(f"{name:>13}" for name in SEVERITY))
        for section in sorted(by_section, key=int):
            counts = by_section[section]
            print(f"  {section:>7}  {sum(counts.values()):>5}  "
                  + "  ".join(f"{counts.get(name, 0):>13}" for name in SEVERITY))
        print()
        print(f"  FAILED ({len(failed)}): " + (", ".join(failed) if failed else "none"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
