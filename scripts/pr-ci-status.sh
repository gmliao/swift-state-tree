#!/usr/bin/env bash
# The merge verdict for a pull request: whether its full CI ran on its head and passed.
#
# A draft runs only the cheap checks; every heavy job shows "skipped", which `gh pr checks`
# reports as passing. So the verdict is this script's exit status, not `gh pr checks`:
#   0  the pull request is ready, every heavy workflow that its files trigger ran its full CI on
#      the head and passed, and no other run on the head failed;
#   1  the pull request is a draft or conflicts with its base (GitHub starts no pull_request
#      run while it conflicts, even when a local `git merge-tree` merges cleanly; `mergeable`
#      null, GitHub still computing it, isn't read as a conflict: the runs decide), a run on the head failed, was cancelled or timed out, or a
#      heavy workflow its files trigger has no full run on the head (the files are listed);
#   3  a run that decides the verdict is still queued or running;
#   2  the GitHub API couldn't be read; 64 usage.
#
# A heavy workflow is one with a `full-ci` job: that job has the heavy jobs' `if` (ready, or
# labelled ci:full) and does nothing else, so a run whose `full-ci` succeeded is a full run. Per
# heavy workflow the verdict run is the newest pull_request run for the head, listing this pull
# request, whose `full-ci` didn't skip: a later run that skipped it (a label other than ci:full)
# is never the verdict. Per other workflow it is the newest such run. "Its files trigger" reads
# the workflow's pull_request `branches`, `paths` and `paths-ignore` with GitHub's glob rules
# (`*` stops at `/`, `**` doesn't, `!` negates in `paths`); over 300 changed files every
# workflow counts as triggered, as GitHub runs them all.
#
# Limits: a run re-run on the same head counts as its latest attempt.
#
# Usage: scripts/pr-ci-status.sh <pr number>
#        scripts/pr-ci-status.sh --self-test
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 -I - "$root" "$@" <<'PY'
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(sys.argv[1])
ARGS = sys.argv[2:]
FAILED = {"failure", "cancelled", "timed_out", "startup_failure", "action_required", "stale"}


class ApiError(Exception):
    pass


def gh_api(path):
    """The parsed JSON of `gh api <path>`, all pages of a list merged."""
    try:
        out = subprocess.run(["gh", "api", "--paginate", "--slurp", path], check=True,
                             capture_output=True, text=True, encoding="utf-8").stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise ApiError(f"gh api {path}: {error}")
    pages = json.loads(out)
    if len(pages) == 1:
        return pages[0]
    if all(isinstance(p, list) for p in pages):
        return [x for p in pages for x in p]
    merged = dict(pages[0])
    for key, value in pages[0].items():
        if isinstance(value, list):
            merged[key] = [x for p in pages for x in p[key]]
    return merged


# --- workflow files: the pull_request filters and whether there is a full-ci job -------------

def unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "'\"":
        return text[1:-1]
    return text


def pull_request_filters(text):
    """{'trigger': bool, 'branches': [...], 'paths': [...] or None, 'paths-ignore': [...] or None}
    from a workflow's `on:` block. A narrow reader for this repository's layout: `on:` at column
    0, the events at two spaces, their keys at four, list items at six (or a `[ ... ]` list)."""
    result = {"trigger": False, "branches": None, "paths": None, "paths-ignore": None}
    lines = text.splitlines()
    in_on, in_pr, key = False, False, None
    for line in lines:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            in_on = line.startswith("on:")
            in_pr = False
            if in_on and line.strip() != "on:":
                inline = line.split(":", 1)[1]
                result["trigger"] = re.search(r"\bpull_request\b(?!_)", inline) is not None
            continue
        if not in_on:
            continue
        if indent == 2:
            in_pr = line.strip().rstrip(":") == "pull_request" or line.strip().startswith("pull_request:")
            result["trigger"] = result["trigger"] or in_pr
            key = None
            continue
        if not in_pr:
            continue
        if indent == 4:
            name, _, rest = line.strip().partition(":")
            key = name if name in ("branches", "paths", "paths-ignore") else None
            if key:
                result[key] = []
                rest = rest.strip()
                if rest.startswith("["):
                    result[key] = [unquote(x) for x in rest.strip("[]").split(",") if x.strip()]
                    key = None
            continue
        if key and indent >= 6 and line.strip().startswith("- "):
            result[key].append(unquote(line.strip()[2:]))
    return result


