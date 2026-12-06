#!/usr/bin/env bash
# The merge verdict for a pull request: whether its full CI ran on its head and passed.
#
# A draft runs only the cheap checks; every heavy job shows "skipped", which `gh pr checks`
# reports as passing. So the verdict is this script's exit status, not `gh pr checks`:
#   0  the pull request is ready, every heavy workflow that its files trigger ran its full CI on
#      the head and every job of that run passed (advisory jobs aside), and no other run on the
#      head failed;
#   1  the pull request is a draft; or it conflicts with its base (GitHub starts no
#      pull_request run while it conflicts, even when a local `git merge-tree` merges cleanly;
#      `mergeable` null, GitHub still computing it, isn't read as a conflict: the runs decide);
#      or a deciding run failed, was cancelled or timed out, or a job of a full run didn't
#      succeed (skipped included), or a run shows no job that ran and succeeded; or a workflow
#      its files trigger has no run on the head that ran (the files are listed);
#   3  a deciding run is still queued or running, or runs can't be attributed (below);
#   64 usage. Any error (the API can't be read, no workflow files found, a field missing) is
#      1: the script fails closed and never passes on what it couldn't read.
#
# A heavy workflow is one with a `full-ci` job: that job has the heavy jobs' `if` (ready, or
# labelled ci:full) and does nothing else, so a run whose `full-ci` succeeded is a full run. Per
# heavy workflow the verdict run is the newest pull_request run for the head whose `full-ci`
# didn't skip: a later run that skipped it (a label other than ci:full) is never the verdict,
# while a newer run whose jobs aren't listed yet (queued) or never started (cancelled first)
# is. Per other workflow it is the newest run, a run that skipped every job (a label other than
# ci:full) passing to an older one. Advisory jobs (ADVISORY: the non-blocking
# Windows job, the disabled matchmaking job) print WARN when red and don't decide.
#
# The workflow files are read through the contents API, never from the checkout, in the revision
# the runs use: a pull_request run uses the merge commit, so a workflow file the pull request
# adds or changes is read at the head (one it deletes or renames away is gone), any other at
# `pull_request.base.sha`; plus every workflow a run on the head came from. Whether the files
# trigger a workflow comes from that version; it is heavy when its base or head version has a
# `full-ci` job or any of its runs on the head lists one (a renamed workflow's base version is
# the one at its old path). A pull request that deletes a heavy workflow or removes its `full-ci`
# job prints WARN: it changes its own gate. An `on:` block the narrow reader can't parse is an
# error, never "not triggered". base.sha is where the pull request
# last synced with main: a workflow main gained since then (or one it widened) may read as
# triggered with no run, which is 3 until main is merged into the pull request: fail closed.
# A file over 1 MB is read from its git blob; any other answer is an error. A run from before the draft
# gate has no `full-ci` job: then every job of it must succeed, skipped included.
#
# Only success passes, and skipped where allowed (a job of a cheap workflow, an advisory job);
# any other conclusion, null or unknown included, is 1, and a job that has one fails the verdict
# at once, even while its run goes on. A run passes only on positive evidence: a job besides the
# marker that isn't advisory succeeded, or, in the Windows workflow (its only job besides the
# marker is advisory), that job, by name, succeeded or failed; no jobs, only skips, or a cancelled or
# timed-out job is 1. A workflow the files trigger
# with no run on the head yet is 3 (its runs may not exist yet, right after a push). A heavy one
# whose runs all skipped the full CI is 3 when the pull request was marked ready after the newest
# of them (the run `gh pr ready` starts isn't listed yet), else 1; a cheap one whose runs all
# skipped every job is 1. A files list shorter than `changed_files` is an error, and so is a
# pull request over 3000 changed files (the files API lists 3000 at most).
#
# A run counts for the pull request when it lists it, or, listing none (a fork's run, or one
# after the merge), ran on its branch in its head repository; if that branch is open to more
# than one base (open, or closed at this head), such runs can't be attributed and the verdict
# is 3. "Its files trigger" reads
# the workflow's pull_request `branches`, `paths` and `paths-ignore` with GitHub's glob rules
# (`*` stops at `/`, `**` doesn't, `!` negates in `paths`). Over 300 changed files GitHub
# matches a paths filter against the first 300 only, so a path-filtered workflow with no run
# can't be told apart from one that shouldn't run: 1, never a wait that doesn't end.
#
# A prose-only push (#1061): a heavy workflow's prose-gate job skips the heavy jobs and full-ci on a
# push whose delta since the previous head is prose only, and its `prose-reuse` marker job runs (a
# draft's run, whose heavy jobs skipped for the draft, has the marker skipped: never a reuse). For
# a head whose newest run has the marker, the verdict reuses the full run of the newest earlier
# head E on the branch for which:
#   - compare `E...head` is a plain descent (ahead, fewer than 300 files, every commit listed, no
#     merge commit);
#   - no path, either side of a rename, is guarded (the prose list, the gate, the reader lint, a
#     workflow, this script);
#   - every path is prose by scripts/ci-prose-paths.txt at the tip of the base branch (what a
#     pull_request run merges with and tests; the pull request's own commits don't change it, only a
#     push to that branch does, and main and exp/** aren't protected, so it is as trusted as whoever
#     can push there), and by the head's
#     own list where the head has one: the pull request's list can only narrow the set (a reader
#     it adds with its own exclude). Never this checkout's list. A pull request opened before the
#     list existed reuses runs once its base branch has the list; a head without it (HTTP 404)
#     narrows nothing.
# E's run is judged as a full run, and the head's own run must pass its cheap jobs. A fork's pull
# request reuses nothing. The summary line names each reused head. The window: one page of the
# branch's newest 100 pull_request runs, and of those the newest 20 heads with a run of the
# workflow; an E older than that isn't found, and the verdict fails with the `ci:full` hint.
#
# This script is the guard against a pull request that rewrites its own verdict, so the verdict is
# main's copy: `git fetch origin && git show origin/main:scripts/pr-ci-status.sh | bash -s <n>`.
# Run from a file whose blob differs from origin/main's, it prints a WARN line first.
#
# Limits: a run re-run on the same head counts as its latest attempt.
#
# Usage: git fetch origin && git show origin/main:scripts/pr-ci-status.sh | bash -s <pr number>
#        scripts/pr-ci-status.sh <pr number>
#        scripts/pr-ci-status.sh --self-test
set -euo pipefail

# The repository: the script's own checkout, or, when it is piped in (`git show
# origin/main:scripts/pr-ci-status.sh | bash -s <n>`, no file to start from), the current one.
# Neither found is an error: `gh` reads the repository from it.
src="${BASH_SOURCE[0]:-}"
self_file=""
if [ -n "$src" ] && [ -f "$src" ]; then
  root="$(cd "$(dirname "$src")/.." && pwd)" || { echo "pr-ci-status: can't find the repository" >&2; exit 1; }
  self_file="$src"
else
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "pr-ci-status: run it inside the repository" >&2; exit 1; }
fi
exec python3 -I - "$root" "$self_file" "$@" <<'PY'
import base64
import json
import pathlib
import re
import subprocess
import sys
import urllib.parse

ROOT = pathlib.Path(sys.argv[1])
# The file this script runs from; empty when it is piped in (`git show origin/main:… | bash -s`).
SELF_FILE = sys.argv[2]
ARGS = sys.argv[3:]
# Jobs whose result doesn't decide the verdict, by name (a called workflow's job is named
# "<caller job> / <job>"): the Windows job is non-blocking by policy (#845; continue-on-error),
# the matchmaking E2E job is disabled (`if: false`), and in the nightly's run `report` is
# schedule-only and the called build-and-test's macos skips under full_matrix (the standalone
# macos job of build-and-test's own run is blocking). A red one prints WARN.
ADVISORY = re.compile(r"(?:^|/ )(?:build and test \(Windows\)|e2e-matchmaking-tests)$")
# The nightly's own: `report` is schedule-only, and its build-and-test call skips macos.
NIGHTLY_ADVISORY = re.compile(r"^report$|^build-and-test / macos \(.*\)$")


def advisory(path, name):
    return bool(ADVISORY.search(name)) or (path.endswith("/nightly.yml") and bool(NIGHTLY_ADVISORY.search(name)))


# The gate's own jobs: the marker, the prose gate and the prose-reuse marker.
GATE_JOBS = ("full-ci", "prose-gate", "prose-reuse")


def bare(name):
    """A job's name without its caller's prefix: in a caller's run, a called workflow's jobs are
    named "<calling job> / <job>" (the nightly's "build-and-test / prose-gate", #1078)."""
    return name.rsplit(" / ", 1)[-1]


def skips_by_design(name):
    """Whether a job's skip is allowed in a heavy run: the prose-reuse marker skips on every run
    that isn't a prose reuse, a full run included; a called workflow's prose gate skips too (it
    runs only in the callee's own pull_request run, `!inputs.full_matrix`). The run's own prose
    gate never skips on a pull request, so its skip still fails."""
    return bare(name) == "prose-reuse" or (name != bare(name) and bare(name) == "prose-gate")


class ApiError(Exception):
    pass


class NotFound(ApiError):
    """The API answered HTTP 404."""


class Unreadable(Exception):
    """The script can't judge the pull request: never a pass."""


def gh_api(path):
    """The parsed JSON of `gh api <path>`, all pages of a list merged."""
    try:
        out = subprocess.run(["gh", "api", "--paginate", "--slurp", path], check=True, cwd=ROOT,
                             capture_output=True, text=True, encoding="utf-8").stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise api_error(f"gh api {path}", error)
    return merge_pages(json.loads(out), path)


def api_error(what, error):
    """NotFound when gh reports `gh: Not Found (HTTP 404)` on stderr, else ApiError."""
    stderr = (getattr(error, "stderr", None) or "").strip()
    # Only "Not Found": gh says "No commit found for the ref … (HTTP 404)" for a ref that doesn't
    # exist, and a head that can't be read must not count as a head without the list.
    kind = NotFound if "Not Found (HTTP 404)" in stderr else ApiError
    return kind(f"{what}: {stderr or error}")


def merge_pages(pages, path=""):
    """One response from `--paginate --slurp`'s pages. A list endpoint with a `total_count` must
    deliver that many items: a short read is an error, never a smaller verdict."""
    if all(isinstance(p, list) for p in pages):
        return [x for p in pages for x in p]
    merged = dict(pages[0])
    for key, value in pages[0].items():
        if isinstance(value, list):
            merged[key] = [x for p in pages for x in p[key]]
            if "total_count" in merged and len(merged[key]) != merged["total_count"]:
                raise ApiError(f"gh api {path}: {len(merged[key])} {key} read of total_count {merged['total_count']}")
    return merged


# --- workflow files: the pull_request filters and whether there is a full-ci job -------------

def unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "'\"":
        return text[1:-1]
    return text


