#!/usr/bin/env bash
# The prose gate of a heavy workflow (#1061, Notes/plans/2026-12-04-prose-push-reuses-full-run.md).
# It runs as the workflow's first job on a pull_request event and decides two things:
#
#   prose_only  true when this push's delta, `before...head`, touches only prose
#               (scripts/ci-prose-paths.txt, see "The list" below). The heavy jobs and
#               `full-ci` then skip, and scripts/pr-ci-status.sh reuses the previous head's full
#               run. It is true only when all of these hold:
#                 - the event is `synchronize`, with a `before`;
#                 - the pull request is from this repository;
#                 - the compare API says `ahead`, within its limits (under 300 files, and every
#                   commit listed), with no merge commit;
#                 - no path touched, either side of a rename included, is guarded (the list, this
#                   script, the reader lint, a workflow, pr-ci-status.sh), and every one is prose;
#                 - this workflow has a pull_request run on `before` that is a full run (full-ci
#                   succeeded or not finished) or itself a prose reuse (its `prose-reuse` marker
#                   job succeeded). A draft's run, whose heavy jobs skipped for the draft, is
#                   neither.
#               Anything else, an API error included, is false.
#   cancel      when prose_only is false and the pull request is from this repository, the
#               workflow's runs on the branch that are not completed, have another head, were
#               created before this run, and whose head isn't a descendant of this head are
#               cancelled. Each head has its own concurrency group, so nothing else cancels them.
#               A re-run (run_attempt > 1) cancels nothing. A cancel that fails prints a WARN line
#               and doesn't fail the gate: the older run then finishes, which costs time only.
#
# The list: a path is prose only when the list at the tip of the base branch (GITHUB_BASE_REF, the
# branch a pull_request run merges with and tests) says so, and the head's own list, where the head
# has one, says so too. The pull request's own commits don't change the base branch's list: only a
# push to that branch does, and main and exp/** aren't protected branches, so the list is as trusted
# as whoever can push there (as every check run from the base branch is). The pull request's own
# list can only narrow it: a reader it adds with its own exclude keeps that file out of the prose
# set. Reading the
# base branch's tip rather than the pull request's base commit lets a pull request opened before the
# list existed reuse runs once the list is on the base branch. A head without the list (HTTP 404)
# narrows nothing; any other error reading either list is false.
#
# The gate is the pull request's own code, so it is not the guard: pr-ci-status.sh, run from main's
# copy, decides what a reuse covers. A failed gate leaves prose_only unset, and the heavy jobs run.
#
# Environment (set by the workflow): GH_TOKEN, REPO, EVENT_ACTION, BEFORE, HEAD_SHA, BASE_SHA,
# HEAD_REPO, BRANCH, RUN_ID, RUN_ATTEMPT, GITHUB_OUTPUT; and GITHUB_BASE_REF, which Actions sets on a
# pull_request event.
# Usage: scripts/ci-prose-gate.sh --workflow .github/workflows/<file>.yml
#        scripts/ci-prose-gate.sh --self-test
set -euo pipefail
exec python3 -I - "$@" <<'PY'
import base64
import json
import os
import re
import subprocess
import sys
import urllib.parse

LIST = "scripts/ci-prose-paths.txt"
# Never prose, whatever any version of the list says. pr-ci-status.sh holds the same set; its
# self-test checks the two agree.
GUARDED = ["scripts/ci-prose-paths.txt", "scripts/ci-prose-gate.sh", "scripts/check-prose-readers.py",
           ".github/workflows/**", "scripts/pr-ci-status.sh"]
FILE_LIMIT = 300
ZEROS = "0" * 40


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
    """GitHub's `paths` reading: the last matching pattern decides; `!` negates."""
    hit = False
    for p in patterns:
        negated = p.startswith("!")
        if glob_regex(p[1:] if negated else p).match(path):
            hit = not negated
    return hit


def parse_list(text):
    return [line.strip() for line in text.splitlines() if line.strip() and not line.strip().startswith("#")]


class ApiError(Exception):
    pass


class NotFound(ApiError):
    """The API answered HTTP 404."""
    pass


