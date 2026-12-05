#!/usr/bin/env python3
"""Every local reusable-workflow call grants what the called workflow's jobs ask for.

A job that calls a workflow of this repository (`uses: ./.github/workflows/X.yml`) gives the called
jobs at most its own token grant. When the run starts, GitHub checks every `permissions:` block of
the called workflow (its workflow-level block and each job's block, whatever the job's `if:`
says) against that grant, and one block asking for more fails the whole run: `startup_failure`,
no jobs (#1079). The callee's own push and pull request runs never see it, and the caller's path
filter may not fire on a callee-only change, so the failure first shows on main (the Nightly of
2026-12-04, fixed by #1078).

For each calling job the check takes its effective grant:
  - the job's own `permissions:`, else
  - its workflow's `permissions:`, else
  - the repository default (`--repo-default`, `read` unless given: the restricted default,
    `contents: read` and `packages: read`; `write` is every scope at write). The repository's
    setting (Settings > Actions > General > Workflow permissions) was `read` on 2026-12-05.
It then compares every block of the called workflow with that grant, scope by scope
(none < read < write; `read-all` and `write-all` set every scope, `{}` none, and a block leaves
the scopes it doesn't name at none), and fails naming the call chain, the block and the scope.
A called job that itself calls a local workflow passes on what it can have: its own block (else
its workflow's) capped by the grant it got, or that grant when it has neither, and the check
follows the call. A workflow whose only event is `workflow_call` never runs on its own, so its
calls are checked only from its callers; one with other events is also checked as a caller with its
own grant. External calls (`uses: owner/repo/...@ref`) are out of scope, except that a call naming
this repository (GITHUB_REPOSITORY, else the origin remote) is refused: it runs the callee at that
ref, which the check can't read, so a call into this repository must be `./`. When the name is
unknown (no GITHUB_REPOSITORY, no git, no origin or a local-path one), every external call is
refused. A known limit: in a fork's clone, origin names the fork, so a call naming the upstream
passes pre-push; CI sets GITHUB_REPOSITORY.

The reader is narrow and strict, for this repository's layout (no YAML library: the hook's
container has none). Top-level keys at column 0, jobs at two spaces under `jobs:`, a job's keys at
the indent of its first key (a line between that and the job's is refused), a block's scope lines
two spaces deeper than its `permissions:` key, or the block on the
key's line as `read-all`, `write-all`, `{}` or a one-line `{ scope: level, ... }`; the events
of `on:` at two spaces (`event:` or `- event`), or on its line (one event or a `[ ... ]` list). A permissions
line it can't read (an unknown scope or level, another indent, a tab, a duplicate, an empty
block), a jobs line it doesn't know, a near-miss of a job's `permissions:` or `uses:` key (spaced
before the colon), a job key line starting with a quote, `?`, `<<`, `{`, `[`, `&`, `*` or `!`, a
`uses` value other than `./.github/workflows/<file>` or `owner/repo/.github/workflows/<file>@ref`
(quotes allowed) or a call cycle is Unreadable (exit 2), never a pass: strict means refusing a
near-miss, not skipping it, and every value the reader branches on has an allowlisted shape.

Usage: scripts/check-workflow-permissions.py [--self-test] [--repo-default read|write] [repo root]
Exit: 0 every call grants enough, 1 a call grants less than a callee asks, 2 unreadable or usage.
"""
import contextlib
import io
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

WORKFLOWS = ".github/workflows"
SCOPES = ("actions", "attestations", "checks", "contents", "deployments", "discussions", "id-token",
          "issues", "models", "packages", "pages", "pull-requests", "repository-projects",
          "security-events", "statuses")
LEVELS = {"none": 0, "read": 1, "write": 2}
NAMES = {v: k for k, v in LEVELS.items()}
KEY = re.compile(r"([A-Za-z0-9_-]+|'on'|\"on\"):(?:\s+(.*?))?\s*$")
JOB = re.compile(r"  ([A-Za-z0-9_-]+):\s*(?:#.*)?$")
SCOPE_LINE = re.compile(r"([a-z-]+):\s*([a-z]+)\s*(?:#.*)?$")
FLOW = re.compile(r"\{\s*(.*?)\s*\}")
LOCAL_CALL = re.compile(r"\./\.github/workflows/([A-Za-z0-9_.-]+\.ya?ml)")
EXTERNAL_CALL = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml@[A-Za-z0-9_./-]+")
# A GitHub origin only: a local path or another host names no GitHub repository.
REMOTE = re.compile(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
                    r"([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?")