# --- the workflow filter reader: scripts/check-prose-readers.py loads the lines from here to its end
# marker (with `re` and an `Unreadable` exception), so a heavy workflow's filters are read by one reader.
# The items the reader takes as written: a plain scalar that can't start a YAML indicator (no
# leading `&`, `*`, `!`, quote, bracket or `-`) and holds no space, comment or flow indicator;
# or the same set, plus braces, commas and spaces, inside single or double quotes with no quote
# or backslash inside. Anything else is Unreadable. `?`, `[`, `]` (and `+`) are left out: GitHub
# gives them a glob meaning (`?` makes the character before it optional, `[a-z]` is a class) that
# glob_regex doesn't implement, so an item using them couldn't be matched right.
ITEM = re.compile(r"""'([A-Za-z0-9_./*!{}, -]+)'|"([A-Za-z0-9_./*!{}, -]+)"|([A-Za-z0-9_./][A-Za-z0-9_./*!-]*)""")
# One element of a one-line flow list and the comma after it (or the end). Only spaces are
# trimmed: other whitespace (a no-break space) stays in the element, and ITEM refuses it.
FLOW_ITEM = re.compile(r"""('[^']*'|"[^"]*"|[^,'" ][^,]*?) *(?:, *|$)""")


def pull_request_filters(text, which="pull_request"):
    """{'trigger': bool, 'branches': [...], 'paths': [...] or None, 'paths-ignore': [...] or None}
    for the event `which` (pull_request unless named; check-prose-readers.py reads push too) from a
    workflow's `on:` block. A narrow reader for this repository's layout: `on:` at column
    0 (bare, or with one event name or a one-line `[ ... ]` list), the events at two spaces (keys,
    or `- event` items), pull_request's keys at four, a filter's items at six or more (or a
    one-line `[ ... ]` list). It consumes every line of `on:` and of pull_request; any line it
    doesn't (another indent, a compact or indentless sequence, a bare `on:` with no event, a
    trailing `# comment`, a tab, a flow list over several lines, a filter with no items, no `on:`
    line at all) is Unreadable, never "not triggered". Every item (an event in a list, a branch,
    a path) must be in the strict subset ITEM; YAML syntax the reader would take literally (an
    escape, an anchor, a tag) is Unreadable too. The other events' own lines are skipped."""
    result = {"trigger": False, "branches": None, "paths": None, "paths-ignore": None}

    def refuse(line, why):
        raise Unreadable(f"{why}: {line.strip()!r}")

    def item(line, text):
        # One item, in the strict subset the reader knows; anything else (an escape, an anchor
        # or alias, a tag, a comment, a quote inside) is Unreadable, never a literal pattern.
        m = ITEM.fullmatch(text)
        if not m:
            refuse(line, f"an item the reader doesn't know: {text!r}")
        return next(g for g in m.groups() if g is not None)

    def flow_list(line, rest):
        # A `[ ... ]` list on one line: its items, split at the commas between them (a quoted
        # item may hold a comma).
        if not rest.endswith("]"):
            refuse(line, "a flow list the reader doesn't close on its line")
        body = rest[1:-1].strip(" ")
        items = []
        while body:
            m = FLOW_ITEM.match(body)
            if not m:
                refuse(line, f"a flow list the reader doesn't know: {rest!r}")
            items.append(item(line, m.group(1)))
            body = body[m.end():]
        return items

    in_on, in_pr, key, seen_on, events, inline_on = False, False, None, False, 0, False
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if (in_on or line.startswith("on:")) and "\t" in line:
            refuse(line, "a tab the reader doesn't read")
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            if in_on and not inline_on and not events:
                # A bare `on:` whose next column-0 line comes with no event read: an empty `on:`,
                # or an indentless event list (`- pull_request` at column 0).
                refuse(line, "a bare `on:` with no event at two spaces")
            in_on = line.startswith("on:")
            in_pr, key = False, None
            if not in_on:
                continue
            if seen_on:
                refuse(line, "a second `on:` line")
            seen_on = True
            if " #" in line:
                refuse(line, "a trailing comment the reader doesn't strip")
            # Spaces only, here and below: other whitespace stays, and the reader refuses it.
            inline = line[3:].strip(" ")
            inline_on = bool(inline)
            if inline.startswith("["):
                names = flow_list(line, inline)
            elif re.fullmatch(r"[A-Za-z_]+", inline) or not inline:
                names = [inline] if inline else []
            else:
                refuse(line, "an `on:` value the reader doesn't know")
            result["trigger"] = which in names
            continue
        if not in_on:
            continue
        if indent == 2 and re.fullmatch(r"\s*[A-Za-z_]+:\s+#.*", line):
            # An event key whose only value is a comment (`workflow_dispatch: # manual`).
            line = line.split("#", 1)[0].rstrip()
        if (in_pr or indent == 2 or not events) and " #" in line:
            # A line the reader consumes: a trailing comment would read as part of its value.
            refuse(line, "a trailing comment the reader doesn't strip")
        if inline_on or indent in (1, 3) or (indent > 2 and not events):
            refuse(line, f"an `on:` line at indent {indent}")
        if indent == 2:
            events += 1
            event = line.strip(" ")
            in_pr, key = False, None
            if event.startswith("- "):
                # `on:` as a list of event names.
                name = item(line, event[2:])
                if not re.fullmatch(r"[A-Za-z_]+", name):
                    refuse(line, "an event name the reader doesn't know")
                result["trigger"] = result["trigger"] or name == which
                continue
            m = re.fullmatch(r"([A-Za-z_]+): *(.*)", event)
            if not m:
                refuse(line, "an `on:` entry the reader doesn't know")
            in_pr = m.group(1) == which
            if in_pr and m.group(2):
                refuse(line, "a pull_request value on its own line the reader doesn't know")
            result["trigger"] = result["trigger"] or in_pr
            continue
        if not in_pr:
            continue
        if indent == 4:
            m = re.fullmatch(r"([A-Za-z_-]+): *(.*)", line.strip(" "))
            if not m:
                refuse(line, "a pull_request line that isn't a key (a compact sequence?)")
            name, rest = m.group(1), m.group(2)
            key = name if name in ("branches", "paths", "paths-ignore") else None
            if key:
                if rest.startswith("["):
                    result[key] = flow_list(line, rest)
                    key = None
                elif rest:
                    refuse(line, "a filter value the reader doesn't know")
                else:
                    result[key] = []
            continue
        if indent == 5:
            refuse(line, "a pull_request line at indent 5")
        if key:
            if not line.strip(" ").startswith("- "):
                refuse(line, f"a {key} line that isn't a `- item`")
            result[key].append(item(line, line.strip(" ")[2:]))
    # No file ("": deleted, or a run's workflow the base doesn't have) triggers nothing; a file
    # without an `on:` line the reader finds is one it can't read.
    if text.strip() and not seen_on:
        raise Unreadable("no `on:` line at column 0")
    if in_on and not inline_on and not events:
        raise Unreadable("a bare `on:` with no event at two spaces, at the end of the file")
    for name in ("branches", "paths", "paths-ignore"):
        if result[name] == []:
            raise Unreadable(f"{which}'s {name} has no items the reader read")
    return result
# --- end of the workflow filter reader


def has_full_ci(text):
    # The marker job's key, a trailing comment allowed (`  full-ci: # marker`).
    return re.search(r"(?m)^  full-ci:\s*(?:#.*)?$", text) is not None


def glob_regex(pattern):
    out, i = [], 0
    while i < len(pattern):
        c = pattern[i]
        if pattern.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif c == "*":
            out.append("[^/]*")
            i += 1
        elif c == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(c))
            i += 1
    return re.compile("".join(out) + r"\Z")


def matches_any_in_order(patterns, path):
    """GitHub's `paths`/`branches` reading: the last matching pattern decides; `!` negates."""
    hit = False
    for p in patterns:
        negated = p.startswith("!")
        if glob_regex(p[1:] if negated else p).match(path):
            hit = not negated
    return hit


def triggered(filters, base, files, changed_count):
    if not filters["trigger"]:
        return False
    if filters["branches"] is not None and not matches_any_in_order(filters["branches"], base):
        return False
    if changed_count > 300:
        # GitHub matches a paths filter against the first 300 files only, so whether it ran
        # can't be told: None, "unknown".
        return None if filters["paths"] is not None or filters["paths-ignore"] is not None else True
    if filters["paths"] is not None:
        return any(matches_any_in_order(filters["paths"], f) for f in files)
    if filters["paths-ignore"] is not None:
        return any(not matches_any_in_order(filters["paths-ignore"], f) for f in files)
    return True


# --- the verdict ------------------------------------------------------------------------------

WINDOWS = ".github/workflows/build-and-test-windows.yml"
WINDOWS_JOB = "build and test (Windows)"


def evidence(path, jobs):
    """Whether a completed run shows that something ran: a job other than the marker that isn't
    advisory succeeded; or, in the Windows workflow, whose only job besides the marker is the
    advisory Windows job, that job (by name) ran: success or failure (a WARN). No jobs, only
    skips, or a cancelled or timed-out job is no evidence."""
    real = [j for j in jobs if bare(j["name"]) not in GATE_JOBS]
    if any(j["conclusion"] == "success" and not advisory(path, j["name"]) for j in real):
        return True
    return path == WINDOWS and any(j["name"] == WINDOWS_JOB and j["conclusion"] in ("success", "failure") for j in real)


def read_file(api, path, ref):
    """A file's text at `ref`, through the contents API; over 1 MB the API answers with encoding
    "none" and no content, and the text comes from the git blobs API. Any other answer is an
    error, never an empty file."""
    blob = api(f"repos/{{owner}}/{{repo}}/contents/{path}?ref={ref}")
    if blob.get("encoding") == "none" and blob.get("sha"):
        blob = api(f"repos/{{owner}}/{{repo}}/git/blobs/{blob['sha']}")
    if blob.get("encoding") != "base64" or not isinstance(blob.get("content"), str):
        raise Unreadable(f"{path} at {ref[:8]}: contents encoding {blob.get('encoding')!r}")
    return base64.b64decode(blob["content"]).decode("utf-8")


def is_workflow(path):
    return path.startswith(".github/workflows/") and path.count("/") == 2 and path.endswith((".yml", ".yaml"))


def base_workflows(api, sha):
    """The workflow files at the base commit, path -> text."""
    listing = api(f"repos/{{owner}}/{{repo}}/contents/.github/workflows?ref={sha}")
    out = {}
    for entry in listing:
        if entry["type"] == "file" and is_workflow(entry["path"]):
            out[entry["path"]] = read_file(api, entry["path"], sha)
    if not out:
        raise Unreadable(f"no workflow files at the base {sha[:8]} (.github/workflows)")
    return out


def head_workflows(api, entries, sha):
    """The workflow files the pull request changes, path -> its text at the head, None where it
    deletes the file (or renames it away). A pull_request run uses the merge commit, so these
    files run in the pull request's own version."""
    out = {}
    for e in entries:
        if e["status"] == "renamed" and not e.get("previous_filename"):
            raise Unreadable(f"{e['filename']}: renamed, but the files API gives no previous_filename")
        if e["status"] == "renamed" and is_workflow(e["previous_filename"]):
            out[e["previous_filename"]] = None
        if is_workflow(e["filename"]):
            out[e["filename"]] = None if e["status"] == "removed" else read_file(api, e["filename"], sha)
    return out