def has_full_ci(text):
    return re.search(r"(?m)^  full-ci:\s*$", text) is not None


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
        return True
    if filters["paths"] is not None:
        return any(matches_any_in_order(filters["paths"], f) for f in files)
    if filters["paths-ignore"] is not None:
        return any(not matches_any_in_order(filters["paths-ignore"], f) for f in files)
    return True


# --- the verdict ------------------------------------------------------------------------------

def verdict(number, api, workflows):
    """(exit status, [lines]). `api(path)` reads the GitHub API; `workflows` maps a workflow's
    path to its text."""
    pr = api(f"repos/{{owner}}/{{repo}}/pulls/{number}")
    lines = []
    if pr["draft"]:
        return 1, [f"#{number} is a draft: its heavy jobs skipped. `gh pr ready {number}` after Review's GO runs the full CI."]
    if pr.get("mergeable") is False or pr.get("mergeable_state") == "dirty":
        return 1, [f"#{number} conflicts with {pr['base']['ref']}: no CI runs while the PR conflicts: merge {pr['base']['ref']}."]
    head, base = pr["head"]["sha"], pr["base"]["ref"]
    files = [f["filename"] for f in api(f"repos/{{owner}}/{{repo}}/pulls/{number}/files?per_page=100")]
    runs = api(f"repos/{{owner}}/{{repo}}/actions/runs?head_sha={head}&event=pull_request&per_page=100")["workflow_runs"]
    # A run lists its pull requests only while they are open in this repository; a run with an
    # empty list (a fork's, or after the merge) counts when it ran on the pull request's branch.
    branch = pr["head"]["ref"]
    runs = [r for r in runs if r["head_sha"] == head and (
        any(p["number"] == number for p in r["pull_requests"])
        or not r["pull_requests"] and r.get("head_branch") == branch)]
    runs.sort(key=lambda r: (r["created_at"], r["id"]), reverse=True)
    status = 0

    def worse(code):
        nonlocal status
        status = 1 if 1 in (status, code) else max(status, code)

    for path in sorted(workflows):
        text = workflows[path]
        mine = [r for r in runs if r["path"] == path]
        heavy = has_full_ci(text)
        chosen, full_ci = None, None
        for r in mine:
            if not heavy:
                chosen = r
                break
            jobs = api(f"repos/{{owner}}/{{repo}}/actions/runs/{r['id']}/jobs?per_page=100")["jobs"]
            marker = [j for j in jobs if j["name"] == "full-ci"]
            if marker and marker[0]["conclusion"] != "skipped":
                chosen, full_ci = r, marker[0]
                break
        if chosen is None:
            if heavy and triggered(pull_request_filters(text), base, files, pr.get("changed_files", len(files))):
                shown = ", ".join(files[:10]) + (f" (+{len(files) - 10} more)" if len(files) > 10 else "")
                lines.append(f"FAIL {path}: no full run on {head[:8]}, and these files trigger it: {shown}")
                worse(1)
            continue
        name = f"{path} run {chosen['id']}"
        if chosen["status"] != "completed":
            lines.append(f"WAIT {name}: {chosen['status']}")
            worse(3)
        elif chosen["conclusion"] in FAILED:
            lines.append(f"FAIL {name}: {chosen['conclusion']}")
            worse(1)
        elif heavy and full_ci["conclusion"] != "success":
            lines.append(f"FAIL {name}: full-ci {full_ci['conclusion']}")
            worse(1)
        else:
            lines.append(f"ok   {name}: {chosen['conclusion']}")
    lines.append(f"pr-ci-status: #{number} @ {head[:8]}: " + {0: "passed", 1: "not passed", 3: "still running"}[status])
    return status, lines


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
HEAD = "5e9228c13383eb2c1bd2cc16495cbf23d28fec21"


def run(i, path, t, status="completed", conclusion="success", prs=(7,), head=HEAD, branch="topic"):
    # The fields read, in the shape `gh api .../actions/runs` returns them (recorded 2026-12-03).
    return {"id": i, "path": path, "event": "pull_request", "head_sha": head, "created_at": t,
            "status": status, "conclusion": None if status != "completed" else conclusion,
            "run_attempt": 1, "head_branch": branch, "pull_requests": [{"number": n} for n in prs]}


def jobs(full_ci, build=None):
    # `gh api .../actions/runs/<id>/jobs`: name, status, conclusion per job.
    return {"total_count": 2, "jobs": [
        {"name": "full-ci", "status": "completed", "conclusion": full_ci},
        {"name": "build", "status": "completed", "conclusion": build or full_ci}]}