# Job key lines that start like this are refused: a complex key, a merge key, a flow mapping or
# sequence as the job's body, an anchor, alias or tag, a quoted key.
KEY_REFUSED = ("?", "<<", "{", "[", "&", "*", "!", '"', "'")
TRAILING_COMMENT = re.compile(r"\s+#.*$")
NEAR_KEY = re.compile(r"""\s*["']?\s*(?:permissions|uses)\s*["']?\s*:""")
EVENT = re.compile(r"  (?:- )?([a-z_]+)(?::.*)?")
EVENT_LIST = re.compile(r"\[\s*([a-z_]+(?:\s*,\s*[a-z_]+)*)\s*\]|([a-z_]+)")


class Unreadable(Exception):
    """A workflow layout the strict reader refuses."""


def uniform(level: int) -> dict:
    return {s: level for s in SCOPES}


def repo_default(kind: str) -> dict:
    if kind == "write":
        return uniform(LEVELS["write"])
    grant = uniform(LEVELS["none"])
    grant["contents"] = grant["packages"] = LEVELS["read"]
    return grant


def scope_level(where: str, scope: str, level: str, grant: dict) -> None:
    if scope not in SCOPES:
        raise Unreadable(f"{where}: a scope the reader doesn't know: {scope!r}")
    if level not in LEVELS:
        raise Unreadable(f"{where}: a level the reader doesn't know: {scope}: {level!r}")
    if scope in grant:
        raise Unreadable(f"{where}: {scope} given twice")
    grant[scope] = LEVELS[level]


def complete(named: dict) -> dict:
    """A block's grant: the scopes it names, none for the rest."""
    return {s: named.get(s, LEVELS["none"]) for s in SCOPES}


def inline_block(where: str, value: str):
    """The grant a `permissions:` value on the key's line gives, or None for a block below it."""
    value = TRAILING_COMMENT.sub("", value or "").strip()
    if not value:
        return None
    if value in ("read-all", "write-all"):
        return uniform(LEVELS[value[:-4]])
    m = FLOW.fullmatch(value)
    if not m:
        raise Unreadable(f"{where}: a permissions value the reader doesn't know: {value!r}")
    named = {}
    for part in filter(None, (p.strip() for p in m.group(1).split(","))):
        sm = SCOPE_LINE.fullmatch(part)
        if not sm:
            raise Unreadable(f"{where}: a permissions entry the reader doesn't know: {part!r}")
        scope_level(where, sm.group(1), sm.group(2), named)
    return complete(named)