# --- the reuse of a previous head's full run (#1061) -------------------------------------------
#
# A push to a ready pull request whose delta since the previous head is prose only skips the heavy
# jobs: the workflow's prose-gate job decides, and full-ci skips. This script is the guard, not
# the gate (the gate is the pull request's own code): it reuses the full run of an earlier head E
# only when compare `E...head` is a plain descent (ahead, under the API's limits, no merge commit),
# touches no guarded path (either side of a rename), and every path, both sides of a rename, is
# prose by the list at the pull request's base, never at the head or in this checkout. A fork's
# pull request reuses nothing. Run this script from main's copy, so the guard is main's code.

PROSE_LIST = "scripts/ci-prose-paths.txt"
# Never prose, whatever any version of the list says. ci-prose-gate.sh holds the same set (the
# self-test checks the two agree); this copy, run from main, is the one that decides.
GUARDED = ["scripts/ci-prose-paths.txt", "scripts/ci-prose-gate.sh", "scripts/check-prose-readers.py",
           ".github/workflows/**", "scripts/pr-ci-status.sh"]
# The compare API lists 300 files at most and says nothing when it stops there; it lists 250
# commits at most and gives `total_commits`.
COMPARE_FILE_LIMIT = 300
# The newest heads looked at for a run to reuse.
REUSE_HEADS = 20


def prose_gated(jobs):
    """Whether a run is a prose reuse: its `prose-reuse` marker succeeded and full-ci skipped. A
    draft's run has the gate succeed and the heavy jobs skip too, but its marker skipped."""
    by_name = {j["name"]: j["conclusion"] for j in jobs}
    return by_name.get("prose-reuse") == "success" and by_name.get("full-ci") == "skipped"


def compare_delta(api, base, head):
    """(paths, None) for `base...head`, both sides of every rename or copy; (None, reason) when the
    delta can't be read whole or isn't a plain descent."""
    cmp = api(f"repos/{{owner}}/{{repo}}/compare/{base}...{head}")
    if cmp.get("status") not in ("ahead", "identical"):
        return None, f"{base[:8]} isn't an ancestor of {head[:8]} (compare: {cmp.get('status')})"
    files, commits = cmp.get("files") or [], cmp.get("commits") or []
    if len(files) >= COMPARE_FILE_LIMIT:
        return None, f"{len(files)} files, the compare API's limit: can't see the rest"
    if len(commits) < cmp.get("total_commits", 0):
        return None, f"{len(commits)} of {cmp.get('total_commits')} commits listed: can't check them all for merges"
    merges = [c["sha"][:8] for c in commits if len(c.get("parents") or []) > 1]
    if merges:
        return None, f"a merge commit in {base[:8]}...{head[:8]}: {', '.join(merges)}"
    paths = []
    for f in files:
        paths.append(f["filename"])
        if f.get("previous_filename"):
            paths.append(f["previous_filename"])
    return paths, None


def prose_reason(paths, lists):
    """None when every path is prose by every list and none is guarded; else why not."""
    guarded = [p for p in paths if matches_any_in_order(GUARDED, p)]
    if guarded:
        return f"a guarded path changed: {', '.join(guarded[:5])}"
    code = [p for p in paths if not all(matches_any_in_order(patterns, p) for patterns in lists)]
    if code or not paths:
        return f"not prose: {', '.join(code[:5]) or '(no files)'}"
    return None


def list_patterns(text):
    return [line.strip() for line in text.splitlines() if line.strip() and not line.strip().startswith("#")]


def prose_lists(api, base_ref, head):
    """The lists a path must be prose by: the base branch tip's, and the head's where it has one."""
    lists = [list_patterns(read_file(api, PROSE_LIST, urllib.parse.quote(base_ref, safe="")))]
    try:
        lists.append(list_patterns(read_file(api, PROSE_LIST, head)))
    except NotFound:
        pass
    return lists


def reuse(api, pr, path, own, own_jobs):
    """(status, [lines], the reused head or None) for a heavy workflow whose newest run on the head
    is prose-gated. The head's own run must pass its cheap jobs; the reused run is judged as a full
    run."""
    head, base_ref = pr["head"]["sha"], pr["base"]["ref"]
    status, lines = 0, []
    bad = [j for j in own_jobs if j["conclusion"] not in (None, "success", "skipped")]
    for j in bad:
        lines.append(f"FAIL {path} run {own['id']}: job {j['name']!r} {j['conclusion']}")
    if bad:
        return 1, lines, None
    if own["status"] != "completed":
        lines.append(f"WAIT {path} run {own['id']}: {own['status']} (the prose-only head's own run)")
        status = 3
    head_repo, base_repo = (pr["head"].get("repo") or {}).get("id"), (pr["base"].get("repo") or {}).get("id")
    if head_repo is None or head_repo != base_repo:
        return 1, lines + [f"FAIL {path}: its run on {head[:8]} skipped the full CI, and a fork's pull request "
                           f"reuses no earlier run; label `ci:full` to run it on this head"], None
    try:
        lists = prose_lists(api, base_ref, head)
    except (ApiError, Unreadable, KeyError) as error:
        return 1, lines + [f"FAIL {path}: its run on {head[:8]} skipped the full CI, and {PROSE_LIST} can't be "
                           f"read on {base_ref} or at the head ({error}); label `ci:full` to run it on this head"], None
    branch = urllib.parse.quote(pr["head"]["ref"], safe="")
    runs = api(f"repos/{{owner}}/{{repo}}/actions/runs?branch={branch}&event=pull_request&per_page=100")["workflow_runs"]
    runs = sorted((r for r in runs if r["path"] == path and r["head_sha"] != head
                   and (r.get("head_repository") or {}).get("id") == head_repo),
                  key=lambda r: (r["created_at"], r["id"]), reverse=True)
    heads = list(dict.fromkeys(r["head_sha"] for r in runs))[:REUSE_HEADS]
    why = []
    for earlier in heads:
        full = None
        for r in (r for r in runs if r["head_sha"] == earlier):
            jobs = api(f"repos/{{owner}}/{{repo}}/actions/runs/{r['id']}/jobs?per_page=100")["jobs"]
            marker = [j for j in jobs if j["name"] == "full-ci"]
            if marker and marker[0]["conclusion"] != "skipped":
                full = (r, jobs, marker[0])
                break
        if full is None:
            continue
        paths, reason = compare_delta(api, earlier, head)
        reason = reason or prose_reason(paths, lists)
        if reason:
            why.append(f"{earlier[:8]}: {reason}")
            continue
        r, jobs, marker = full
        code, judged = judge(path, r, jobs, marker, True,
                             note=f" (reused from {earlier[:8]}: prose-only delta to {head[:8]}, {len(paths)} path(s))")
        return max_status(status, code), lines + judged, earlier
    shown = f" ({'; '.join(why[:3])})" if why else ""
    return 1, lines + [f"FAIL {path}: its run on {head[:8]} skipped the full CI as prose only, but no earlier "
                       f"head has a full run whose delta to it is prose only{shown}; label `ci:full` to run it on "
                       f"this head"], None


def judge(path, chosen, chosen_jobs, full_ci, heavy, note=""):
    """(status, [lines]) for the verdict run `chosen` of workflow `path`: 0, 1 or 3."""
    status, out = 0, []
    name = f"{path} run {chosen['id']}{note}"
    # Allow-list: a job passes only as success, or skipped where that is allowed (a cheap
    # workflow, or an advisory job). Any other conclusion fails at once, even while the run
    # goes on; an advisory job prints WARN.
    skip_ok = not heavy
    bad = [j for j in chosen_jobs if j["conclusion"] is not None and j["conclusion"] != "success"
           and not (j["conclusion"] == "skipped" and (skip_ok or skips_by_design(j["name"])))]
    hard = [j for j in bad if not advisory(path, j["name"])]
    for j in bad:
        if j in hard:
            out.append(f"FAIL {name}: job {j['name']!r} {j['conclusion']}")
        elif j["conclusion"] != "skipped":
            out.append(f"WARN {name}: job {j['name']!r} {j['conclusion']} (advisory)")
    if hard:
        status = max_status(status, 1)
    elif chosen["status"] != "completed":
        out.append(f"WAIT {name}: {chosen['status']}")
        status = max_status(status, 3)
    elif chosen["conclusion"] not in ("success",) and not (chosen["conclusion"] == "skipped" and skip_ok):
        out.append(f"FAIL {name}: run {chosen['conclusion']}")
        status = max_status(status, 1)
    elif [j for j in chosen_jobs if j["conclusion"] is None and not advisory(path, j["name"])]:
        missing = [j["name"] for j in chosen_jobs if j["conclusion"] is None and not advisory(path, j["name"])]
        out.append(f"FAIL {name}: completed, but job(s) {', '.join(map(repr, missing))} have no conclusion")
        status = max_status(status, 1)
    elif heavy and full_ci is not None and full_ci["conclusion"] != "success":
        out.append(f"FAIL {name}: full-ci {full_ci['conclusion']}")
        status = max_status(status, 1)
    elif not evidence(path, chosen_jobs):
        # Positive evidence: a run passes only on a job that ran and succeeded.
        out.append(f"FAIL {name}: no job ran and succeeded ({len(chosen_jobs)} listed)")
        status = max_status(status, 1)
    else:
        out.append(f"ok   {name}: {chosen['conclusion']}")
    return status, out


def max_status(a, b):
    return 1 if 1 in (a, b) else max(a, b)