def gh_api(path, method="GET"):
    args = ["gh", "api", path] + (["-X", method] if method != "GET" else [])
    try:
        out = subprocess.run(args, check=True, capture_output=True, text=True, encoding="utf-8").stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise api_error(f"gh api {method} {path}", error)
    return json.loads(out) if out.strip() else {}


def api_error(what, error):
    """NotFound when gh reports `gh: Not Found (HTTP 404)` on stderr, else ApiError."""
    stderr = (getattr(error, "stderr", None) or "").strip()
    # Only "Not Found": gh says "No commit found for the ref … (HTTP 404)" for a ref that doesn't
    # exist, and a head that can't be read must not count as a head without the list.
    kind = NotFound if "Not Found (HTTP 404)" in stderr else ApiError
    return kind(f"{what}: {stderr or error}")


def delta(api, repo, base, head):
    """(paths, None) for `base...head`, both sides of every rename or copy; (None, reason) when the
    delta can't be read whole or isn't a plain descent."""
    cmp = api(f"repos/{repo}/compare/{base}...{head}")
    if cmp.get("status") not in ("ahead", "identical"):
        return None, f"{base[:8]} is not an ancestor of {head[:8]} (compare: {cmp.get('status')})"
    files, commits = cmp.get("files") or [], cmp.get("commits") or []
    if len(files) >= FILE_LIMIT:
        return None, f"{len(files)} files: the compare API lists {FILE_LIMIT} at most"
    if len(commits) < cmp.get("total_commits", 0):
        return None, f"{len(commits)} of {cmp.get('total_commits')} commits listed: the merge check can't see them all"
    merges = [c["sha"][:8] for c in commits if len(c.get("parents") or []) > 1]
    if merges:
        return None, f"a merge commit in range: {', '.join(merges)}"
    paths = []
    for f in files:
        paths.append(f["filename"])
        if f.get("previous_filename"):
            paths.append(f["previous_filename"])
    return paths, None


def prose_list(api, repo, ref):
    blob = api(f"repos/{repo}/contents/{LIST}?ref={urllib.parse.quote(ref, safe='')}")
    if blob.get("encoding") != "base64" or not isinstance(blob.get("content"), str):
        raise ApiError(f"{LIST} at {ref[:40]}: encoding {blob.get('encoding')!r}")
    return parse_list(base64.b64decode(blob["content"]).decode("utf-8"))


def prose_lists(api, repo, base_ref, head):
    """The lists a path must be prose by: the base branch tip's, and the head's where it has one."""
    if not base_ref:
        raise ApiError("no GITHUB_BASE_REF: can't read the base branch's list")
    lists = [prose_list(api, repo, base_ref)]
    try:
        lists.append(prose_list(api, repo, head))
    except NotFound:
        pass
    return lists