def read_workflow(name: str, text: str) -> dict:
    """{'events': {...}, 'permissions': grant or None,
    'jobs': {job: {'permissions': grant or None, 'uses': str or None}}}"""
    wf = {"events": set(), "permissions": None, "jobs": {}}
    section = None
    block = None  # (indent of its scope lines, the dict being filled, where, setter)
    job = None
    key_indent = None  # the current job's key indent, from its first key
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        lead = line[:len(line) - len(line.lstrip(" \t"))]
        indent = len(lead)
        where = f"{name}:{number}"
        if "\t" in lead and (indent <= (key_indent or 4) + 2 or block is not None):
            raise Unreadable(f"{where}: a tab the reader doesn't read")
        if block is not None:
            scope_indent, named, block_where, setter = block
            if indent == scope_indent:
                sm = SCOPE_LINE.fullmatch(line[indent:])
                if not sm:
                    raise Unreadable(f"{where}: a permissions line the reader doesn't know: {line.strip()!r}")
                scope_level(where, sm.group(1), sm.group(2), named)
                continue
            if indent > scope_indent - 2:
                raise Unreadable(f"{where}: a permissions line at an indent the reader doesn't read: {line.strip()!r}")
            if not named:
                raise Unreadable(f"{block_where}: a permissions block with no scope")
            setter(complete(named))
            block = None
        if indent == 0:
            m = KEY.fullmatch(line)
            if not m:
                raise Unreadable(f"{where}: a top-level line the reader doesn't know: {line.strip()!r}")
            section, job = m.group(1), None
            if section == "permissions":
                if wf["permissions"] is not None:
                    raise Unreadable(f"{where}: permissions given twice")
                grant = inline_block(where, m.group(2))
                if grant is None:
                    block = (2, {}, where, lambda g: wf.__setitem__("permissions", g))
                else:
                    wf["permissions"] = grant
            elif section == "jobs" and TRAILING_COMMENT.sub("", m.group(2) or "").strip():
                raise Unreadable(f"{where}: jobs on one line")
            elif section in ("on", "'on'", '"on"'):
                section = "on"
                value = TRAILING_COMMENT.sub("", m.group(2) or "").strip()
                if value:
                    em = EVENT_LIST.fullmatch(value)
                    if not em:
                        raise Unreadable(f"{where}: an on: value the reader doesn't know: {value!r}")
                    wf["events"].update(e.strip() for e in (em.group(1) or em.group(2)).split(","))
            continue
        if section == "on":
            # The events, at two spaces: `event:` keys or `- event` items; their own keys deeper.
            if indent == 2:
                em = EVENT.fullmatch(TRAILING_COMMENT.sub("", line))
                if not em:
                    raise Unreadable(f"{where}: an event line the reader doesn't know: {line.strip()!r}")
                wf["events"].add(em.group(1))
            elif indent < 2:
                raise Unreadable(f"{where}: an on: line the reader doesn't know: {line.strip()!r}")
            continue
        if section != "jobs":
            continue
        if indent <= 2 or job is None:
            m = JOB.fullmatch(line)
            if indent != 2 or not m:
                raise Unreadable(f"{where}: a jobs line the reader doesn't know: {line.strip()!r}")
            job, key_indent = m.group(1), None
            if job in wf["jobs"]:
                raise Unreadable(f"{where}: job {job} given twice")
            wf["jobs"][job] = {"permissions": None, "uses": None}
            continue
        # The job's keys sit at the indent of its first key; a line between that and the job's own
        # is refused, deeper lines (a key's value, a step's keys) are skipped.
        if key_indent is None:
            key_indent = indent
        if indent < key_indent:
            raise Unreadable(f"{where}: a job line at an indent the reader doesn't read: {line.strip()!r}")
        if indent != key_indent:
            continue
        entry = wf["jobs"][job]
        body = line[key_indent:]
        if not (body.startswith("permissions:") or body.startswith("uses:")):
            # Strict means refusing a near-miss, not skipping it: a spaced form of either key, a
            # quoted key (an escape can spell `uses`), a complex key, a merge key, an anchor, alias
            # or tag, or a flow mapping as the job's body is YAML GitHub reads, and the reader doesn't.
            if NEAR_KEY.match(body) or body.startswith(KEY_REFUSED):
                raise Unreadable(f"{where}: a job key form the reader doesn't read: {body.strip()!r}")
            continue
        if body.startswith("permissions:"):
            if entry["permissions"] is not None:
                raise Unreadable(f"{where}: permissions given twice in job {job}")
            grant = inline_block(where, body[len("permissions:"):])
            if grant is None:
                block = (key_indent + 2, {}, where, lambda g, e=entry: e.__setitem__("permissions", g))
            else:
                entry["permissions"] = grant
        elif body.startswith("uses:"):
            if entry["uses"] is not None:
                raise Unreadable(f"{where}: uses given twice in job {job}")
            value = TRAILING_COMMENT.sub("", body[len("uses:"):]).strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                value = value[1:-1]
            # Every value the reader branches on has an allowlisted shape: a local or an external
            # workflow call. Anything else (an anchor, alias or tag, a block scalar, another path)
            # is refused, never taken as external and skipped.
            if not (LOCAL_CALL.fullmatch(value) or EXTERNAL_CALL.fullmatch(value)):
                raise Unreadable(f"{where}: a uses value the reader doesn't know in job {job}: {value!r}")
            entry["uses"] = value
    if block is not None:
        if not block[1]:
            raise Unreadable(f"{block[2]}: a permissions block with no scope")
        block[3](complete(block[1]))
    if not wf["events"]:
        raise Unreadable(f"{name}: no on: events")
    return wf


def local_target(name: str, job: str, uses):
    """The called workflow's file name for a local call, None for none or an external one (the
    reader admitted only those two shapes)."""
    m = LOCAL_CALL.fullmatch(uses) if uses is not None else None
    return m.group(1) if m else None


def capped(own, grant: dict) -> dict:
    return dict(grant) if own is None else {s: min(own[s], grant[s]) for s in SCOPES}


def own_repository(root: Path):
    """This repository's `owner/name`: GITHUB_REPOSITORY in CI, else the origin remote's URL, else
    None (no git, no origin, a local-path origin), and then every external call is refused."""
    name = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if not name:
        try:
            out = subprocess.run(["git", "-C", str(root), "remote", "get-url", "origin"],
                                 capture_output=True, text=True, encoding="utf-8")
        except OSError:
            return None
        m = REMOTE.fullmatch(out.stdout.strip()) if out.returncode == 0 else None
        name = m.group(1) if m else ""
    return name.lower() or None