def verdict(number, api):
    """(exit status, [lines]). `api(path)` reads the GitHub API."""
    pr = api(f"repos/{{owner}}/{{repo}}/pulls/{number}")
    lines = []
    if pr["draft"]:
        return 1, [f"#{number} is a draft: its heavy jobs skipped. `gh pr ready {number}` after Review's GO runs the full CI."]
    if pr.get("mergeable") is False or pr.get("mergeable_state") == "dirty":
        return 1, [f"#{number} conflicts with {pr['base']['ref']}: no CI runs while the PR conflicts: merge {pr['base']['ref']}."]
    head, base = pr["head"]["sha"], pr["base"]["ref"]
    entries = api(f"repos/{{owner}}/{{repo}}/pulls/{number}/files?per_page=100")
    files = [f["filename"] for f in entries]
    # The files API lists at most 3000: over that the list is incomplete, and a shorter list
    # than changed_files is a short read.
    if pr["changed_files"] > 3000:
        raise Unreadable(f"{pr['changed_files']} changed files: the files API lists 3000 at most")
    if len(files) != pr["changed_files"]:
        raise Unreadable(f"read {len(files)} changed files of {pr['changed_files']}")
    workflows = base_workflows(api, pr["base"]["sha"])
    changed = head_workflows(api, entries, head)
    # A renamed workflow's new path -> its old one: the new path inherits the base's heaviness.
    renamed_from = {e["filename"]: e["previous_filename"] for e in entries
                    if e["status"] == "renamed" and is_workflow(e["filename"]) and is_workflow(e.get("previous_filename", ""))}
    runs = api(f"repos/{{owner}}/{{repo}}/actions/runs?head_sha={head}&event=pull_request&per_page=100")["workflow_runs"]
    # A run lists its pull requests only while they are open in this repository; a run with an
    # empty list (a fork's, or after the merge) counts when it ran on the pull request's branch in
    # the pull request's head repository.
    branch, repo_id = pr["head"]["ref"], (pr["head"].get("repo") or {}).get("id")
    listed = [r for r in runs if r["head_sha"] == head and any(p["number"] == number for p in r["pull_requests"])]
    unlisted = [r for r in runs if r["head_sha"] == head and not r["pull_requests"]
                and r.get("head_branch") == branch and (r.get("head_repository") or {}).get("id") == repo_id]
    status = 0
    if unlisted:
        # An empty association can't tell apart two pull requests from this branch to different
        # bases (main and exp/next): their runs would credit each other. A closed one counts only
        # when it was closed at this head; older heads have no runs here.
        others = api(f"repos/{{owner}}/{{repo}}/pulls?head={pr['head']['label']}&state=all&per_page=100")
        bases = {o["base"]["ref"] for o in others
                 if o["state"] == "open" or o["head"]["sha"] == head} | {base}
        if len(bases) > 1:
            return 3, [f"WAIT unresolved: {len(unlisted)} run(s) on {branch} list no pull request, and the "
                       f"branch is open to {', '.join(sorted(bases))}; can't tell which they ran for.",
                       f"pr-ci-status: #{number} @ {head[:8]}: unresolved"]
    runs = sorted(listed + unlisted, key=lambda r: (r["created_at"], r["id"]), reverse=True)

    def worse(code):
        nonlocal status
        status = 1 if 1 in (status, code) else max(status, code)

    ready_times = []
    reused_from = {}

    def readied_since(t):
        """Whether the pull request was marked ready after `t` (read once, when needed)."""
        if not ready_times:
            ready_times.append([e["created_at"] for e in api(f"repos/{{owner}}/{{repo}}/issues/{number}/events?per_page=100")
                                if e["event"] == "ready_for_review"])
        return any(r > t for r in ready_times[0])

    # Every workflow the base has, and every workflow a run on the head came from.
    for path in sorted(set(workflows) | set(changed) | {r["path"] for r in runs}):
        # The base's version, and the one the pull request's runs use: its own where it changes
        # the file ("" where it deletes it), else the base's.
        text = workflows.get(path, "")
        ran_text = (changed[path] or "") if path in changed else text
        # The base's version of this workflow: at this path, or at the path it was renamed from.
        base_text = text or workflows.get(renamed_from.get(path, ""), "")
        if path in changed and has_full_ci(base_text):
            # The pull request changes its own gate: say so. A workflow it drops full-ci from is
            # still read as heavy, as the base's is; one it deletes (or renames out of
            # .github/workflows/) runs no more, so the WARN line is all that shows it.
            if changed[path] is None and path not in renamed_from.values():
                lines.append(f"WARN {path}: this pull request deletes a heavy workflow")
            elif changed[path] is not None and not has_full_ci(changed[path]):
                lines.append(f"WARN {path}: this pull request removes its full-ci job; read as heavy, as the base's is")
        mine = [r for r in runs if r["path"] == path]
        jobs_of_run = {r["id"]: api(f"repos/{{owner}}/{{repo}}/actions/runs/{r['id']}/jobs?per_page=100")["jobs"]
                       for r in mine}
        # Heavy if the base's file says so, or if any run on the head has the marker (a workflow
        # the pull request adds or gates).
        heavy = has_full_ci(base_text) or has_full_ci(ran_text) or any(j["name"] == "full-ci" for js in jobs_of_run.values() for j in js)
        chosen, full_ci, chosen_jobs = None, None, []
        for r in mine:
            jobs = jobs_of_run[r["id"]]
            if not heavy:
                # A cheap run that completed with every job skipped (a label other than ci:full)
                # passes to an older run, as a skipped marker does.
                if r["status"] == "completed" and jobs and all(j["conclusion"] == "skipped" for j in jobs):
                    continue
                chosen, chosen_jobs = r, jobs
                break
            marker = [j for j in jobs if j["name"] == "full-ci"]
            # Only a marker that skipped passes to an older run: a newer run whose jobs aren't
            # listed yet (queued) or never started (cancelled first) is the verdict run.
            if not marker or marker[0]["conclusion"] != "skipped":
                chosen, full_ci, chosen_jobs = r, (marker[0] if marker else None), jobs
                break
        if chosen is None and heavy and mine and readied_since(max(r["created_at"] for r in mine)):
            # Only the draft's runs so far: the one `gh pr ready` starts isn't listed yet.
            lines.append(f"WAIT {path}: marked ready after its newest run on {head[:8]}; the full run isn't listed yet")
            worse(3)
            continue
        if chosen is None and heavy and mine and prose_gated(jobs_of_run[mine[0]["id"]]):
            code, reused_lines, used = reuse(api, pr, path, mine[0], jobs_of_run[mine[0]["id"]])
            lines.extend(reused_lines)
            worse(code)
            if used:
                reused_from[path] = used
            continue
        if chosen is None:
            try:
                trig = triggered(pull_request_filters(ran_text), base, files, pr["changed_files"])
            except Unreadable as error:
                raise Unreadable(f"{path} at {(head if path in changed else pr['base']['sha'])[:8]}: {error}")
            shown = ", ".join(files[:10]) + (f" (+{len(files) - 10} more)" if len(files) > 10 else "")
            if not mine:
                if trig is None:
                    lines.append(f"FAIL {path}: no run on {head[:8]}, and over 300 changed files GitHub "
                                 f"matches its paths filter against the first 300 only: can't tell it shouldn't run")
                    worse(1)
                elif trig:
                    # Its runs may not exist yet (right after a push or `gh pr ready`).
                    lines.append(f"WAIT {path}: no run on {head[:8]} yet, and these files trigger it: {shown}")
                    worse(3)
            elif heavy or trig is not False:
                what = "skipped the full CI" if heavy else "skipped every job"
                lines.append(f"FAIL {path}: its runs on {head[:8]} all {what}, and these files trigger it: {shown}")
                worse(1)
            continue
        code, judged = judge(path, chosen, chosen_jobs, full_ci, heavy)
        lines.extend(judged)
        worse(code)
    summary = {0: "passed", 1: "not passed", 3: "still running"}[status]
    if reused_from:
        summary += " (reused: " + ", ".join(f"{p.rsplit('/', 1)[-1]} from {sha[:8]}" for p, sha in sorted(reused_from.items())) + ")"
    lines.append(f"pr-ci-status: #{number} @ {head[:8]}: {summary}")
    return status, lines


def decide(number, api):
    """verdict(), failing closed: any error is 1, never a pass."""
    try:
        return verdict(number, api)
    except Exception as error:  # noqa: BLE001 — every error must fail the verdict
        return 1, [f"pr-ci-status: couldn't judge #{number}: {type(error).__name__}: {error}"]


def repo_workflows():
    return {f".github/workflows/{p.name}": p.read_text(encoding="utf-8")
            for p in sorted((ROOT / ".github/workflows").glob("*.yml"))}


# --- self-test --------------------------------------------------------------------------------

HEAVY = """on:
  push:
    branches: [ "main" ]
  pull_request:
    branches: [ "main" ]
    paths-ignore:
      - '*.md'
      - 'docs/**'
      - 'Notes/**'
jobs:
  full-ci:
    runs-on: ubuntu-22.04
  build:
    runs-on: ubuntu-22.04
"""
CHEAP = """on:
  pull_request:
    paths:
      - 'Notes/plans/**'
      - '!Notes/plans/README.md'
jobs:
  check:
    runs-on: ubuntu-22.04
"""
WORKFLOWS = {".github/workflows/heavy.yml": HEAVY, ".github/workflows/cheap.yml": CHEAP}
# A base from before the draft gate: the heavy workflow without its full-ci job.
PRE_GATE = {".github/workflows/heavy.yml": HEAVY.replace("  full-ci:\n    runs-on: ubuntu-22.04\n", ""),
            ".github/workflows/cheap.yml": CHEAP}
HEAD = "5e9228c13383eb2c1bd2cc16495cbf23d28fec21"
BASE = "b0a5e0000000000000000000000000000000b0a5"


def contents(workflows, ref=BASE, listing=True, large=()):
    """The contents API's answers for `workflows` at `ref`: the directory listing and each file. A
    file in `large` answers as the API does over 1 MB (encoding "none", no content), its text in
    the git blobs API."""
    api = {}
    if listing:
        api[f"repos/{{owner}}/{{repo}}/contents/.github/workflows?ref={ref}"] = [
            {"type": "file", "name": path.rsplit("/", 1)[1], "path": path, "sha": f"blob-{ref[:4]}-{path}"}
            for path in workflows]
    for path, text in workflows.items():
        if text is None:
            continue
        sha, encoded = f"blob-{ref[:4]}-{path}", base64.b64encode(text.encode()).decode()
        if path in large:
            api[f"repos/{{owner}}/{{repo}}/contents/{path}?ref={ref}"] = {
                "type": "file", "encoding": "none", "content": "", "sha": sha}
            api[f"repos/{{owner}}/{{repo}}/git/blobs/{sha}"] = {"encoding": "base64", "content": encoded}
        else:
            api[f"repos/{{owner}}/{{repo}}/contents/{path}?ref={ref}"] = {
                "type": "file", "encoding": "base64", "content": encoded, "sha": sha}
    return api


def run(i, path, t, status="completed", conclusion="success", prs=(7,), head=HEAD, branch="topic", repo=100):
    # The fields read, in the shape `gh api .../actions/runs` returns them (recorded 2026-12-03).
    return {"id": i, "path": path, "event": "pull_request", "head_sha": head, "created_at": t,
            "status": status, "conclusion": None if status != "completed" else conclusion,
            "run_attempt": 1, "head_branch": branch, "head_repository": {"id": repo},
            "pull_requests": [{"number": n} for n in prs]}


def jobs(full_ci, build=None):
    # `gh api .../actions/runs/<id>/jobs`: name, status, conclusion per job.
    return {"total_count": 2, "jobs": [
        {"name": "full-ci", "status": "completed", "conclusion": full_ci},
        {"name": "build", "status": "completed", "conclusion": build or full_ci}]}