def jobs_of(api, repo, run_id):
    return {j["name"]: j["conclusion"] for j in api(f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100")["jobs"]}


def reusable_run_on(api, repo, workflow, sha):
    """Whether this workflow has a pull_request run on `sha` that is a full run or a prose reuse."""
    runs = api(f"repos/{repo}/actions/runs?head_sha={sha}&event=pull_request&per_page=100")["workflow_runs"]
    for r in runs:
        if r["path"] != workflow or r["head_sha"] != sha:
            continue
        jobs = jobs_of(api, repo, r["id"])
        if "full-ci" in jobs and jobs["full-ci"] in ("success", None):
            return True
        if jobs.get("prose-reuse") == "success":
            return True
    return False


def decide(env, workflow, api):
    """(prose_only, [log lines])."""
    repo, head, before = env["REPO"], env["HEAD_SHA"], env.get("BEFORE", "")
    if env.get("HEAD_REPO") != repo:
        return False, [f"a fork's pull request ({env.get('HEAD_REPO')}): no reuse, no cancel"]
    if env.get("EVENT_ACTION") != "synchronize" or not before or before == ZEROS:
        return False, [f"event {env.get('EVENT_ACTION')!r} with no previous head to compare"]
    try:
        paths, reason = delta(api, repo, before, head)
        if paths is None:
            return False, [reason]
        guarded = [p for p in paths if matches_any_in_order(GUARDED, p)]
        if guarded:
            return False, [f"a guarded path changed: {', '.join(guarded[:5])}"]
        lists = prose_lists(api, repo, env.get("GITHUB_BASE_REF", ""), head)
        code = [p for p in paths if not all(matches_any_in_order(patterns, p) for patterns in lists)]
        if code or not paths:
            return False, [f"not prose: {', '.join(code[:5]) or '(no files)'}"]
        if not reusable_run_on(api, repo, workflow, before):
            return False, [f"{workflow} has no full or reused run on {before[:8]}: nothing to reuse"]
    except (ApiError, KeyError, ValueError) as error:
        return False, [f"can't read the delta: {error}"]
    return True, [f"prose only since {before[:8]}: {', '.join(paths[:10])}"]


def cancel_older(env, workflow, api):
    """The runs cancelled, as [(id, head)]."""
    repo, head = env["REPO"], env["HEAD_SHA"]
    if env.get("HEAD_REPO") != repo or int(env.get("RUN_ATTEMPT") or "1") > 1:
        return []
    mine = api(f"repos/{repo}/actions/runs/{env['RUN_ID']}")["created_at"]
    branch = urllib.parse.quote(env["BRANCH"], safe="")
    runs = api(f"repos/{repo}/actions/runs?branch={branch}&event=pull_request&per_page=100")["workflow_runs"]
    out = []
    for r in runs:
        if (r["path"] != workflow or r["status"] == "completed" or r["head_sha"] == head
                or r["created_at"] >= mine or (r.get("head_repository") or {}).get("full_name") != repo):
            continue
        # A descendant of this head is a newer push whose run was created first: keep it.
        if api(f"repos/{repo}/compare/{head}...{r['head_sha']}").get("status") in ("ahead", "identical"):
            continue
        try:
            api(f"repos/{repo}/actions/runs/{r['id']}/cancel", "POST")
        except ApiError as error:
            # It may have completed meanwhile (409); either way the run only finishes.
            print(f"prose-gate: WARN can't cancel run {r['id']} (head {r['head_sha'][:8]}): {error}")
            continue
        out.append((r["id"], r["head_sha"]))
    return out


def run(workflow, env, api, output):
    prose, lines = decide(env, workflow, api)
    for line in lines:
        print(f"prose-gate: {line}")
    print(f"prose_only={'true' if prose else 'false'}")
    if output:
        with open(output, "a", encoding="utf-8") as f:
            f.write(f"prose_only={'true' if prose else 'false'}\n")
    if not prose:
        try:
            for run_id, sha in cancel_older(env, workflow, api):
                print(f"prose-gate: cancelled run {run_id} (head {sha[:8]})")
        except (ApiError, KeyError, ValueError) as error:
            print(f"prose-gate: WARN can't list the older runs to cancel: {error}")
    return 0


# --- self-test --------------------------------------------------------------------------------

W = ".github/workflows/heavy.yml"
R = "o/r"
A, B, C, D = "a" * 40, "b" * 40, "c" * 40, "d" * 40
LIST_TEXT = "# c\nNotes/**\ndocs/**\n**/*.md\n!**/*.docc/**\n!docs/turns/README*.md\n"


def fake(compare=None, runs_on=None, jobs=None, branch_runs=None, created="T5", list_text=LIST_TEXT, fail=(),
         head_list=None):
    """An `api` over recorded answers. compare: {(base, head): response}."""
    calls = []
    jobs = jobs or {}

    def api(path, method="GET"):
        calls.append((method, path))
        if any(f in path for f in fail):
            raise ApiError(f"fake failure: {path}")
        m = re.match(rf"repos/{R}/compare/(\w+)\.\.\.(\w+)$", path)
        if m:
            return (compare or {}).get((m.group(1), m.group(2)), {"status": "diverged"})
        if path.startswith(f"repos/{R}/contents/{LIST}?ref="):
            ref = path.split("?ref=", 1)[1]
            text = {"main": list_text, B: head_list}.get(ref)
            if text is None:
                raise NotFound(f"404 {ref}")
            return {"encoding": "base64", "content": base64.b64encode(text.encode()).decode()}
        m = re.match(rf"repos/{R}/actions/runs\?head_sha=(\w+)&", path)
        if m:
            return {"workflow_runs": (runs_on or {}).get(m.group(1), [])}
        if path.startswith(f"repos/{R}/actions/runs?branch="):
            return {"workflow_runs": branch_runs or []}
        m = re.match(rf"repos/{R}/actions/runs/(\d+)/jobs", path)
        if m:
            return {"jobs": [{"name": n, "conclusion": c} for n, c in jobs.get(int(m.group(1)), {}).items()]}
        m = re.match(rf"repos/{R}/actions/runs/(\d+)/cancel$", path)
        if m:
            return {}
        m = re.match(rf"repos/{R}/actions/runs/(\d+)$", path)
        if m:
            return {"created_at": created}
        raise ApiError(f"unexpected {path}")
    api.calls = calls
    return api


def cmp(files, commits=1, total=None, status="ahead", merge=False):
    return {"status": status, "total_commits": commits if total is None else total,
            "commits": [{"sha": "e" * 40, "parents": [{}, {}] if merge and i == 0 else [{}]} for i in range(commits)],
            "files": [f if isinstance(f, dict) else {"filename": f, "status": "modified"} for f in files]}


FULL_ON_A = {A: [{"id": 1, "path": W, "head_sha": A}]}
FULL_JOBS = {1: {"prose-gate": "success", "full-ci": "success", "build": "success"}}


def env(**kw):
    e = {"REPO": R, "HEAD_REPO": R, "EVENT_ACTION": "synchronize", "BEFORE": A, "HEAD_SHA": B,
         "BASE_SHA": D, "GITHUB_BASE_REF": "main", "BRANCH": "x", "RUN_ID": "9", "RUN_ATTEMPT": "1"}
    e.update(kw)
    return e


def self_test():
    ok = True

    def check(name, got, want):
        nonlocal ok
        if got == want:
            print(f"ok   self-test: {name}")
        else:
            print(f"FAIL self-test: {name}: got {got!r}, wanted {want!r}")
            ok = False

    def prose(name, want, e=None, **kw):
        check(name, decide(e or env(), W, fake(**kw))[0], want)

    # ci-prose: fixtures begin
    prose("prose only", True, compare={(A, B): cmp(["Notes/plans/p.md", "docs/x.md", "README.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("one code file", False, compare={(A, B): cmp(["Notes/p.md", "Sources/A/x.swift"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("a .docc file", False, compare={(A, B): cmp(["Sources/S/S.docc/Core.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("docs/turns/README.md", False, compare={(A, B): cmp(["docs/turns/README.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("a rename from code into prose", False, runs_on=FULL_ON_A, jobs=FULL_JOBS,
          compare={(A, B): cmp([{"filename": "Notes/Code.md", "previous_filename": "Sources/A/Code.swift", "status": "renamed"}])})
    prose("a guarded rename (a workflow moved to Notes/)", False, runs_on=FULL_ON_A, jobs=FULL_JOBS,
          compare={(A, B): cmp([{"filename": "Notes/x.md", "previous_filename": ".github/workflows/heavy.yml", "status": "renamed"}])})
    prose("the prose list itself", False, compare={(A, B): cmp(["scripts/ci-prose-paths.txt"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("a list at the base that widens to Sources doesn't matter for guarded paths", False,
          compare={(A, B): cmp(["scripts/pr-ci-status.sh"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS, list_text="**\n")
    prose("a merge in range", False, compare={(A, B): cmp(["Notes/p.md"], commits=2, merge=True)}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("before isn't an ancestor (force push)", False, compare={(A, B): cmp(["Notes/p.md"], status="diverged")}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("exactly 300 files", False, compare={(A, B): cmp([f"Notes/{i}.md" for i in range(300)])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("299 files", True, compare={(A, B): cmp([f"Notes/{i}.md" for i in range(299)])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("250 commits of 251", False, compare={(A, B): cmp(["Notes/p.md"], commits=250, total=251)}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("250 commits of 250", True, compare={(A, B): cmp(["Notes/p.md"], commits=250)}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("an API error", False, compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS, fail=("compare",))
    prose("no list on the base branch", False, compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS, list_text=None)
    prose("no GITHUB_BASE_REF", False, env(GITHUB_BASE_REF=""), compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("a head without the list (based before it) narrows nothing", True, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs=FULL_JOBS, head_list=None)
    prose("the head's own exclude narrows the base branch's list", False, compare={(A, B): cmp(["Notes/read-by-a-test.md"])},
          runs_on=FULL_ON_A, jobs=FULL_JOBS, head_list=LIST_TEXT + "!Notes/read-by-a-test.md\n")
    prose("the head's list can't widen it", False, compare={(A, B): cmp(["Sources/A/x.swift"])},
          runs_on=FULL_ON_A, jobs=FULL_JOBS, head_list="**\n")
    prose("an error reading the head's list (not a 404) is false", False, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs=FULL_JOBS, fail=(f"ref={B}",))
    api = fake(compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    decide(env(BASE_SHA="f" * 40), W, api)
    check("the list is read at the base branch's tip and the head, never the base commit",
          sorted(p.split("?ref=")[1] for _, p in api.calls if "/contents/" in p), sorted(["main", B]))
    prose("no before (opened)", False, env(EVENT_ACTION="opened", BEFORE=""))
    prose("ready_for_review", False, env(EVENT_ACTION="ready_for_review"))
    prose("a ci:full label", False, env(EVENT_ACTION="labeled"))
    prose("a fork", False, env(HEAD_REPO="fork/r"), compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS)
    prose("no run of this workflow on before (newly triggered)", False, compare={(A, B): cmp(["Notes/p.md"])}, runs_on={}, jobs={})
    prose("a run on before whose full CI skipped (draft)", False, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs={1: {"prose-gate": "skipped", "full-ci": "skipped"}})
    prose("a reused run on before (a chain of prose pushes)", True, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs={1: {"prose-gate": "success", "full-ci": "skipped", "prose-reuse": "success"}})
    prose("a draft's run on before (gate success, heavy jobs and the marker skipped) isn't a reuse", False,
          compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs={1: {"prose-gate": "success", "full-ci": "skipped", "prose-reuse": "skipped"}})
    prose("a full run on before still running", True, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on=FULL_ON_A, jobs={1: {"prose-gate": "success", "full-ci": None}})
    prose("another workflow's run on before doesn't count", False, compare={(A, B): cmp(["Notes/p.md"])},
          runs_on={A: [{"id": 1, "path": ".github/workflows/other.yml", "head_sha": A}]}, jobs=FULL_JOBS)

    def cancelled(name, want, e=None, **kw):
        api = fake(**kw)
        check(name, [i for i, _ in cancel_older(e or env(), W, api)], want)
        posted = [p for m, p in api.calls if m == "POST"]
        check(name + " (POSTs)", posted, [f"repos/{R}/actions/runs/{i}/cancel" for i in want])

    def brun(i, sha, created, status="in_progress", path=W, repo=R):
        return {"id": i, "head_sha": sha, "created_at": created, "status": status, "path": path,
                "head_repository": {"full_name": repo}}

    cancelled("an older head's run is cancelled", [1], branch_runs=[brun(1, A, "T1")], compare={(B, A): {"status": "behind"}})
    cancelled("a newer run is kept, even a force-pushed head's", [], branch_runs=[brun(2, C, "T7")], compare={(B, C): {"status": "diverged"}})
    cancelled("a descendant's run created first is kept", [], branch_runs=[brun(2, C, "T3")], compare={(B, C): {"status": "ahead"}})
    cancelled("a completed run is left alone", [], branch_runs=[brun(1, A, "T1", status="completed")])
    cancelled("this head's own runs are left alone", [], branch_runs=[brun(1, B, "T1")])
    cancelled("another workflow's runs are left alone", [], branch_runs=[brun(1, A, "T1", path=".github/workflows/x.yml")])
    cancelled("a re-run cancels nothing", [], env(RUN_ATTEMPT="2"), branch_runs=[brun(1, A, "T1")], compare={(B, A): {"status": "behind"}})
    cancelled("a fork cancels nothing", [], env(HEAD_REPO="fork/r"), branch_runs=[brun(1, A, "T1")], compare={(B, A): {"status": "behind"}})
    cancelled("a force-pushed older head is cancelled", [1], branch_runs=[brun(1, A, "T1")], compare={(B, A): {"status": "diverged"}})
    api = fake(branch_runs=[brun(1, A, "T1"), brun(2, C, "T2")], compare={(B, A): {"status": "behind"}, (B, C): {"status": "behind"}},
               fail=("runs/1/cancel",))
    import contextlib
    import io
    with contextlib.redirect_stdout(io.StringIO()):
        got = [i for i, _ in cancel_older(env(), W, api)]
    check("a failed cancel goes on to the next run", got, [2])

    # run(): a prose-only push writes the output and cancels nothing.
    api = fake(compare={(A, B): cmp(["Notes/p.md"])}, runs_on=FULL_ON_A, jobs=FULL_JOBS, branch_runs=[brun(1, A, "T1")])
    # ci-prose: fixtures end
    run(W, env(), api, None)
    check("a prose-only push cancels nothing", [p for m, p in api.calls if m == "POST"], [])

    # A cancel that fails is a WARN: the gate still succeeds and writes its output.
    import contextlib
    import io
    import tempfile
    for name, fail in (("a failed cancel", ("/cancel",)), ("a failed run listing", ("runs?branch=",))):
        api = fake(compare={(B, A): {"status": "behind"}}, branch_runs=[brun(1, A, "T1")], fail=fail)
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as shown:
            output = os.path.join(tmp, "out")
            code = run(W, env(EVENT_ACTION="opened", BEFORE=""), api, output)
            written = open(output, encoding="utf-8").read()
        check(f"{name} is a WARN, not a red gate", (code, written, "prose-gate: WARN can't" in shown.getvalue()),
              (0, "prose_only=false\n", True))

    # gh's HTTP 404 is NotFound; any other failure is a plain ApiError.
    e404 = api_error("x", subprocess.CalledProcessError(1, ["gh"], stderr="gh: Not Found (HTTP 404)\n"))
    e500 = api_error("x", subprocess.CalledProcessError(1, ["gh"], stderr="gh: Server Error (HTTP 502)\n"))
    e403 = api_error("x", subprocess.CalledProcessError(1, ["gh"], stderr="gh: Forbidden (HTTP 403)\n"))
    eref = api_error("x", subprocess.CalledProcessError(1, ["gh"], stderr="gh: No commit found for the ref x (HTTP 404)\n"))
    check("gh's Not Found 404 is NotFound; a 502, a 403, a missing ref's 404 or an OSError isn't",
          tuple(type(e).__name__ for e in (e404, e500, e403, eref, api_error("x", OSError("no gh")))),
          ("NotFound", "ApiError", "ApiError", "ApiError", "ApiError"))

    # The branch goes into the query URL-encoded.
    api = fake(branch_runs=[])
    cancel_older(env(BRANCH="feat/a+b#1"), W, api)
    check("the branch is URL-encoded", [p for _, p in api.calls if "branch=" in p],
          [f"repos/{R}/actions/runs?branch=feat%2Fa%2Bb%231&event=pull_request&per_page=100"])
    return ok


def main(argv):
    if argv[:1] == ["--self-test"]:
        return 0 if self_test() else 1
    if len(argv) != 2 or argv[0] != "--workflow":
        print("usage: scripts/ci-prose-gate.sh --workflow .github/workflows/<file>.yml | --self-test", file=sys.stderr)
        return 64
    return run(argv[1], os.environ, gh_api, os.environ.get("GITHUB_OUTPUT"))


sys.exit(main(sys.argv[1:]))
PY