def findings(root: Path, default: str = "read", own=None) -> list:
    folder = root / WORKFLOWS
    cache = {}

    def load(file_name: str):
        if file_name not in cache:
            path = folder / file_name
            wf = read_workflow(file_name, path.read_text(encoding="utf-8")) if path.is_file() else None
            for job, entry in (wf["jobs"].items() if wf else ()):
                # This repository called by name runs the callee at that ref, which the check can't
                # read: refused, so a call into this repository is always `./` and always checked.
                # With the own name unknown, no external call can be told apart from one: all are
                # refused (fail closed; CI always sets GITHUB_REPOSITORY).
                if not (entry["uses"] and EXTERNAL_CALL.fullmatch(entry["uses"])):
                    continue
                if own is None:
                    raise Unreadable(f"{file_name} job {job} calls {entry['uses']!r}, and this repository's "
                                     "name is unknown (no GITHUB_REPOSITORY, no GitHub origin remote)")
                if "/".join(entry["uses"].split("/")[:2]).lower() == own:
                    raise Unreadable(f"{file_name} job {job} calls this repository by name, "
                                     f"{entry['uses']!r}: call it as ./{WORKFLOWS}/<file>")
            cache[file_name] = wf
        return cache[file_name]

    problems = []

    def visit(file_name: str, grant: dict, chain: list, files: list) -> None:
        if file_name in files:
            raise Unreadable(f"a call cycle: {' -> '.join(chain)} -> {file_name}")
        wf = load(file_name)
        if wf is None:
            problems.append(f"{' -> '.join(chain)} calls {file_name}, which isn't in {WORKFLOWS}/")
            return
        blocks = [("workflow-level permissions", wf["permissions"])]
        blocks += [(f"job {job}", entry["permissions"]) for job, entry in wf["jobs"].items()]
        for where, asked in blocks:
            if asked is None:
                continue
            for s in SCOPES:
                if asked[s] > grant[s]:
                    problems.append(f"{' -> '.join(chain)} -> {file_name} {where} asks {s}: {NAMES[asked[s]]}, "
                                    f"the call grants {s}: {NAMES[grant[s]]}")
        for job, entry in wf["jobs"].items():
            target = local_target(file_name, job, entry["uses"])
            if target is not None:
                own = entry["permissions"] if entry["permissions"] is not None else wf["permissions"]
                visit(target, capped(own, grant), chain + [f"{file_name} job {job}"], files + [file_name])

    names = sorted(p.name for p in folder.iterdir() if p.is_file() and p.suffix in (".yml", ".yaml"))
    for file_name in names:
        wf = load(file_name)
        if wf["events"] == {"workflow_call"}:
            continue  # runs only when called: its calls are checked from its callers, with their grant
        for job, entry in wf["jobs"].items():
            target = local_target(file_name, job, entry["uses"])
            if target is None:
                continue
            grant = entry["permissions"] or wf["permissions"] or repo_default(default)
            visit(target, grant, [f"{file_name} job {job}"], [file_name])
    return problems


def check(root: Path, default: str = "read", own=None) -> int:
    try:
        problems = findings(root, default, own if own is not None else own_repository(root))
    except Unreadable as e:
        print(f"check-workflow-permissions: unreadable: {e}", file=sys.stderr)
        return 2
    if problems:
        for p in problems:
            print(f"  {p}", file=sys.stderr)
        print(f"check-workflow-permissions: {len(problems)} problem(s): a called workflow asks for more than "
              "its caller grants (GitHub fails the run at startup); grant it in the calling job, or ask less",
              file=sys.stderr)
        return 1
    print("check-workflow-permissions: every local workflow call grants what its callee asks")
    return 0


CALLER = """name: Caller
on:
  schedule:
    - cron: '0 19 * * *'
{wf_perms}
jobs:
  gate:
    runs-on: ubuntu-22.04
    steps:
    - uses: ./.github/actions/not-a-call
    - run: echo
  call:
    needs: gate
{job_perms}
    uses: ./.github/workflows/callee.yml
    with:
      full_matrix: true
"""

CALLEE = """name: Callee
on:
  workflow_call:
    inputs:
      full_matrix:
        type: boolean
{wf_perms}
jobs:
  prose-gate:
    runs-on: ubuntu-22.04
{job_perms}
    steps:
    - run: |
        echo "permissions: write-all"
  build:
    runs-on: ubuntu-22.04
    steps:
    - run: echo
"""

READ = "permissions:\n  contents: read"
OWN = "me/repo"  # the fixtures' own repository, for the self-call refusal
GATE = "    permissions:\n      contents: read\n      actions: write"


def caller(wf_perms="", job_perms=""):
    return CALLER.format(wf_perms=wf_perms, job_perms=job_perms)


def callee(wf_perms="", job_perms=""):
    return CALLEE.format(wf_perms=wf_perms, job_perms=job_perms)