def fixture(draft=False, files=("Sources/A.swift",), runs=(), job_map=None, changed=None, mergeable=True,
            open_prs=(("main", 7),), closed_prs=(), base=None, events=(), head=None, large=()):
    api = {
        **contents(WORKFLOWS if base is None else base, large=large),
        **contents(head or {}, ref=HEAD, listing=False),
        "repos/{owner}/{repo}/issues/7/events?per_page=100":
            [{"event": e, "created_at": t} for e, t in events],
        "repos/{owner}/{repo}/pulls/7": {"number": 7, "draft": draft,
                                         "head": {"sha": HEAD, "ref": "topic", "label": "me:topic", "repo": {"id": 100}},
                                         "base": {"ref": "main", "sha": BASE, "repo": {"id": 100}}, "mergeable": mergeable,
                                         "mergeable_state": "dirty" if mergeable is False else "clean",
                                         "changed_files": len(files) if changed is None else changed},
        "repos/{owner}/{repo}/pulls/7/files?per_page=100": [
            {"filename": f, "status": "modified"} if isinstance(f, str)
            else dict({"filename": f[0], "status": f[1]}, **({"previous_filename": f[2]} if len(f) > 2 else {}))
            for f in files],
        f"repos/{{owner}}/{{repo}}/actions/runs?head_sha={HEAD}&event=pull_request&per_page=100":
            {"total_count": len(runs), "workflow_runs": list(runs)},
        "repos/{owner}/{repo}/pulls?head=me:topic&state=all&per_page=100":
            [{"number": n, "state": "open", "base": {"ref": b}, "head": {"sha": HEAD}} for b, n in open_prs]
            + [{"number": n, "state": "closed", "base": {"ref": b}, "head": {"sha": sha}} for b, n, sha in closed_prs],
    }
    for r in runs:
        j = (job_map or {}).get(r["id"], {"total_count": 0, "jobs": []})
        api[f"repos/{{owner}}/{{repo}}/actions/runs/{r['id']}/jobs?per_page=100"] = j
    return api


H, C = ".github/workflows/heavy.yml", ".github/workflows/cheap.yml"
W, N = ".github/workflows/build-and-test-windows.yml", ".github/workflows/new.yml"
# The Windows workflow's base: it and the cheap one.
WB = {W: HEAVY, C: CHEAP}
# The heavy workflow, its pull_request paths narrowed to Sources/.
NARROW = HEAVY.replace("    paths-ignore:\n      - '*.md'\n      - 'docs/**'\n      - 'Notes/**'\n",  # ci-prose: not read
                       "    paths:\n      - 'Sources/**'\n")
assert NARROW != HEAVY
# The heavy workflow without its full-ci job (a pull request that un-gates it).
UNGATED = HEAVY.replace("  full-ci:\n    runs-on: ubuntu-22.04\n", "")
assert UNGATED != HEAVY
# The heavy workflow's paths-ignore filter, as written.
IGNORE = "    paths-ignore:\n      - '*.md'\n      - 'docs/**'\n      - 'Notes/**'\n"  # ci-prose: not read
assert IGNORE in HEAVY


def head_case(text):
    """A pull request that changes Sources/A.swift and writes the heavy workflow as `text`, with
    no run listed yet."""
    return fixture(files=("Sources/A.swift", (H, "modified")), head={H: text}, runs=[])


# The heavy workflow, its events a list.
LISTED_ON = "on:\n  - push\n  - pull_request\njobs:\n" + HEAVY.split("jobs:\n", 1)[1]


def jobs_of(*pairs):
    return {"total_count": len(pairs), "jobs": [
        {"name": n, "status": "completed" if c else "in_progress", "conclusion": c} for n, c in pairs]}


def reading(workflows, api):
    """The fixture `api`, read against `workflows` instead of WORKFLOWS (at the base, and as the
    checkout's)."""
    kept = {k: v for k, v in api.items() if "/contents/" not in k}
    return dict(kept, **contents(workflows), __workflows__=workflows)