def fixture(draft=False, files=("Sources/A.swift",), runs=(), job_map=None, changed=None, mergeable=True):
    api = {
        "repos/{owner}/{repo}/pulls/7": {"number": 7, "draft": draft, "head": {"sha": HEAD, "ref": "topic"},
                                         "base": {"ref": "main"}, "mergeable": mergeable,
                                         "mergeable_state": "dirty" if mergeable is False else "clean",
                                         "changed_files": len(files) if changed is None else changed},
        "repos/{owner}/{repo}/pulls/7/files?per_page=100": [{"filename": f} for f in files],
        f"repos/{{owner}}/{{repo}}/actions/runs?head_sha={HEAD}&event=pull_request&per_page=100":
            {"total_count": len(runs), "workflow_runs": list(runs)},
    }
    for i, j in (job_map or {}).items():
        api[f"repos/{{owner}}/{{repo}}/actions/runs/{i}/jobs?per_page=100"] = j
    return api


H, C = ".github/workflows/heavy.yml", ".github/workflows/cheap.yml"
CASES = [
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
    ("a docs-only change needs no heavy run", 0, fixture(files=("docs/a.md", "README.md"))),
    ("over 300 changed files, a docs-only list still needs the heavy run", 1,
     fixture(files=("docs/a.md",), changed=301)),
    ("a cheap workflow's failure on the head fails", 1,
     fixture(files=("Notes/plans/p.md",), runs=[run(4, C, "T4", conclusion="failure")])),
    ("a cheap workflow's newest run decides", 0,
     fixture(files=("Notes/plans/p.md",), runs=[run(5, C, "T5"), run(4, C, "T4", conclusion="failure")])),
    ("a run with no pull_requests on the pull request's branch counts", 0,
     fixture(runs=[run(2, H, "T2", prs=())], job_map={2: jobs("success")})),
    ("a run with no pull_requests on another branch isn't read", 1,
     fixture(runs=[run(2, H, "T2", prs=(), branch="other")], job_map={2: jobs("success")})),
    ("a run for another pull request or head isn't read", 1,
     fixture(runs=[run(1, H, "T1", prs=(8,)), run(2, H, "T2", head="0" * 40)],
             job_map={1: jobs("success"), 2: jobs("success")})),
]

GLOBS = [  # (patterns, path, matched)
    (["*.md"], "README.md", True), (["*.md"], "docs/a.md", False), (["docs/**"], "docs/x/y.md", True),
    (["scripts/nightly-*.sh"], "scripts/nightly-a.sh", True), (["scripts/nightly-*.sh"], "scripts/x/nightly-a.sh", False),
    (["Notes/plans/**", "!Notes/plans/README.md"], "Notes/plans/README.md", False),
    (["**/Package.resolved"], "Package.resolved", True), (["**/Package.resolved"], "Examples/D/Package.resolved", True),
    (["exp/**"], "exp/a/b", True), (["main"], "mainline", False),
]


def self_test():
    failed = 0
    for name, want, api in CASES:
        got, lines = verdict(7, lambda p, a=api: a[p], WORKFLOWS)
        ok = got == want
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f": got {got}, want {want}; " + " | ".join(lines)))
    for patterns, path, want in GLOBS:
        ok = matches_any_in_order(patterns, path) == want
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} glob {patterns} {'matches' if want else 'skips'} {path}")
    filters = pull_request_filters(HEAVY)
    ok = filters == {"trigger": True, "branches": ["main"], "paths": None, "paths-ignore": ["*.md", "docs/**", "Notes/**"]}
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} the filter reader reads a workflow's pull_request block" + ("" if ok else f": {filters}"))
    for path, text in repo_workflows().items():
        f = pull_request_filters(text)
        if f["trigger"] and f["paths"] is not None and f["paths-ignore"] is not None:
            print(f"FAIL {path}: both paths and paths-ignore")
            failed += 1
    total = len(CASES) + len(GLOBS) + 1
    print(f"pr-ci-status: {total - failed} of {total} cases ok")
    return failed


def main():
    if ARGS == ["--self-test"]:
        return 1 if self_test() else 0
    if len(ARGS) != 1 or not ARGS[0].isdigit():
        print("usage: scripts/pr-ci-status.sh <pr number> | --self-test", file=sys.stderr)
        return 64
    try:
        status, lines = verdict(int(ARGS[0]), gh_api, repo_workflows())
    except (ApiError, KeyError, ValueError) as error:
        print(f"pr-ci-status: couldn't read the pull request's runs: {error}", file=sys.stderr)
        return 2
    print("\n".join(lines))
    return status


sys.exit(main())
PY