def self_test() -> bool:
    # (name, {workflow file: text}, repo default, expected: finding count, or the substrings each
    # finding must hold in order, or "unreadable")
    cases = [
        # Today's case (#1079): nightly grants contents: read at workflow level, the callee's
        # prose-gate asks actions: write.
        ("prose-gate asks more than the workflow-level grant",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms=GATE)}, "read",
         ["caller.yml job call -> callee.yml job prose-gate asks actions: write, the call grants actions: none"]),
        ("the calling job grants it (#1078)",
         {"caller.yml": caller(READ, GATE), "callee.yml": callee(job_perms=GATE)}, "read", 0),
        ("the job's grant replaces the workflow's, it doesn't add to it",
         {"caller.yml": caller("permissions: write-all", "    permissions:\n      contents: read"),
          "callee.yml": callee(job_perms=GATE)}, "read", ["actions: write, the call grants actions: none"]),
        ("a callee with no blocks", {"caller.yml": caller(READ), "callee.yml": callee()}, "read", 0),
        ("equal grants pass",
         {"caller.yml": caller("permissions:\n  contents: read\n  actions: write"), "callee.yml": callee(job_perms=GATE)},
         "read", 0),
        ("read below write: a callee asking write of a read grant",
         {"caller.yml": caller("permissions:\n  contents: read\n  actions: read"), "callee.yml": callee(job_perms=GATE)},
         "read", ["actions: write, the call grants actions: read"]),
        ("a callee's workflow-level block is checked too",
         {"caller.yml": caller(READ), "callee.yml": callee("permissions:\n  issues: write")}, "read",
         ["callee.yml workflow-level permissions asks issues: write"]),
        ("read-all expands to every scope",
         {"caller.yml": caller("permissions: read-all"), "callee.yml": callee(job_perms="    permissions: read-all")},
         "read", 0),
        ("write-all asked of read-all fails every scope",
         {"caller.yml": caller("permissions: read-all"), "callee.yml": callee(job_perms="    permissions: write-all")},
         "read", len(SCOPES)),
        ("write-all grants everything",
         {"caller.yml": caller("permissions: write-all"), "callee.yml": callee(job_perms="    permissions: write-all")},
         "read", 0),
        ("{} grants nothing",
         {"caller.yml": caller("permissions: {}"), "callee.yml": callee(job_perms="    permissions:\n      contents: read")},
         "read", ["contents: read, the call grants contents: none"]),
        ("a one-line flow block",
         {"caller.yml": caller("permissions: { contents: read, actions: write }"), "callee.yml": callee(job_perms=GATE)},
         "read", 0),
        ("no block anywhere: the restricted repository default reads contents",
         {"caller.yml": caller(), "callee.yml": callee(job_perms="    permissions:\n      contents: read")}, "read", 0),
        ("no block anywhere: the restricted repository default doesn't write actions",
         {"caller.yml": caller(), "callee.yml": callee(job_perms=GATE)}, "read",
         ["actions: write, the call grants actions: none"]),
        ("no block anywhere: the permissive repository default writes",
         {"caller.yml": caller(), "callee.yml": callee(job_perms=GATE)}, "write", 0),
        ("an external call is out of scope",
         {"caller.yml": caller(READ).replace("./.github/workflows/callee.yml", "owner/repo/.github/workflows/x.yml@v1")},
         "read", 0),
        ("a call to a missing workflow",
         {"caller.yml": caller(READ)}, "read", ["caller.yml job call calls callee.yml, which isn't in"]),
        # Nested: the callee's job calls inner.yml; what it passes on is capped by its own grant.
        ("nested: the inner callee asks more than the outer grant",
         {"caller.yml": caller(READ),
          "callee.yml": callee() + "  nested:\n    uses: ./.github/workflows/inner.yml\n",
          "inner.yml": callee(job_perms="    permissions:\n      issues: write")}, "read",
         ["caller.yml job call -> callee.yml job nested -> inner.yml job prose-gate asks issues: write, "
          "the call grants issues: none"]),
        ("nested: a middle job's own block can't widen the outer grant",
         {"caller.yml": caller(READ),
          "callee.yml": callee() + "  nested:\n    permissions:\n      issues: write\n    uses: ./.github/workflows/inner.yml\n",
          "inner.yml": callee(job_perms="    permissions:\n      issues: write")}, "read",
         ["callee.yml job nested asks issues: write", "inner.yml job prose-gate asks issues: write"]),
        ("nested: within the grant passes",
         {"caller.yml": caller("permissions:\n  contents: read\n  issues: write"),
          "callee.yml": callee() + "  nested:\n    uses: ./.github/workflows/inner.yml\n",
          "inner.yml": callee(job_perms="    permissions:\n      issues: write")}, "read", 0),
        ("nested: the middle job's narrower block narrows what it passes on",
         {"caller.yml": caller("permissions:\n  contents: read\n  issues: write"),
          "callee.yml": callee() + "  nested:\n    permissions:\n      contents: read\n    uses: ./.github/workflows/inner.yml\n",
          "inner.yml": callee(job_perms="    permissions:\n      issues: write")}, "read",
         ["inner.yml job prose-gate asks issues: write, the call grants issues: none"]),
        ("a callee that also runs on its own is checked as a caller too, with the default grant",
         {"caller.yml": caller("permissions:\n  contents: read\n  issues: write"),
          "callee.yml": callee().replace("  workflow_call:", "  push:\n  workflow_call:")
          + "  nested:\n    uses: ./.github/workflows/inner.yml\n",
          "inner.yml": callee(job_perms="    permissions:\n      issues: write")}, "read",
         ["callee.yml job nested -> inner.yml job prose-gate asks issues: write, the call grants issues: none"]),
        ("events on the on: line",
         {"caller.yml": caller(READ).replace("on:\n  schedule:\n    - cron: '0 19 * * *'", "on: [push, workflow_dispatch]"),
          "callee.yml": callee(job_perms=GATE)}, "read", ["actions: write, the call grants actions: none"]),
        ("an on: line the reader doesn't know",
         {"caller.yml": caller(READ).replace("  schedule:", "  push:\n  schedule :"), "callee.yml": callee()}, "read", "unreadable"),
        ("no block anywhere: the restricted repository default reads packages",
         {"caller.yml": caller(), "callee.yml": callee(job_perms="    permissions:\n      packages: read")}, "read", 0),
        # A job's keys at another indent are read at that indent, never skipped (#1082 review).
        ("a callee job with its keys at six spaces is read",
         {"caller.yml": caller(READ),
          "callee.yml": "name: C\non:\n  workflow_call:\njobs:\n  prose-gate:\n      runs-on: x\n"
                        "      permissions:\n        contents: read\n        actions: write\n"
                        "      steps:\n      - run: echo\n"}, "read",
         ["callee.yml job prose-gate asks actions: write, the call grants actions: none"]),
        ("a caller job with its keys at six spaces is read",
         {"caller.yml": "name: A\non:\n  push:\npermissions:\n  contents: read\njobs:\n  call:\n"
                        "      uses: ./.github/workflows/callee.yml\n",
          "callee.yml": callee(job_perms=GATE)}, "read", ["caller.yml job call -> callee.yml job prose-gate"]),
        ("a job line between the job's indent and its keys'",
         {"caller.yml": caller(READ), "callee.yml": callee() + "  odd:\n      runs-on: x\n    permissions: write-all\n"},
         "read", "unreadable"),
        ("jobs at four spaces under jobs:",
         {"caller.yml": caller(READ),
          "callee.yml": "name: C\non:\n  workflow_call:\njobs:\n    prose-gate:\n      permissions: write-all\n"},
         "read", "unreadable"),
        ("a quoted permissions key",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms='    "permissions":\n      actions: write')},
         "read", "unreadable"),
        ("a spaced permissions key",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms="    permissions :\n      actions: write")},
         "read", "unreadable"),
        ("a quoted uses key",
         {"caller.yml": caller(READ).replace("    uses: ./", "    'uses': ./"), "callee.yml": callee(job_perms=GATE)},
         "read", "unreadable"),
        ("a merge key in a job",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms="    <<: *grant")}, "read", "unreadable"),
        ("a complex key in a job",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms="    ? permissions\n    : write-all")},
         "read", "unreadable"),
        # Every uses value has an allowlisted shape; anything else is refused, never taken as an
        # external call and skipped (#1082 review r2).
        ("a quoted local call is read",
         {"caller.yml": caller(READ).replace("    uses: ./.github/workflows/callee.yml", '    uses: "./.github/workflows/callee.yml"'),
          "callee.yml": callee(job_perms=GATE)}, "read", ["caller.yml job call -> callee.yml job prose-gate"]),
        ("an anchored uses value",
         {"caller.yml": caller(READ).replace("    uses: ./", "    uses: &u ./"), "callee.yml": callee(job_perms=GATE)},
         "read", "unreadable"),
        ("a tagged uses value",
         {"caller.yml": caller(READ).replace("    uses: ./", "    uses: !!str ./"), "callee.yml": callee(job_perms=GATE)},
         "read", "unreadable"),
        ("an alias as the uses value",
         {"caller.yml": caller(READ).replace("    uses: ./.github/workflows/callee.yml", "    uses: *u"),
          "callee.yml": callee(job_perms=GATE)}, "read", "unreadable"),
        ("a folded uses value",
         {"caller.yml": caller(READ).replace("    uses: ./.github/workflows/callee.yml",
                                             "    uses: >-\n      ./.github/workflows/callee.yml"),
          "callee.yml": callee(job_perms=GATE)}, "read", "unreadable"),
        ("an external call without a ref",
         {"caller.yml": caller(READ).replace("./.github/workflows/callee.yml", "owner/repo/.github/workflows/x.yml")},
         "read", "unreadable"),
        ("a flow mapping as the job's body",
         {"caller.yml": "name: A\non:\n  push:\npermissions:\n  contents: read\njobs:\n  call:\n"
                        "    { uses: ./.github/workflows/callee.yml }\n",
          "callee.yml": callee(job_perms=GATE)}, "read", "unreadable"),
        ("an anchored uses key",
         {"caller.yml": caller(READ).replace("    uses: ./", "    &k uses: ./"), "callee.yml": callee(job_perms=GATE)},
         "read", "unreadable"),
        ("another key quoted (an escape could spell uses)",
         {"caller.yml": caller(READ).replace("    needs: gate", '    "needs": gate'), "callee.yml": callee()},
         "read", "unreadable"),
        ("this repository called by name, any case (#1082 review r3)",
         {"caller.yml": caller(READ).replace("./.github/workflows/callee.yml", "Me/Repo/.github/workflows/callee.yml@main"),
          "callee.yml": callee(job_perms=GATE)}, "read", "unreadable"),
        ("another repository with this one's name as a prefix is external",
         {"caller.yml": caller(READ).replace("./.github/workflows/callee.yml", "me/repo2/.github/workflows/callee.yml@main")},
         "read", 0),
        ("a call cycle", {"caller.yml": caller(READ), "callee.yml": callee() + "  back:\n    uses: ./.github/workflows/callee.yml\n"},
         "read", "unreadable"),
        ("an unknown scope", {"caller.yml": caller("permissions:\n  content: read"), "callee.yml": callee()}, "read", "unreadable"),
        ("an unknown level", {"caller.yml": caller("permissions:\n  contents: admin"), "callee.yml": callee()}, "read", "unreadable"),
        ("a scope given twice", {"caller.yml": caller("permissions:\n  contents: read\n  contents: write"), "callee.yml": callee()},
         "read", "unreadable"),
        ("a scope line at another indent", {"caller.yml": caller("permissions:\n    contents: read"), "callee.yml": callee()},
         "read", "unreadable"),
        ("a scope line deeper than its siblings",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms="    permissions:\n      contents: read\n        actions: write")},
         "read", "unreadable"),
        ("an empty block", {"caller.yml": caller("permissions:"), "callee.yml": callee()}, "read", "unreadable"),
        ("an empty job block",
         {"caller.yml": caller(READ), "callee.yml": callee(job_perms="    permissions:")}, "read", "unreadable"),
        # Two tabs would land on the scope indent if counted as spaces: YAML refuses tab indentation.
        ("a tab", {"caller.yml": caller("permissions:\n\t\tcontents: read"), "callee.yml": callee()}, "read", "unreadable"),
        ("a quoted permissions value", {"caller.yml": caller("permissions: 'read-all'"), "callee.yml": callee()}, "read", "unreadable"),
        ("a local call outside the workflows folder",
         {"caller.yml": caller(READ).replace("./.github/workflows/callee.yml", "./ci/callee.yml")}, "read", "unreadable"),
        ("a jobs line at an odd indent",
         {"caller.yml": caller(READ), "callee.yml": callee() + "   odd:\n    runs-on: x\n"}, "read", "unreadable"),
        ("a trailing comment on a scope line is read",
         {"caller.yml": caller("permissions:\n  contents: read  # checkout"), "callee.yml": callee(job_perms=GATE)}, "read",
         ["actions: write, the call grants actions: none"]),
        ("a step's run text naming permissions isn't a block",
         {"caller.yml": caller(READ), "callee.yml": callee()}, "read", 0),
    ]
    failures = 0
    for name, files, default, expected in cases:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / WORKFLOWS).mkdir(parents=True)
            for file_name, text in files.items():
                (root / WORKFLOWS / file_name).write_text(text, encoding="utf-8")
            try:
                got = findings(root, default, OWN)
            except Unreadable as e:
                got = "unreadable"
                detail = str(e)
            ok = (got == expected if expected == "unreadable" or got == "unreadable"
                  else len(got) == expected if isinstance(expected, int)
                  else len(got) == len(expected) and all(s in g for s, g in zip(expected, got)))
            if not ok:
                failures += 1
                print(f"FAIL {name}: expected {expected!r}, got {got!r}"
                      + (f" ({detail})" if got == "unreadable" else ""), file=sys.stderr)
    # The exit codes, on the first cases' trees.
    exits = (({"caller.yml": caller(READ), "callee.yml": callee(job_perms=GATE)}, 1),
             ({"caller.yml": caller(READ, GATE), "callee.yml": callee(job_perms=GATE)}, 0),
             ({"caller.yml": caller("permissions:\n  contents: admin")}, 2),
             # Jobs at four spaces: unreadable (2), not a KeyError's exit 1, the findings code.
             ({"caller.yml": caller(READ),
               "callee.yml": "name: C\non:\n  workflow_call:\njobs:\n    prose-gate:\n      runs-on: x\n"}, 2))
    for files, want in exits:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / WORKFLOWS).mkdir(parents=True)
            for file_name, text in files.items():
                (root / WORKFLOWS / file_name).write_text(text, encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                got = check(root, own=OWN)
            if got != want:
                failures += 1
                print(f"FAIL exit code: expected {want}, got {got}", file=sys.stderr)
    # own_repository on a real repository: the GitHub origin forms, and None (so every external call
    # is refused) for no origin, a local-path origin and another host; GITHUB_REPOSITORY wins.
    # (env value, origin or None, expected)
    lookups = ((None, "git@github.com:Owner/Name.git", "owner/name"),
               (None, "https://github.com/owner/name", "owner/name"),
               (None, "https://github.com/owner/name.git/", "owner/name"),
               (None, "ssh://git@github.com/o/n.git", "o/n"),
               (None, None, None),
               (None, "/srv/git/repo", None),
               (None, "../repo.git", None),
               (None, "https://example.com/owner/name.git", None),
               ("Env/Repo", "https://github.com/owner/name", "env/repo"))
    saved = os.environ.pop("GITHUB_REPOSITORY", None)
    try:
        for env, origin, want in lookups:
            with tempfile.TemporaryDirectory() as tmp:
                subprocess.run(["git", "init", "-q", tmp], check=True, capture_output=True)
                if origin is not None:
                    subprocess.run(["git", "-C", tmp, "remote", "add", "origin", origin], check=True, capture_output=True)
                if env is not None:
                    os.environ["GITHUB_REPOSITORY"] = env
                got = own_repository(Path(tmp))
                os.environ.pop("GITHUB_REPOSITORY", None)
            if got != want:
                failures += 1
                print(f"FAIL own repository (env {env!r}, origin {origin!r}): expected {want!r}, got {got!r}",
                      file=sys.stderr)
    finally:
        if saved is not None:
            os.environ["GITHUB_REPOSITORY"] = saved
    # The own name unknown: an external call is refused, local calls are still checked (#1082 r4).
    unknown = ((caller(READ).replace("./.github/workflows/callee.yml", "owner/repo/.github/workflows/x.yml@v1"), "unreadable"),
               (caller(READ, GATE), 0))
    for text, want in unknown:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / WORKFLOWS).mkdir(parents=True)
            (root / WORKFLOWS / "caller.yml").write_text(text, encoding="utf-8")
            (root / WORKFLOWS / "callee.yml").write_text(callee(job_perms=GATE), encoding="utf-8")
            try:
                got = len(findings(root, "read", None))
            except Unreadable:
                got = "unreadable"
            if got != want:
                failures += 1
                print(f"FAIL own name unknown: expected {want!r}, got {got!r}", file=sys.stderr)
    total = len(cases) + len(exits) + len(lookups) + len(unknown)
    print(f"check-workflow-permissions self-test: {total - failures}/{total} passed")
    return failures == 0


def main(argv: list) -> int:
    args = list(argv)
    default = "read"
    if "--repo-default" in args:
        i = args.index("--repo-default")
        if i + 1 >= len(args) or args[i + 1] not in ("read", "write"):
            print("usage: check-workflow-permissions.py [--self-test] [--repo-default read|write] [repo root]", file=sys.stderr)
            return 2
        default = args[i + 1]
        del args[i:i + 2]
    if args[:1] == ["--self-test"]:
        return 0 if self_test() else 1
    if len(args) > 1 or (args and args[0].startswith("-")):
        print("usage: check-workflow-permissions.py [--self-test] [--repo-default read|write] [repo root]", file=sys.stderr)
        return 2
    root = Path(args[0]) if args else Path(__file__).resolve().parent.parent
    return check(root, default)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