CASES = [
    # Runs from before the draft gate carry no full-ci job (#1035, #1029 on 2026-12-03).
    ("(a) a pre-gate run without the marker, still running, waits", 3,
     reading(PRE_GATE, fixture(runs=[run(2, H, "T2", status="in_progress")],
                               job_map={2: jobs_of(("build", None), ("macos (6.4.3)", "success"))}))),
    ("a run still going with a job that already failed fails at once", 1,
     reading(PRE_GATE, fixture(runs=[run(2, H, "T2", status="in_progress")],
                               job_map={2: jobs_of(("build", None), ("macos (6.4.3)", "failure"))}))),
    ("(b) a pre-gate run that completed with a failed job (the run concluded success) fails", 1,
     reading(PRE_GATE, fixture(runs=[run(2, H, "T2")],
                               job_map={2: jobs_of(("build", "success"), ("macos (6.4.3)", "failure"))}))),
    ("a pre-gate run read against a gated base passes when every job passed", 0,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("build", "success"), ("macos (6.4.3)", "success"))})),
    ("a pre-gate run read against a gated base fails on a skipped job", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("build", "success"), ("examples", "skipped"))})),
    ("no workflow files read is an error, never a pass", 1,
     reading({}, fixture(runs=[run(2, H, "T2", status="in_progress")], job_map={2: jobs_of(("build", None))}))),
    # #1042 round 1: the states with no evidence, not only the failures.
    ("MF1: from a pre-gate base, a newer all-skipped label run doesn't hide an older failed full run", 1,
     reading(PRE_GATE, fixture(runs=[run(3, H, "T3"), run(2, H, "T2", conclusion="failure")],
                               job_map={3: jobs_of(("full-ci", "skipped"), ("build", "skipped")),
                                        2: jobs_of(("full-ci", "success"), ("build", "failure"))}))),
    ("MF1: from a pre-gate base, a newer all-skipped run beside no full run isn't a pass", 1,
     reading(PRE_GATE, fixture(runs=[run(3, H, "T3")],
                               job_map={3: jobs_of(("full-ci", "skipped"), ("build", "skipped"))}))),
    ("MF2: a triggered cheap workflow with no run yet waits", 3,
     fixture(files=("Notes/plans/x.md",), runs=[])),  # ci-prose: not read
    ("a triggered heavy workflow with no run at all waits (the runs may not exist yet)", 3,
     fixture(runs=[])),
    ("a completed run with no conclusion doesn't pass", 1,
     fixture(runs=[run(2, H, "T2", conclusion=None)], job_map={2: jobs("success")})),
    ("an unknown job conclusion in a cheap workflow doesn't pass", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5")], job_map={5: jobs_of(("check", "neutral"))})),  # ci-prose: not read
    ("a failed job named report outside the nightly isn't advisory", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build", "success"), ("report", "failure"))})),
    # #1042 follow-up (review 6170857823): positive evidence, the base's workflow files, and the
    # states with no evidence.
    ("S1: a completed run with a job that has no conclusion fails", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build", None))})),
    ("S1: a completed cheap run that lists no jobs fails", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5")])),  # ci-prose: not read
    ("S1: the Windows workflow's run (the marker and its advisory job that ran) passes", 0,
     fixture(base=WB, runs=[run(2, W, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build and test (Windows)", "success"))})),
    ("S1: the Windows workflow's run whose advisory job skipped fails", 1,
     fixture(base=WB, runs=[run(2, W, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build and test (Windows)", "skipped"))})),
    # #1047 round 1 (review 6172019705).
    ("the Windows workflow's run whose advisory job was cancelled fails (cancelled isn't evidence)", 1,
     fixture(base=WB, runs=[run(2, W, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build and test (Windows)", "cancelled"))})),
    ("the Windows exception is the Windows workflow's only: elsewhere advisory jobs alone aren't evidence", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("full-ci", "success"), ("build and test (Windows)", "success"))})),
    ("MF: a workflow the pull request adds, its run not listed yet, waits", 3,
     fixture(files=("Sources/A.swift", (N, "added")), head={N: HEAVY},
             runs=[run(2, H, "T2")], job_map={2: jobs("success")})),
    ("MF: a workflow the pull request deletes isn't waited for (a WARN line says it deletes a heavy one)", 0,
     fixture(files=((H, "removed"), "Notes/plans/p.md"), head={H: None},  # ci-prose: not read
             runs=[run(5, C, "T5")], job_map={5: jobs_of(("check", "success"))}),
     f"WARN {H}: this pull request deletes a heavy workflow"),
    # #1048 (leftovers from #1047's review 6172174013).
    ("S: a renamed heavy workflow whose head drops full-ci keeps the base's heaviness: a skipped job fails", 1,
     fixture(files=((".github/workflows/heavy2.yml", "renamed", H),),
             head={".github/workflows/heavy2.yml": UNGATED},
             runs=[run(2, ".github/workflows/heavy2.yml", "T2")],
             job_map={2: jobs_of(("build", "success"), ("examples", "skipped"))}),
     "WARN .github/workflows/heavy2.yml: this pull request removes its full-ci job"),
    ("S: a pull request that drops a heavy workflow's full-ci job prints a WARN line", 0,
     fixture(files=((H, "modified"),), head={H: UNGATED}, runs=[run(2, H, "T2")],
             job_map={2: jobs_of(("build", "success"))}), f"WARN {H}: this pull request removes its full-ci job"),
    ("S: a renamed heavy workflow that keeps full-ci prints no WARN line", 0,
     fixture(files=((".github/workflows/heavy2.yml", "renamed", H),),
             head={".github/workflows/heavy2.yml": HEAVY},
             runs=[run(2, ".github/workflows/heavy2.yml", "T2")], job_map={2: jobs("success")}), "!WARN"),
    ("nit: a head `on:` block the reader can't parse (quoted key) is unreadable, not untriggered", 1,
     fixture(files=((H, "modified"),), head={H: HEAVY.replace("on:", '"on":', 1)}, runs=[])),
    ("nit: a head `on:` block indented past two spaces is unreadable", 1,
     fixture(files=((H, "modified"),), head={H: HEAVY.replace("\n  ", "\n    ")}, runs=[])),
    ("nit: a head `on:` event the reader doesn't know (a quoted key) is unreadable", 1,
     fixture(files=((H, "modified"),), head={H: HEAVY.replace("  pull_request:", '  "pull_request":', 1)}, runs=[])),
    ("nit: a head workflow with two `on:` lines is unreadable", 1,
     fixture(files=((H, "modified"),), head={H: "on:\n  push:\n" + HEAVY}, runs=[])),
    ("nit: a head `on:` event list (`- pull_request`) is read: triggered with no run waits", 3,
     fixture(files=((H, "modified"),), head={H: LISTED_ON}, runs=[])),
    # #1051 round 1 (review on 162680e2): the reader refuses every line it doesn't consume.
    ("r1 MF: a compact sequence under paths (items at the key's indent) is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n    - 'Sources/**'\n"))),
    ("r1 MF: a compact sequence under branches is unreadable", 1,
     head_case(HEAVY.replace('    branches: [ "main" ]\n    paths-ignore', "    branches:\n    - main\n    paths-ignore"))),
    ("r1 MF: paths items at indent 5 are unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n     - 'Sources/**'\n"))),
    ("r1 MF: a quoted paths item with a trailing comment is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - 'Sources/**' # sources\n"))),
    ("r1 MF: an unquoted paths item with a trailing comment is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - Sources/** # sources\n"))),
    ("r1 MF: an `- event` item with a trailing comment is unreadable", 1,
     head_case(LISTED_ON.replace("  - pull_request\n", "  - pull_request # PRs\n"))),
    ("r1 MF: a flow list over two lines is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths: [ 'docs/**',\n      'Sources/**' ]\n"))),
    ("r1 MF: a filter key with no items is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n"))),
    ("r1 S: events at indent 1 are unreadable", 1,
     head_case("on:\n push:\n pull_request:\njobs:\n" + HEAVY.split("jobs:\n", 1)[1])),
    ("r1 S: events at indent 3 (valid YAML, every event there) are unreadable", 1,
     head_case("on:\n   push:\n   pull_request:\njobs:\n" + HEAVY.split("jobs:\n", 1)[1])),
    ("r2 nit: pull_request's keys at indent 3 (valid YAML) are unreadable, not skipped", 1,
     head_case(HEAVY.replace("  pull_request:\n    branches: [ \"main\" ]\n" + IGNORE,
                             "  pull_request:\n   paths:\n      - 'docs/**'\n"))),
    # #1051 round 2 (review on 018f5a13).
    ("r2 MF: an indentless event list under `on:` (`- pull_request` at column 0) is unreadable", 1,
     head_case("on:\n- push\n- pull_request\njobs:\n" + HEAVY.split("jobs:\n", 1)[1])),
    ("r2 MF: an empty bare `on:` at the end of the file is unreadable", 1,
     head_case(HEAVY.split("on:\n", 1)[0] + "jobs:\n" + HEAVY.split("jobs:\n", 1)[1] + "on:\n")),
    ("r2 S: a double-quoted item with an escape is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - \"\\x53ources/**\"\n"))),
    ("r2 S: an inline `on:` list item with an escape is unreadable", 1,
     head_case(HEAVY.replace(HEAVY.split("jobs:\n", 1)[0], "on: [push, \"pull\\u005frequest\"]\n"))),
    ("r2 S: an item with an anchor is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - &source Sources/**\n"))),
    ("r2 S: an unquoted item with a leading `!` (a tag) is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths-ignore:\n      - !Notes/**\n"))),
    ("r2 S: an item with a tab before its comment is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - Sources/**\t# sources\n"))),
    # #1051 round 3 (review on b9e78512).
    ("r3 S: a `[a-z]` class in an item is unreadable (glob_regex doesn't implement it)", 1,
     fixture(files=("Sources/a.swift", (H, "modified")),
             head={H: HEAVY.replace(IGNORE, "    paths: [ 'Sources/[a-z].swift' ]\n")}, runs=[])),
    ("r3 S: a `?` in a quoted item is unreadable (GitHub's `?` makes the character before optional)", 1,
     fixture(files=("page.js", (H, "modified")),
             head={H: HEAVY.replace(IGNORE, "    paths:\n      - '*.jsx?'\n")}, runs=[])),
    ("r3 S: a `?` in a plain item is unreadable", 1,
     head_case(HEAVY.replace(IGNORE, "    paths:\n      - Sources/?.swift\n"))),
    ("r3 nit: a no-break space after a plain item is unreadable, not trimmed", 1,
     head_case(HEAVY.replace(IGNORE, "    paths-ignore:\n      - Sources/** \n"))),
    ("r3 nit: a tab after an inline `on:` value is unreadable", 1,
     head_case("on: push\t\njobs:\n" + HEAVY.split("jobs:\n", 1)[1])),
    ("r3 nit: a tab indenting an event is unreadable (it would read as column 0, the event lost)", 1,
     head_case("on:\n  push:\n\tpull_request:\njobs:\n" + HEAVY.split("jobs:\n", 1)[1])),
    ("r2 S: a quoted flow item holding a comma is one pattern (triggered, no run: waits)", 3,
     fixture(files=("Sources/a,b.swift", (H, "modified")),
             head={H: HEAVY.replace(IGNORE, "    paths: [ 'Sources/a,b.swift' ]\n")}, runs=[])),
    ("r1: an event key whose only value is a comment is read (triggered, no run: waits)", 3,
     head_case(HEAVY.replace("  pull_request:", "  workflow_dispatch: # manual\n  pull_request:"))),
    ("r1 nit: `full-ci: # marker` is the marker: no removal WARN", 0,
     fixture(files=((H, "modified"),), head={H: HEAVY.replace("  full-ci:\n", "  full-ci: # marker\n")},
             runs=[run(2, H, "T2")], job_map={2: jobs("success")}), "!WARN"),
    ("r1 nit: a renamed entry without previous_filename is unreadable", 1,
     fixture(files=((".github/workflows/heavy2.yml", "renamed"),), head={".github/workflows/heavy2.yml": HEAVY},
             runs=[run(2, ".github/workflows/heavy2.yml", "T2")], job_map={2: jobs("success")})),
    ("nit: in the Windows workflow, another advisory job's failure isn't the Windows job's evidence", 1,
     fixture(base=WB, runs=[run(2, W, "T2")], job_map={2: jobs_of(
         ("full-ci", "success"), ("build and test (Windows)", "skipped"), ("e2e-matchmaking-tests", "failure"))})),
    ("nit: over 3000 changed files the files list is incomplete: unreadable", 1,
     fixture(files=tuple(f"docs/{i}.md" for i in range(3000)), changed=3001,  # ci-prose: not read
             runs=[run(2, H, "T2"), run(5, C, "T5")],
             job_map={2: jobs("success"), 5: jobs_of(("check", "success"))})),
    ("MF: a workflow whose paths the pull request narrows is triggered by its head version", 0,
     fixture(files=((H, "modified"), "Notes/plans/p.md"), head={H: NARROW},  # ci-prose: not read
             runs=[run(5, C, "T5")], job_map={5: jobs_of(("check", "success"))})),
    ("MF: a renamed workflow: the old path is gone, the new one's head version decides", 0,
     fixture(files=((".github/workflows/heavy2.yml", "renamed", H), "Notes/plans/p.md"),  # ci-prose: not read
             head={".github/workflows/heavy2.yml": NARROW},
             runs=[run(5, C, "T5")], job_map={5: jobs_of(("check", "success"))})),
    ("nit: a workflow file over 1 MB (contents encoding none) is read from its blob", 3,
     fixture(runs=[], large=(H,))),
    ("S1: a heavy run listing only its marker fails", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("full-ci", "success"))})),
    ("S1: a completed cheap run whose only job is an advisory skip fails", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5")],  # ci-prose: not read
             job_map={5: jobs_of(("e2e-matchmaking-tests", "skipped"))})),
    ("S1: a cheap workflow whose only run on the head skipped every job fails", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5")], job_map={5: jobs_of(("check", "skipped"))})),  # ci-prose: not read
    ("S1: a cheap workflow's all-skipped label run passes to the older run that checked", 0,
     fixture(files=("Notes/plans/p.md",), runs=[run(6, C, "T6"), run(5, C, "T5")],  # ci-prose: not read
             job_map={6: jobs_of(("check", "skipped")), 5: jobs_of(("check", "success"))})),
    ("S2: the workflows are the base's: one the checkout lacks, triggered with no run yet, waits", 3,
     dict(fixture(runs=[]), __workflows__={C: CHEAP})),
    ("S2: no workflow files at the base is an error", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs("success")}, base={})),
    ("nit: just after `gh pr ready`, with only draft runs on the head, the full run waits", 3,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(("full-ci", "skipped"), ("build", "skipped"))},
             events=(("convert_to_draft", "T1"), ("ready_for_review", "T3")))),
    ("nit: readied before the newest all-skipped run, with no full run since, fails", 1,
     fixture(runs=[run(4, H, "T4")], job_map={4: jobs_of(("full-ci", "skipped"), ("build", "skipped"))},
             events=(("ready_for_review", "T3"),))),
    ("nit: a files list shorter than changed_files is an error", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs("success")}, changed=5)),
    ("a failed run of a workflow the base doesn't have still fails", 1,
     fixture(runs=[run(2, H, "T2"), run(6, ".github/workflows/gone.yml", "T6", conclusion="failure")],
             job_map={2: jobs("success")})),
    ("a draft head, every heavy job skipped, doesn't pass", 1,
     fixture(draft=True, runs=[run(1, H, "T1")], job_map={1: jobs("skipped")})),
    ("a ready head whose only heavy run skipped full-ci (run before ready) doesn't pass", 1,
     fixture(runs=[run(1, H, "T1")], job_map={1: jobs("skipped")})),
    ("a ready head with a full run that passed passes", 0,
     fixture(runs=[run(2, H, "T2"), run(1, H, "T1")], job_map={2: jobs("success"), 1: jobs("skipped")})),
    ("a non-ci:full label run after the full run isn't the verdict run", 0,
     fixture(runs=[run(3, H, "T3"), run(2, H, "T2")], job_map={3: jobs("skipped"), 2: jobs("success")})),
    ("a non-ci:full label run after a failed full run doesn't hide the failure", 1,
     fixture(runs=[run(3, H, "T3"), run(2, H, "T2", conclusion="failure")],
             job_map={3: jobs("skipped"), 2: jobs("success", "failure")})),
    ("a full run still running waits", 3,
     fixture(runs=[run(2, H, "T2", status="in_progress")], job_map={2: {"jobs": [
         {"name": "full-ci", "status": "completed", "conclusion": "success"},
         {"name": "build", "status": "in_progress", "conclusion": None}]}})),
    ("a cancelled full run (converted to draft and back, no new run) doesn't pass", 1,
     fixture(runs=[run(2, H, "T2", conclusion="cancelled")], job_map={2: jobs("success", "cancelled")})),
    ("a conflicting pull request (no runs start) doesn't pass, even with a passed full run", 1,
     fixture(mergeable=False, runs=[run(2, H, "T2")], job_map={2: jobs("success")})),
    ("a docs-only change needs no heavy run", 0, fixture(files=("docs/a.md", "README.md"))),  # ci-prose: not read
    ("over 300 changed files, a path-filtered workflow with no run can't be judged: 1, not a wait", 1,
     fixture(files=tuple(f"docs/{i}.md" for i in range(301)))),  # ci-prose: not read
    ("a cheap workflow's failure on the head fails", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(4, C, "T4", conclusion="failure")])),  # ci-prose: not read
    ("a cheap workflow's newest run decides", 0,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5"), run(4, C, "T4", conclusion="failure")],  # ci-prose: not read
             job_map={5: jobs_of(("check", "success")), 4: jobs_of(("check", "failure"))})),
    ("a run with no pull_requests on the pull request's branch counts", 0,
     fixture(runs=[run(2, H, "T2", prs=())], job_map={2: jobs("success")})),
    ("a run with no pull_requests on another branch isn't read (so none yet: waits)", 3,
     fixture(runs=[run(2, H, "T2", prs=(), branch="other")], job_map={2: jobs("success")})),
    ("a newer run whose jobs aren't listed yet waits; the older green run isn't the verdict", 3,
     fixture(runs=[run(3, H, "T3", status="queued"), run(2, H, "T2")],
             job_map={3: {"total_count": 0, "jobs": []}, 2: jobs("success")})),
    ("a newer run that completed with no jobs (cancelled before they started) decides", 1,
     fixture(runs=[run(3, H, "T3", conclusion="cancelled"), run(2, H, "T2")],
             job_map={3: {"total_count": 0, "jobs": []}, 2: jobs("success")})),
    ("a heavy job skipped in a full run fails", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs("success", "skipped")})),
    ("an advisory job (Windows) red under a green full run passes, with a WARN line", 0,
     fixture(base=WB, runs=[run(2, W, "T2")], job_map={2: {"total_count": 3, "jobs": [
         {"name": "full-ci", "status": "completed", "conclusion": "success"},
         {"name": "build and test (Windows)", "status": "completed", "conclusion": "failure"},
         {"name": "e2e-matchmaking-tests", "status": "completed", "conclusion": "skipped"}]}}), "WARN"),
    ("a nightly-shaped full run (report, macos, matchmaking skipped by design) passes", 0,
     fixture(files=("docs/x.md",), runs=[run(2, ".github/workflows/nightly.yml", "T2")], job_map={2: {"total_count": 6, "jobs": [  # ci-prose: not read
         {"name": "full-ci", "status": "completed", "conclusion": "success"},
         {"name": "gate", "status": "completed", "conclusion": "success"},
         {"name": "build-and-test / build (variants)", "status": "completed", "conclusion": "success"},
         {"name": "build-and-test / macos (6.4.3)", "status": "completed", "conclusion": "skipped"},
         {"name": "e2e / e2e-matchmaking-tests", "status": "completed", "conclusion": "skipped"},
         {"name": "report", "status": "completed", "conclusion": "skipped"}]}})),
    ("a called heavy job skipped in a nightly-shaped run fails", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: {"total_count": 2, "jobs": [
         {"name": "full-ci", "status": "completed", "conclusion": "success"},
         {"name": "build-and-test / build (variants)", "status": "completed", "conclusion": "skipped"}]}})),
    # #1078: in the nightly's run the callees' gate jobs carry the caller's prefix, and their
    # prose gates and prose-reuse markers skip by design.
    ("a nightly-shaped full run whose callees' prose-gate and prose-reuse skipped passes", 0,
     fixture(files=("docs/x.md",), runs=[run(2, ".github/workflows/nightly.yml", "T2")], job_map={2: jobs_of(  # ci-prose: not read
         ("full-ci", "success"), ("gate", "success"), ("build-and-test / full-ci", "success"),
         ("build-and-test / build (variants)", "success"), ("build-and-test / prose-gate", "skipped"),
         ("build-and-test / prose-reuse", "skipped"), ("e2e / full-ci", "success"), ("e2e / e2e-tests", "success"),
         ("e2e / prose-gate", "skipped"), ("e2e / prose-reuse", "skipped"), ("report", "skipped"))})),
    ("a heavy run's own prose-gate skipped still fails (only a called one skips by design)", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(
         ("full-ci", "success"), ("build", "success"), ("prose-gate", "skipped"), ("prose-reuse", "skipped"))})),
    ("a called prose-gate that failed fails", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(
         ("full-ci", "success"), ("build", "success"), ("build-and-test / prose-gate", "failure"))})),
    ("a run whose only successes are gate jobs, a called full-ci included, has no evidence", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: jobs_of(
         ("full-ci", "success"), ("build-and-test / full-ci", "success"), ("build-and-test / prose-gate", "success"))})),
    ("a full run that skipped the standalone macos job fails (only the nightly call's macos is advisory)", 1,
     fixture(runs=[run(2, H, "T2")], job_map={2: {"total_count": 2, "jobs": [
         {"name": "full-ci", "status": "completed", "conclusion": "success"},
         {"name": "macos (6.4.3)", "status": "completed", "conclusion": "skipped"}]}})),
    ("a run with no pull_requests, a closed pull request from the branch to another base at this head, is unresolved", 3,
     fixture(runs=[run(2, H, "T2", prs=())], job_map={2: jobs("success")},
             closed_prs=(("exp/next", 9, HEAD),))),
    ("a closed pull request to another base at an older head doesn't make it unresolved", 0,
     fixture(runs=[run(2, H, "T2", prs=())], job_map={2: jobs("success")},
             closed_prs=(("exp/next", 9, "1" * 40),))),
    ("a run with no pull_requests from another repository's branch of the same name isn't read (waits)", 3,
     fixture(runs=[run(2, H, "T2", prs=(), repo=200)], job_map={2: jobs("success")})),
    ("a run with no pull_requests, its branch open to two bases, is unresolved", 3,
     fixture(runs=[run(2, H, "T2", prs=())], job_map={2: jobs("success")},
             open_prs=(("main", 7), ("exp/next", 9)))),
    ("a run for another pull request or head isn't read (waits)", 3,
     fixture(runs=[run(1, H, "T1", prs=(8,)), run(2, H, "T2", head="0" * 40)],
             job_map={1: jobs("success"), 2: jobs("success")})),
]

# --- #1061: a prose-only head reuses an earlier head's full run --------------------------------
E1 = "e1" * 20
E2 = "e2" * 20
PROSE_TEXT = "# c\nNotes/**\ndocs/**\n**/*.md\n!**/*.docc/**\n!docs/turns/README*.md\n"
GATED = (("prose-gate", "success"), ("full-ci", "skipped"), ("prose-reuse", "success"), ("build", "skipped"))
FULL = (("prose-gate", "success"), ("full-ci", "success"), ("prose-reuse", "skipped"), ("build", "success"))
# A draft's run: the gate succeeded, the heavy jobs skipped for the draft, the marker skipped.
DRAFT = (("prose-gate", "success"), ("full-ci", "skipped"), ("prose-reuse", "skipped"), ("build", "skipped"))


def compare(files, commits=1, total=None, status="ahead", merge=False):
    return {"status": status, "total_commits": commits if total is None else total,
            "commits": [{"sha": "c" * 40, "parents": [{}, {}] if merge and i == 0 else [{}]} for i in range(commits)],
            "files": [f if isinstance(f, dict) else {"filename": f, "status": "modified"} for f in files]}


def reuse_case(delta=("Notes/p.md",), own=GATED, own_status="completed", earlier=FULL, earlier_status="completed",  # ci-prose: not read
               base_list=PROSE_TEXT, head_list=None, fork=False, branch=None, compares=None, cmp=None,
               events=(), ref="topic", extra=None):
    """The head's newest run of the heavy workflow is prose-gated; E1's run on the branch is full."""
    api = fixture(runs=[run(3, H, "T3", status=own_status)], job_map={3: jobs_of(*own)}, events=events)
    api["repos/{owner}/{repo}/pulls/7"]["head"]["ref"] = ref
    if fork:
        api["repos/{owner}/{repo}/pulls/7"]["base"]["repo"] = {"id": 999}
    if base_list is not None:
        api[f"repos/{{owner}}/{{repo}}/contents/{PROSE_LIST}?ref=main"] = {
            "type": "file", "encoding": "base64", "content": base64.b64encode(base_list.encode()).decode()}
    if head_list is not None:
        api[f"repos/{{owner}}/{{repo}}/contents/{PROSE_LIST}?ref={HEAD}"] = {
            "type": "file", "encoding": "base64", "content": base64.b64encode(head_list.encode()).decode()}
    branch_runs = branch if branch is not None else [run(2, H, "T2", head=E1, status=earlier_status)]
    api[f"repos/{{owner}}/{{repo}}/actions/runs?branch={urllib.parse.quote(ref, safe='')}&event=pull_request&per_page=100"] = {
        "total_count": len(branch_runs), "workflow_runs": branch_runs}
    api["repos/{owner}/{repo}/actions/runs/2/jobs?per_page=100"] = jobs_of(*earlier)
    api["repos/{owner}/{repo}/actions/runs/1/jobs?per_page=100"] = jobs_of(*FULL)
    api["repos/{owner}/{repo}/actions/runs/4/jobs?per_page=100"] = jobs_of(*GATED)
    api[f"repos/{{owner}}/{{repo}}/compare/{E1}...{HEAD}"] = cmp or compare(delta)
    for (a, b), answer in (compares or {}).items():
        api[f"repos/{{owner}}/{{repo}}/compare/{a}...{b}"] = answer
    api.update(extra or {})
    return api


REUSED = "ok   .github/workflows/heavy.yml run 2 (reused from e1e1e1e1"
CASES += [
    ("prose-only head reuses the earlier head's full run", 0,
     reuse_case(), REUSED, "pr-ci-status: #7 @ 5e9228c1: passed (reused: heavy.yml from e1e1e1e1)"),
    ("the reused run still running waits", 3, reuse_case(earlier=(("prose-gate", "success"), ("full-ci", None), ("build", None)),
                                                          earlier_status="in_progress")),
    ("the reused run failed", 1, reuse_case(earlier=(("prose-gate", "success"), ("full-ci", "success"), ("build", "failure")))),
    ("the reused run is judged as a full run: a skipped heavy job fails", 1,
     reuse_case(earlier=(("prose-gate", "success"), ("full-ci", "success"), ("build", "skipped"), ("examples", "success")))),
    ("the head's own prose-gated run still running waits", 3,
     reuse_case(own=(("prose-gate", "success"), ("full-ci", "skipped"), ("prose-reuse", "success"), ("lints", None)),
                own_status="in_progress")),
    ("a full run with the prose-reuse marker skipped passes", 0,
     fixture(runs=[run(3, H, "T3")], job_map={3: jobs_of(*FULL)}), "ok   .github/workflows/heavy.yml run 3: success"),
    ("a full run with another heavy job skipped still fails", 1,
     fixture(runs=[run(3, H, "T3")], job_map={3: jobs_of(*FULL, ("examples", "skipped"))})),
    ("a skipped heavy job whose name only contains the marker's still fails", 1,
     fixture(runs=[run(3, H, "T3")], job_map={3: jobs_of(*FULL, ("prose-reuse-check", "skipped"))})),
    ("the head's own run with a failed cheap job fails", 1,
     reuse_case(own=(("prose-gate", "success"), ("full-ci", "skipped"), ("prose-reuse", "success"), ("lints", "failure")))),
    ("code in E...H isn't reused", 1, reuse_case(delta=("Notes/p.md", "Sources/A.swift")), "FAIL .github/workflows/heavy.yml: its run"),  # ci-prose: not read
    ("a rename from code into prose isn't reused", 1,
     reuse_case(delta=({"filename": "Notes/Code.md", "previous_filename": "Sources/A/Code.swift", "status": "renamed"},))),  # ci-prose: not read
    ("a merge in E...H isn't reused", 1, reuse_case(cmp=compare(["Notes/p.md"], commits=2, merge=True))),  # ci-prose: not read
    ("E not an ancestor of H (force push) isn't reused", 1, reuse_case(cmp=compare(["Notes/p.md"], status="diverged"))),  # ci-prose: not read
    ("the PR widens the prose list: never reused", 1,
     reuse_case(delta=("scripts/ci-prose-paths.txt", "Sources/A.swift"), head_list="**\n")),
    ("a list widened at the head (before E) isn't read: the base's list judges", 1,
     reuse_case(delta=("Sources/A.swift",), head_list="**\n")),
    ("a wide list at the base still can't make a guarded path prose", 1,
     reuse_case(delta=("scripts/pr-ci-status.sh",), base_list="**\n")),
    ("a workflow change in E...H isn't reused", 1, reuse_case(delta=(".github/workflows/heavy.yml",), base_list="**\n")),
    ("a guarded rename (a workflow moved to Notes/x.md) isn't reused", 1,
     reuse_case(delta=({"filename": "Notes/x.md", "previous_filename": ".github/workflows/heavy.yml", "status": "renamed"},))),  # ci-prose: not read
    ("exactly 300 files is the compare limit: not reused", 1, reuse_case(delta=tuple(f"Notes/{i}.md" for i in range(300)))),  # ci-prose: not read
    ("299 files is under the limit: reused", 0, reuse_case(delta=tuple(f"Notes/{i}.md" for i in range(299))), REUSED),  # ci-prose: not read
    ("250 commits of 251: not reused", 1, reuse_case(cmp=compare(["Notes/p.md"], commits=250, total=251))),  # ci-prose: not read
    ("250 commits of 250: reused", 0, reuse_case(cmp=compare(["Notes/p.md"], commits=250)), REUSED),  # ci-prose: not read
    ("a fork's pull request reuses nothing", 1, reuse_case(fork=True), "FAIL .github/workflows/heavy.yml: its run on 5e9228c1 skipped the full CI, and a fork"),
    ("no list on the base branch reuses nothing", 1, reuse_case(base_list=None)),
    ("a list at the base commit only isn't read: the base branch's tip is", 1, reuse_case(base_list=None, extra={
        f"repos/{{owner}}/{{repo}}/contents/{PROSE_LIST}?ref={BASE}": {
            "type": "file", "encoding": "base64", "content": base64.b64encode(PROSE_TEXT.encode()).decode()}})),
    ("the head's own exclude narrows the base branch's list", 1,
     reuse_case(delta=("Notes/read-by-a-test.md",), head_list=PROSE_TEXT + "!Notes/read-by-a-test.md\n")),  # ci-prose: not read
    ("a head with the same list reuses", 0, reuse_case(head_list=PROSE_TEXT), REUSED),
    ("an API error reading the head's list (HTTP 502) reuses nothing", 1,
     reuse_case(extra={f"repos/{{owner}}/{{repo}}/contents/{PROSE_LIST}?ref={HEAD}":
                       ApiError(f"gh api contents: gh: Server Error (HTTP 502)")})),
    ("an unreadable head list (not a 404) reuses nothing", 1,
     reuse_case(extra={f"repos/{{owner}}/{{repo}}/contents/{PROSE_LIST}?ref={HEAD}": {"encoding": "gzip"}})),
    ("no earlier full run: not passed, with the ci:full hint", 1,
     reuse_case(earlier=(("prose-gate", "success"), ("full-ci", "skipped"), ("build", "skipped"))),
     "FAIL .github/workflows/heavy.yml: its run on 5e9228c1 skipped the full CI as prose only, but no earlier head"),
    ("a chain of prose pushes reuses the last full head", 0,
     reuse_case(branch=[run(4, H, "T2b", head=E2), run(1, H, "T1", head=E1)],
                compares={(E2, HEAD): compare(["Notes/q.md"])}),  # ci-prose: not read
     "ok   .github/workflows/heavy.yml run 1 (reused from e1e1e1e1"),
    ("another workflow's earlier run isn't reused", 1,
     reuse_case(branch=[run(2, C, "T2", head=E1)])),
    ("just after `gh pr ready`, only the draft's runs: wait, not fail", 3,
     reuse_case(own=DRAFT, events=(("ready_for_review", "T4"),)),
     "WAIT .github/workflows/heavy.yml: marked ready after its newest run"),
    ("just after `gh pr ready`, a draft's prose-reuse run: wait for the ready run", 3,
     reuse_case(events=(("ready_for_review", "T4"),)),
     "WAIT .github/workflows/heavy.yml: marked ready after its newest run"),
    ("a draft's run (gate success, marker skipped) isn't a reuse", 1, reuse_case(own=DRAFT),
     "FAIL .github/workflows/heavy.yml: its runs on 5e9228c1 all skipped the full CI"),
    ("a gate success with full-ci skipped but no marker isn't a reuse", 1,
     reuse_case(own=(("prose-gate", "success"), ("full-ci", "skipped"), ("build", "skipped"))),
     "FAIL .github/workflows/heavy.yml: its runs on 5e9228c1 all skipped the full CI"),
    ("the branch is URL-encoded in the runs query", 0, reuse_case(ref="feat/a+b#1"), REUSED),
    ("a run whose full CI skipped without a prose gate isn't a reuse (today's rule)", 1,
     fixture(runs=[run(3, H, "T3")], job_map={3: jobs_of(("full-ci", "skipped"), ("build", "skipped"))}),
     "FAIL .github/workflows/heavy.yml: its runs on 5e9228c1 all skipped the full CI"),
]

GLOBS = [  # (patterns, path, matched)
    (["*.md"], "README.md", True), (["*.md"], "docs/a.md", False), (["docs/**"], "docs/x/y.md", True),  # ci-prose: not read
    (["scripts/nightly-*.sh"], "scripts/nightly-a.sh", True), (["scripts/nightly-*.sh"], "scripts/x/nightly-a.sh", False),
    (["Notes/plans/**", "!Notes/plans/README.md"], "Notes/plans/README.md", False),  # ci-prose: not read
    (["**/Package.resolved"], "Package.resolved", True), (["**/Package.resolved"], "Examples/D/Package.resolved", True),
    (["exp/**"], "exp/a/b", True), (["main"], "mainline", False),
]


NOT_FOUND = object()


def fetch(answers, p):
    """A recorded answer; a path that isn't recorded is a 404, as the contents API answers it."""
    if p not in answers or answers[p] is NOT_FOUND:
        raise NotFound(f"gh api {p}: gh: Not Found (HTTP 404)")
    if isinstance(answers[p], Exception):
        raise answers[p]
    return answers[p]


def self_test():
    failed = 0
    for name, want, api, *shown in CASES:
        got, lines = decide(7, lambda p, a=api: fetch(a, p))
        # A shown prefix must start some line; "!prefix" must start none.
        ok = got == want and all(
            (not any(line.startswith(x[1:]) for line in lines)) if x.startswith("!")
            else any(line.startswith(x) for line in lines) for x in shown)
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f": got {got}, want {want}; " + " | ".join(lines)))
    for patterns, path, want in GLOBS:
        ok = matches_any_in_order(patterns, path) == want
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} glob {patterns} {'matches' if want else 'skips'} {path}")
    filters = pull_request_filters(HEAVY)
    # ci-prose: fixtures begin
    ok = filters == {"trigger": True, "branches": ["main"], "paths": None, "paths-ignore": ["*.md", "docs/**", "Notes/**"]}
    # ci-prose: fixtures end
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} the filter reader reads a workflow's pull_request block" + ("" if ok else f": {filters}"))
    for path, text in repo_workflows().items():
        try:
            f = pull_request_filters(text)
        except Unreadable as error:
            print(f"FAIL {path}: {error}")
            failed += 1
            continue
        if f["trigger"] and f["paths"] is not None and f["paths-ignore"] is not None:
            print(f"FAIL {path}: both paths and paths-ignore")
            failed += 1
    # Pagination: pages merge, and a short read against total_count is an error.
    merged = merge_pages([{"total_count": 3, "jobs": [1, 2]}, {"total_count": 3, "jobs": [3]}])
    ok = merged["jobs"] == [1, 2, 3]
    try:
        merge_pages([{"total_count": 3, "jobs": [1, 2]}])
        ok = False
    except ApiError:
        pass
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} pages merge, and a short read against total_count is an error")
    # gh's HTTP 404 is NotFound; any other failure is a plain ApiError.
    kinds = tuple(type(api_error("x", e)).__name__ for e in (
        subprocess.CalledProcessError(1, ["gh"], stderr="gh: Not Found (HTTP 404)\n"),
        subprocess.CalledProcessError(1, ["gh"], stderr="gh: Server Error (HTTP 502)\n"),
        subprocess.CalledProcessError(1, ["gh"], stderr="gh: Forbidden (HTTP 403)\n"),
        subprocess.CalledProcessError(1, ["gh"], stderr="gh: No commit found for the ref x (HTTP 404)\n"),
        OSError("no gh")))
    ok = kinds == ("NotFound", "ApiError", "ApiError", "ApiError", "ApiError")
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} gh's Not Found 404 is NotFound; a 502, a 403, a missing ref's 404 or an OSError isn't"
          + ("" if ok else f": {kinds}"))
    # The gate's guarded set is this one (#1061).
    gate = (ROOT / "scripts/ci-prose-gate.sh").read_text(encoding="utf-8")
    m = re.search(r"^GUARDED = (\[.*?\])$", gate, re.M | re.S)
    ok = m is not None and eval(m.group(1), {}) == GUARDED  # noqa: S307 — a list literal from our own file
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} ci-prose-gate.sh's GUARDED is this script's")
    # The copy WARN: none when piped, none for main's blob, one for another blob or no origin/main.
    outputs = {("hash-object", "f"): "aaa\n", ("rev-parse", "origin/main:scripts/pr-ci-status.sh"): "aaa\n"}
    same = copy_warning("f", 7, lambda a: outputs.get(tuple(a)))
    other = copy_warning("f", 7, lambda a: {"hash-object": "bbb\n"}.get(a[0], outputs.get(tuple(a))))
    gone = copy_warning("f", 7, lambda a: None)
    ok = (copy_warning("", 7, lambda a: None) is None and same is None
          and other is not None and other.startswith("WARN pr-ci-status.sh: this copy differs")
          and "git show origin/main:scripts/pr-ci-status.sh | bash -s 7" in other
          and gone is not None and gone.startswith("WARN"))
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} the copy WARN: none piped or for main's blob, one for another blob or no origin/main")
    total = len(CASES) + len(GLOBS) + 5
    print(f"pr-ci-status: {total - failed} of {total} cases ok")
    return failed


MAIN_COPY = "git fetch origin && git show origin/main:scripts/pr-ci-status.sh | bash -s"


def copy_warning(self_file, number, git):
    """A WARN line when this script runs from a file whose blob isn't origin/main's: the guard
    against a pull request that rewrites its own verdict is main's code (#1061). `git(args)` returns
    the output, or None when the command fails."""
    if not self_file:
        return None
    mine = git(["hash-object", self_file])
    main_blob = git(["rev-parse", "origin/main:scripts/pr-ci-status.sh"])
    if mine is None or main_blob is None:
        return f"WARN pr-ci-status.sh: can't compare this copy with origin/main's; the verdict is main's copy: `{MAIN_COPY} {number}`"
    if mine.strip() != main_blob.strip():
        return f"WARN pr-ci-status.sh: this copy differs from origin/main's; the verdict is main's copy: `{MAIN_COPY} {number}`"
    return None


def run_git(args):
    try:
        return subprocess.run(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True, encoding="utf-8").stdout
    except (OSError, subprocess.CalledProcessError):
        return None


def main():
    if ARGS == ["--self-test"]:
        return 1 if self_test() else 0
    if len(ARGS) != 1 or not ARGS[0].isdigit():
        print("usage: scripts/pr-ci-status.sh <pr number> | --self-test", file=sys.stderr)
        return 64
    warning = copy_warning(SELF_FILE, int(ARGS[0]), run_git)
    status, lines = decide(int(ARGS[0]), gh_api)
    print("\n".join(([warning] if warning else []) + lines))
    return status


sys.exit(main())
PY
