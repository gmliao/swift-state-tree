#!/usr/bin/env bash
# Each plan revision records its probes (AGENTS.md, Documentation): a plan under Notes/plans/
# changed since the base must add a Probes entry in that change, and a new plan must have a
# Probes section. A new plan also needs a `## Pull requests` section, or the line
# `Pull requests: none \u2014 <reason>` (a hyphen or a colon may stand in for the dash); a changed
# plan isn't checked for it.
# A plan that is new against the target branch (origin/main), also under `--since`, needs a
# `Status:` line above its first `## ` heading whose value is done, partial, superseded or open:
# new plans have no row in Notes/plans/README.md, so that line is their status (#1772). The line
# is read as scripts/plans-index.py reads it.
# A changed plan needs no Probes entry when that `Status:` line is all that changed and its new
# value starts with one of the four words; a line added to a plan that had none counts too.
#
# A plan is a Markdown file directly in Notes/plans/, except README.md (the index) and the
# `.zh-TW.md` companions; specs/ and other subfolders aren't plans. The change is the working tree
# against the merge base of the base and HEAD (untracked plans are new plans), so a check before
# a commit sees the same files as one after it.
#
# - A changed plan passes when one of its added lines is a Probes entry: a non-blank line inside a
#   Probes section, or a line starting `Probes:` with text after the colon (a list marker and bold
#   are allowed: `- **Probes:** none, a typo`), or a bold lead-in whose span starts with the word
#   Probes and a space, comma, parenthesis or period, with text after it (`- **Probes (run 2,
#   macOS).**`, `**Probes.** None: a rename`; not `**Reprobes**` or `**No Probes**`).
# - A new plan passes when it has a Probes section.
# - What the Probes entries say is checked for structure, never for content (#1137): the entries of
#   a new plan, or the added entries of a changed plan, either name probe files or carry the line
#   `Probes: none \u2014 <reason>` (a hyphen or a colon may stand in for the dash).
#     - Each `Notes/plans/probes/...` path an entry names must exist (a path from the repository
#       root; naming a directory next to its files is fine).
#     - A probe is a pair: a named `P1-<slug>.swift` (or `.md`) needs its sibling `.out`, and a
#       named `.out` needs its source. Output kept in any other file doesn't count.
#     - Each `.out` starts with `# commit <40-hex sha> \u00b7 <text>` (the commit the probe ran at and
#       the toolchain's first version line) and has at least one non-blank line after it. The sha
#       must be reachable from HEAD or from a remote-tracking branch, so a commit an amend or a
#       rebase left behind fails here as it does in CI.
#     - `Notes/plans/probes/_example/` shows the form and is no plan's evidence.
#     - Entries that defer the probe by phrase (`red tests in the PR`, `will probe later`, `the probe
#       is deferred`) are not probes: they fail, as does a `none` whose reason defers, and the
#       failure prints the phrase it matched. A phrase is tied to the probe, so a status line that
#       says a design step is `deferred to #612` passes. Deferred acceptance tests belong in the
#       plan's test section. A `Probes: none` with no reason is told it needs one.
#   Plans merged before #1137 keep their inline probes; the rule applies to the entries a revision adds.
# - A change to probe files alone checks the plans that name them (#1137 part 2): when a file under
#   `Notes/plans/probes/<dir>/` is added, edited or deleted, every plan with a line naming a path in
#   that directory has those lines checked as above (each named path exists, pairs, headers), so a
#   probe-only push can't delete or break a merged plan's evidence. Only those lines are checked:
#   a plan from before #1137 keeps its inline probes. A plan the change also edits is checked this
#   way too, so a revision whose own entry passes can't drop a probe it named. A changed file no plan
#   names passes: it is no plan's evidence yet, and the revision that names it is checked then. Per
#   push (`--since`), only the probe files the push changed itself count, as for plans.
#   A line names a directory's file only when the file sits directly in it (or names the directory):
#   a change directly in probes/, where the legacy probes from before #1137 live, checks only the
#   plans that name a file there, and such a plan's lines must then pass the same checks (its
#   legacy `.swift` needs an `.out`). A nested probes/<dir>/<sub>/ isn't matched by a plan naming
#   probes/<dir>/ alone; none exists.
# - A Probes section starts at a heading of level 2 to 6 whose text is `Probes`, after an optional
#   section number (`## Probes`, `## 7. Probes`, `### 13.5 Probes`), and ends at the next heading
#   of the same or a higher level. Lines inside fenced code blocks are never headings, so a
#   `# comment` in a probe's quoted output doesn't end the section. Setext headings (a line
#   underlined with `===` or `---`) aren't read as headings; no plan uses them.
#
# Two ways to pick what "changed" means:
# - `[base]` (default origin/main): everything since the merge base of base and HEAD. This is what
#   scripts/pre-push-checks.sh runs; a branch whose earlier revision added a Probes line passes it
#   even if a later one is prose only.
# - `--since <before> [<target>]`: only what changed since `before`, the branch's previous head,
#   so each push needs its own Probes entry. This is the gate, run by CI's Plan index workflow on
#   every push and every pull request update. When `before` can't be used (empty for an opened
#   or reopened pull request, all zeros for a new branch, not in the clone after a force push, or
#   rewritten so HEAD no longer descends from it), it falls back to the merge base of `target`
#   and HEAD; with no target, a new branch has nothing to compare. Only the plans the push
#   changed itself are checked: its commits that aren't reachable from `target`, where a merge
#   counts only the files its resolution changed (`--remerge-diff`). So merging the target branch
#   in, which brings its plan revisions along, needs no Probes entry of its own, while a merge
#   whose conflict resolution edits a plan does, and so does a plan revision a merged stacked
#   branch brings (it isn't on the target). With no target (a push event), the target's commits
#   can't be told apart, so only the pushed branch's own line is walked (`--first-parent`); there
#   a stacked branch's plan revision brought by a merge isn't checked.
#
# Usage: scripts/check-plan-probes.sh [--self-test] [base] | --since <before> [<target>]
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
import importlib.util
import pathlib
import posixpath
import re
import subprocess
import sys
import tempfile
import time

PLANS = "Notes/plans/"
# own_status: the one reading of a plan's Status line, shared with the list.
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("plans_index", pathlib.Path("scripts/plans-index.py").resolve())
plans_index = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(plans_index)
HEADING = re.compile(r"^ {0,3}(#{1,6})(?:\s+(.*?))?\s*#*\s*$")
PROBES_HEADING = re.compile(r"(?:\d+(?:\.\d+)*\.?\s+)?Probes", re.IGNORECASE)
PROBES_LINE = re.compile(r"^\s*(?:[-*+]\s+)?(?:\*\*|__)?Probes(?::(?:\*\*|__)?|(?:\*\*|__):)\s*\S")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")
# A bold lead-in without the colon: the word Probes first in the bold span, then a space, a
# comma, a parenthesis or a period (`**Probes (run ...).**`, `**Probes, Review r8.**`,
# `**Probes.** None: ...`), with text after the word, inside the span or after it. The span may
# close on a later line: a wrapped lead-in (#1004's) opens on its first line only.
PROBES_BOLD = re.compile(r"^\s*(?:[-*+]\s+)?(\*\*|__)Probes[ ,(.](?P<rest>.*)$")
# #1137: a probe is a file next to the plan. A path an entry names, the header an `.out` starts
# with (the dot is U+00B7), and the explicit "no probe" line (a dash is U+2014 or U+2013).
PROBE_PATH = re.compile(r"Notes/plans/probes/[A-Za-z0-9_.@+/-]+")
OUT_HEADER = re.compile("# commit ([0-9a-f]{40}) \u00b7 \\S")
NONE_LINE = re.compile("^\\s*(?:[-*+]\\s+)?(?:\\*\\*|__)?Probes(?::(?:\\*\\*|__)?|(?:\\*\\*|__):)\\s*none\\s*(?:\u2014|\u2013|-|:)\\s*(?P<reason>\\S.*)$", re.IGNORECASE)
# Deferral phrases, tied to the probe itself: a status update about design work may say a step is
# `deferred to #612` or `tbd`, and that isn't a deferred probe. "The probe comes in a later PR" isn't
# matched either, by design: whether that settles the point is Review's call.
# A window between the probe and the deferral ends at a sentence or clause mark, and at a comma
# that starts a new clause (`, and`, `, but`): "the probes hold, and step 4 is deferred" defers
# the step, not the probe. A `, and`/`, but` that continues the probe's own clause (the next word
# is a verb of it or the deferral: "the probe is pending, and deferred") doesn't end it. The list
# of clause ends isn't complete: `, so`, `, while`, `and` without a comma and a dash don't end it.
CLAUSE = r"(?:(?!,\s*(?:and|but)\s+(?!(?:is|are|was|were|deferred|deferral|tbd)\b))[^.;:])"
DEFERRED = re.compile(r"\bwill (?:be )?probed?\b|\bprobed? later\b|\bprobes? later\b|\bto be probed\b"
                      r"|\bprobes?\b" + CLAUSE + r"{0,40}\bdeferr(?:ed|al)\b|\bprobes?\b" + CLAUSE + r"{0,20}\btbd\b|\btbd\b" + CLAUSE + r"{0,20}\bprobes?\b"
                      r"|\bred tests? in the (?:PR|pull request)\b|\bfirst commit adds? red tests?\b", re.IGNORECASE)
NONE_BARE = re.compile("^\\s*(?:[-*+]\\s+)?(?:\\*\\*|__)?Probes(?::(?:\\*\\*|__)?|(?:\\*\\*|__):)\\s*none\\s*(?:\u2014|\u2013|-|:)?\\s*$", re.IGNORECASE)
# A probe source is Swift, a Markdown note, or a Python or shell script; its output is the `.out`.
SOURCE_EXTS = (".swift", ".md", ".py", ".sh")  # ci-prose: workflow plan-index.yml
PROBE_EXTS = SOURCE_EXTS + (".out",)
PROBES_DIR = "Notes/plans/probes/"
EXAMPLE_DIR = PROBES_DIR + "_example/"
# What an inline-output entry from before #1137 should become, in every "no probe file" failure.
MIGRATION = ("an inline-output entry from before #1137 moves to the file form: put the probe at "
             "Notes/plans/probes/<plan-file-stem>/P1-<slug>.swift and its output beside it as P1-<slug>.out, under the header "
             "`# commit <sha> \u00b7 <swift --version, first line>` (paths from the repository root; see AGENTS.md, Documentation), "
             "or write `Probes: none \u2014 <reason>`")


# A new plan says how its work ships (AGENTS.md, Documentation): a `## Pull requests` section (a
# heading of level 2 to 6, after an optional section number), or the line `Pull requests: none \u2014
# <reason>` (the dash forms of the Probes `none` line). Never checked for what it says.
PR_HEADING = re.compile(r"(?:\d+(?:\.\d+)*\.?\s+)?Pull requests", re.IGNORECASE)
PR_NONE_LINE = re.compile("^\\s*(?:[-*+]\\s+)?(?:\\*\\*|__)?Pull requests(?::(?:\\*\\*|__)?|(?:\\*\\*|__):)\\s*none\\s*(?:\u2014|\u2013|-|:)\\s*\\S", re.IGNORECASE)
PR_NONE_BARE = re.compile("^\\s*(?:[-*+]\\s+)?(?:\\*\\*|__)?Pull requests(?::(?:\\*\\*|__)?|(?:\\*\\*|__):)\\s*none\\b", re.IGNORECASE)


def pull_requests_errors(path, text):
    """The failures of a new plan's Pull requests rule: none when it has the section or a `none`
    line with a reason (outside fenced code blocks)."""
    fence, bare = None, False
    for line in text.splitlines():
        m = FENCE.match(line)
        if m:
            if fence is None:
                fence = m.group(1)
            elif m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not m.group(2).strip():
                fence = None
            continue
        if fence is not None:
            continue
        h = HEADING.match(line)
        if h and 2 <= len(h.group(1)) <= 6 and h.group(2) and PR_HEADING.fullmatch(h.group(2).strip()):
            return []
        if PR_NONE_LINE.match(line):
            return []
        bare = bare or bool(PR_NONE_BARE.match(line))
    if bare:
        return [f"{path}: `Pull requests: none` needs a reason after the dash: `Pull requests: none \u2014 <reason>` "
                "(a hyphen or a colon may stand in for the dash)"]
    return [f"{path}: a new plan without a Pull requests section: add `## Pull requests` with one line per pull request "
            "(the items it carries), or the line `Pull requests: none \u2014 <reason>`"]


def status_errors(root, path):
    """The failure of a new plan's Status rule, if any."""
    if plans_index.own_status((pathlib.Path(root) / path).read_text(encoding="utf-8", errors="replace")):
        return []
    return [f"{path}: a new plan needs a `Status:` line above its first `## ` heading, with the value "
            "done, partial, superseded or open (Notes/plans/README.md)"]


def new_plan_status_errors(root, base):
    """status_errors for every plan new against base."""
    return [error for path, status in changed_plans(root, base) if status == "A" for error in status_errors(root, path)]


def probes_entry(line):
    """Whether a line is a Probes entry outside a Probes section."""
    if PROBES_LINE.match(line):
        return True
    m = PROBES_BOLD.match(line)
    return m is not None and re.search(r"[^\s().,*_]", m.group("rest")) is not None


def is_plan(path):
    name = path[len(PLANS):] if path.startswith(PLANS) else None
    return bool(name) and "/" not in name and name.endswith(".md") and name != "README.md" and not name.endswith(".zh-TW.md")  # ci-prose: workflow plan-index.yml


def probes_lines(text):
    """The line numbers (1-based) inside a Probes section, and whether the text has one."""
    inside, has_section, fence, section_level = set(), False, None, None
    for number, line in enumerate(text.splitlines(), 1):
        m = FENCE.match(line)
        if fence is not None:
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not m.group(2).strip():
                fence = None
        elif m and not (m.group(1)[0] == "`" and "`" in m.group(2)):
            fence = m.group(1)
        else:
            h = HEADING.match(line)
            if h:
                level = len(h.group(1))
                if section_level is not None and level <= section_level:
                    section_level = None
                if level >= 2 and PROBES_HEADING.fullmatch((h.group(2) or "").strip()):
                    section_level, has_section = level, True
                    continue
        if section_level is not None:
            inside.add(number)
    return inside, has_section


def git(root, *args):
    return subprocess.run(["git", *args], cwd=root, capture_output=True, text=True, check=True, encoding="utf-8").stdout


def status_only_change(before, after):
    """Whether the plan's `Status:` line is all that differs, and its new value starts with one of
    the four words (#1772): marking a plan done records no design point, so it needs no Probes
    entry. A line added to a plan that had none may bring one blank line with it."""
    old, new = before.splitlines(), after.splitlines()
    if old == new or plans_index.own_status(after) is None:
        return False
    old_at, new_at = plans_index.status_line(before)[0], plans_index.status_line(after)[0]
    if old_at is not None:
        del old[old_at]
    rest = new[:new_at] + new[new_at + 1:]
    if rest == old:
        return True
    return old_at is None and any(
        0 <= j < len(rest) and not rest[j].strip() and rest[:j] + rest[j + 1:] == old for j in (new_at - 1, new_at))


def changed_plans(root, base):
    """(path, status) for the plans changed in the working tree against base: A new, M changed."""
    out = []
    for entry in git(root, "diff", "--no-renames", "--name-status", "-z", base, "--", PLANS).split("\0"):
        out.append(entry)
    pairs = [(out[i + 1], out[i]) for i in range(0, len(out) - 1, 2) if out[i]]
    untracked = git(root, "ls-files", "-z", "--others", "--exclude-standard", "--", PLANS).split("\0")
    pairs += [(p, "A") for p in untracked if p]
    return sorted((p, s) for p, s in pairs if is_plan(p) and s in ("A", "M"))


def added_lines(root, base, path):
    numbers = set()
    for line in git(root, "diff", "--no-renames", "-U0", base, "--", path).splitlines():
        m = HUNK.match(line)
        if m:
            start, count = int(m.group(1)), int(m.group(2) or "1")
            numbers.update(range(start, start + count))
    return numbers


def pushed_paths(root, base, target=""):
    """The paths the commits in base..HEAD changed themselves, leaving out what came in from the
    target branch: with a target, every commit not reachable from it (a merged stacked branch's
    commits included); without one, only the pushed branch's own line (`--first-parent`). An
    ordinary commit counts what it changed against its parent, and a merge only what its
    resolution changed against the automatic merge of its parents (`--remerge-diff`): nothing
    for a clean merge, the edited files for a resolved conflict or an evil merge."""
    target_commit = commit_of(root, target)
    walk = [f"^{target_commit}"] if target_commit else ["--first-parent"]
    revs = git(root, "rev-list", f"{base}..HEAD", *walk).split()
    paths = set()
    for rev in revs:
        parents = git(root, "rev-list", "--parents", "-n", "1", rev).split()[1:]
        if len(parents) > 1:
            names = git(root, "show", "--remerge-diff", "--no-renames", "--format=", "--name-only", rev)
        else:
            names = git(root, "diff-tree", "--root", "--no-commit-id", "--no-renames", "--name-only", "-r", rev)
        paths.update(n for n in names.splitlines() if n)
    return paths


def entry_lines(lines, inside, numbers):
    """The Probes entries among the given line numbers: a non-blank line inside a Probes section,
    or a line that is an entry outside one."""
    return [lines[n - 1] for n in sorted(numbers)
            if n <= len(lines) and ((n in inside and lines[n - 1].strip()) or probes_entry(lines[n - 1]))]


def commit_problem(root, sha):
    """Why a commit named in an `.out` header is no good, or "": it must be in this repository and
    reachable from HEAD or from a remote-tracking branch (an amend or a rebase leaves the old
    commit in the object store, where CI's clone never has it)."""
    if subprocess.run(["git", "cat-file", "-e", sha + "^{commit}"], cwd=root, capture_output=True).returncode != 0:
        shallow = subprocess.run(["git", "rev-parse", "--is-shallow-repository"], cwd=root, capture_output=True, text=True)
        if shallow.stdout.strip() == "true":
            return (f"commit {sha} is not in this repository, which is a shallow clone: the commit may lie beyond its "
                    "depth; run `git fetch --unshallow` and check again")
        return f"commit {sha} is not in this repository"
    if subprocess.run(["git", "merge-base", "--is-ancestor", sha, "HEAD"], cwd=root, capture_output=True).returncode == 0:
        return ""
    remote = subprocess.run(["git", "for-each-ref", "--contains", sha, "--count=1", "--format=%(refname)", "refs/remotes"],
                            cwd=root, capture_output=True, text=True)
    if remote.returncode == 0 and remote.stdout.strip():
        return ""
    return (f"commit {sha} is in this clone but not reachable from HEAD or a remote branch (an amend or a rebase left it "
            "behind): rerun the probe at a commit that is pushed or in this branch")


def out_errors(root, path, check_commit=True):
    """The problems of an `.out` file: its header (the form, and with check_commit the commit) and
    its body, at least one non-blank line after the header."""
    with open(pathlib.Path(root) / path, encoding="utf-8", errors="replace") as handle:
        first = handle.readline().rstrip("\r\n")
        body = [line for line in handle if line.strip()]
    m = OUT_HEADER.match(first)
    if not m:
        return [f"{path}: the first line must be `# commit <40-hex sha> \u00b7 <swift --version first line>`, found: {first[:60]!r}"]
    errors = []
    if check_commit:
        why = commit_problem(root, m.group(1))
        if why:
            errors.append(f"{path}: {why}")
    if not body:
        errors.append(f"{path}: no output after the header line")
    return errors


def probe_set_errors(root, paths, check_commit=True):
    """The problems of the probe files an entry names. A probe is a pair: `P1-<slug>.swift` (or
    `.md`, `.py`, `.sh`) and `P1-<slug>.out`; a named source needs its `.out`, a named `.out` needs its source,
    and the example under `_example/` is no plan's evidence."""
    errors, missing, stems = [], set(), []
    for path in paths:
        stem, ext = posixpath.splitext(path)
        if ".." in path.split("/"):
            errors.append(f"{path}: a path with `..`")
        elif path.startswith(EXAMPLE_DIR):
            errors.append(f"{path}: the example shows the form and is no plan's evidence: cite a probe of this plan")
        elif ext not in PROBE_EXTS:
            errors.append(f"{path}: not a probe file: a probe is P1-<slug>.swift (or .md, .py, .sh) and its P1-<slug>.out; "
                          "output kept in another file doesn't count")
        elif not (pathlib.Path(root) / path).is_file():
            errors.append(f"{path}: no such file")
            missing.add(path)
            stems.append(stem)
        else:
            stems.append(stem)
    for stem in dict.fromkeys(stems):
        out = stem + ".out"
        sources = [stem + e for e in SOURCE_EXTS if (pathlib.Path(root) / (stem + e)).is_file()]
        for source in (source for source in sources if source.endswith(".swift")):
            with open(pathlib.Path(root) / source, encoding="utf-8", errors="replace") as handle:
                if re.match(r"^// probe: swiftc(?:[ \t]|, output varies$|$)", handle.readline().rstrip("\n")):
                    for number, line in enumerate(handle, 2):
                        imported = re.match(
                            r"^\s*(?:(?:@\w+(?:\([^)]*\))?|public|package|internal|fileprivate|private)\s+)*"
                            r"import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?`?([\w]+)",
                            line,
                        )
                        if imported and imported[1] not in {"Foundation", "Synchronization", "Dispatch", "Darwin", "Glibc"}:
                            errors.append(f"{source}:{number}: standalone swiftc probe cannot import {imported[1]}")
        if (pathlib.Path(root) / out).is_file():
            errors += out_errors(root, out, check_commit)
            if not sources:
                errors.append(f"{out}: no source beside it ({stem} plus one of {', '.join(SOURCE_EXTS)}): an output with nothing to rerun isn't a probe")
        elif out not in missing:
            errors.append(f"{stem}: no {out}: a probe is its source and its output")
    return errors


def probe_errors(root, plan, entries, check_commit=True):
    """The structure errors of a plan's Probes entries (#1137): they name probe files (pairs that
    exist, with a valid header) or say `Probes: none \u2014 <reason>`; deferred probes are neither."""
    named = []
    for line in entries:
        for m in PROBE_PATH.finditer(line):
            path = m.group(0).rstrip(".,;:")
            if path not in named:
                named.append(path)
    # A directory named beside its files is no problem; one named alone needs its files named.
    dirs = [d for d in named if d.endswith("/") or (pathlib.Path(root) / d).is_dir()]
    files = [f for f in named if f not in dirs]
    alone = [d for d in dirs if not any(f.startswith(d.rstrip("/") + "/") for f in files)]
    if files or alone:
        problems = [f"{d}: a directory: name the probe files in it" for d in alone]
        problems += probe_set_errors(root, files, check_commit)
        return [f"{plan}: a Probes entry names a probe that is no good: " + "; ".join(problems)] if problems else []
    for line in entries:
        m = NONE_LINE.match(line)
        if m and not DEFERRED.search(m.group("reason")):
            return []
    for line in entries:
        m = DEFERRED.search(line)
        if m:
            return [f"{plan}: its Probes entries defer the probes to later work (matched `{m.group(0)}`), which is not a probe: "
                    "run one and add its files under Notes/plans/probes/, or write `Probes: none \u2014 <reason>` "
                    "(deferred acceptance tests belong in the plan's test section); " + MIGRATION]
    if any(NONE_BARE.match(line) for line in entries):
        return [f"{plan}: `Probes: none` needs a reason after the dash: `Probes: none \u2014 <reason>` (a hyphen or a colon may stand in for the dash)"]
    return [f"{plan}: its Probes entries name no probe file under Notes/plans/probes/ and have no line "
            "`Probes: none \u2014 <reason>`; " + MIGRATION]


def changed_probe_dirs(root, base):
    """The directories under Notes/plans/probes/ with a file changed (added, edited or deleted) in
    the working tree against base, each with its changed paths."""
    names = git(root, "diff", "--no-renames", "--name-only", "-z", base, "--", PROBES_DIR).split("\0")
    names += git(root, "ls-files", "-z", "--others", "--exclude-standard", "--", PROBES_DIR).split("\0")
    dirs = {}
    for name in names:
        if name:
            dirs.setdefault(posixpath.dirname(name) + "/", set()).add(name)
    return dirs


def probe_dir(named):
    """The directory a named probe path is in, or the directory itself when it names one: a name
    ending in `/`, or one with no extension (`Notes/plans/probes/x`, a directory written without
    its slash; every probe file has an extension)."""
    path = named.rstrip(".,;:")
    if path.endswith("/"):
        return path
    return posixpath.dirname(path) + "/" if posixpath.splitext(path)[1] else path + "/"


def probe_change_errors(root, base, only=None):
    """#1137 part 2: a change to probe files checks the plans that name a path in the changed
    directories, so a probe-only push can't delete or break a plan's evidence. Only the lines that
    name such a path are checked (a plan from before #1137 keeps its inline probes); a changed file
    no plan names passes: it's no plan's evidence yet, and the revision that names it checks it.
    A plan the change also edits is checked here too: its revision's own entry can pass alone
    (`Probes: none — a prose revision`) while the probe it named is gone. A line names a
    directory's file when the file sits directly in it, so a change directly in probes/ (the legacy
    probes from before #1137) doesn't check a plan that names probes/<dir>/ files."""
    dirs = {d: paths for d, paths in changed_probe_dirs(root, base).items()
            if only is None or paths & only}
    errors, checked = [], []
    if not dirs:
        return errors, checked
    for plan in sorted(str(p.relative_to(root)).replace("\\", "/") for p in (pathlib.Path(root) / PLANS).glob("*.md")):  # ci-prose: workflow plan-index.yml
        if not is_plan(plan):
            continue
        lines = (pathlib.Path(root) / plan).read_text(encoding="utf-8", errors="replace").splitlines()
        naming = [line for line in lines
                  if any(probe_dir(m.group(0)) in dirs for m in PROBE_PATH.finditer(line))]
        if naming:
            checked.append(plan)
            errors += probe_errors(root, plan, naming)
    return errors, checked


def errors_in(root, base, only=None):
    """The plans changed against base without their Probes entry, and the plans that name a probe
    file changed against base. With `only`, a plan or a probe file outside it isn't checked (the
    per-push gate: what the push didn't change itself)."""
    errors, checked = [], []
    for path, status in changed_plans(root, base):
        if only is not None and path not in only:
            continue
        text = (pathlib.Path(root) / path).read_text(encoding="utf-8", errors="replace")
        inside, has_section = probes_lines(text)
        checked.append(path)
        if status == "A":
            errors += pull_requests_errors(path, text)
            if not has_section:
                errors.append(f"{path}: a new plan without a Probes section: add `## Probes` naming the probe files run "
                              "(Notes/plans/probes/), or the line `Probes: none \u2014 <reason>`")
                continue
            errors += probe_errors(root, path, entry_lines(text.splitlines(), inside, range(1, len(text.splitlines()) + 1)))
            continue
        if status_only_change(git(root, "show", f"{base}:{path}"), text):
            continue
        lines = text.splitlines()
        added = added_lines(root, base, path)
        entries = entry_lines(lines, inside, added)
        if not entries:
            errors.append(f"{path}: this revision adds no Probes entry: add a line under its Probes section naming "
                          "the probe files run (Notes/plans/probes/), or a line `Probes: none \u2014 <reason>` "
                          "(a change of the `Status:` line alone needs none)")
        else:
            errors += probe_errors(root, path, entries)
    more, also = probe_change_errors(root, base, only)
    return list(dict.fromkeys(errors + more)), list(dict.fromkeys(checked + also))


def commit_of(root, rev):
    """The commit rev names, or None (empty, all zeros, or not in this clone)."""
    if not rev or re.fullmatch(r"0+", rev):
        return None
    try:
        return git(root, "rev-parse", "--verify", "-q", rev + "^{commit}").strip()
    except subprocess.CalledProcessError:
        return None


def resolve_base(root, base, fallback=""):
    """The commit to compare with and a note, or None and why.

    `base` is used when it names a commit HEAD descends from (the branch's previous head, so the
    check covers this push alone). Otherwise (empty for an opened pull request, all zeros for a new
    branch, not in the clone after a force push, or rewritten so HEAD no longer descends from it)
    the comparison falls back to the merge base of `fallback` (the pull request's target branch)
    and HEAD. With no fallback, an empty or all-zero base means nothing to compare; any other is an
    error."""
    sha = commit_of(root, base)
    if sha and subprocess.run(["git", "merge-base", "--is-ancestor", sha, "HEAD"], cwd=root, capture_output=True).returncode == 0:
        return sha, ""
    if not sha:
        why = "no base" if not base or re.fullmatch(r"0+", base) else f"{base[:12]} is not in this clone"
    else:
        why = f"HEAD doesn't descend from {base[:12]}"
    target = commit_of(root, fallback)
    if target:
        try:
            return git(root, "merge-base", target, "HEAD").strip(), f"{why}: comparing with the merge base of {fallback}"
        except subprocess.CalledProcessError:
            pass
    if fallback and not target:
        return None, f"::error::plan probes: {why}, and {fallback} is not in this clone: fetch it"
    if fallback:
        hint = ""
        if git(root, "rev-parse", "--is-shallow-repository").strip() == "true":
            hint = ": this is a shallow clone, and the merge base may lie beyond its depth; run `git fetch --unshallow` and check again"
        return None, f"::error::plan probes: {why}, and no merge base with {fallback}{hint}"
    if why == "no base":
        return None, "no base (a new branch's first push): nothing to compare"
    return None, f"::error::plan probes: {why}"


def fallback_self_test():
    """The base on a small history: main, a branch pushed as r1 (with a Probes line) then r2
    (prose only), a rewritten r2', and a sha the clone doesn't have."""
    # ci-prose: fixtures begin
    plan = "Notes/plans/2026-12-03-p.md"
    # ci-prose: fixtures end
    body = "# P\n\n## Design\n\nProse.\n{}\n## Probes\n\nP1: ok.\n"
    failed = 0

    def report(name, ok, got):
        print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {got}"))
        return not ok

    with tempfile.TemporaryDirectory() as root:
        def write_commit(extra, message):
            p = pathlib.Path(root) / plan
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(body.format(extra).encode("utf-8"))
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", message)
            return git(root, "rev-parse", "HEAD").strip()

        git(root, "init", "-q")
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t"), ("core.autocrlf", "false")):
            git(root, "config", key, value)
        main = write_commit("", "main")
        git(root, "branch", "-f", "target")
        git(root, "checkout", "-q", "-b", "topic")
        r1 = write_commit("Rev 1.\nProbes: none \u2014 test A.\n", "r1")
        r2 = write_commit("Rev 1.\nProbes: none \u2014 test A.\nRev 2, prose only.\n", "r2")
        cases = [
            ("the previous push is the base", r1, "target", r1, ""),
            ("an all-zero before falls back to the target branch", "0" * 40, "target", main, "no base: comparing"),
            ("an empty before (an opened pull request) falls back", "", "target", main, "no base: comparing"),
            ("a before not in the clone (a force push) falls back", "1234567" * 5 + "89abc", "target", main, "is not in this clone: comparing"),
            ("no fallback and an all-zero before: nothing to compare", "0" * 40, "", None, "nothing to compare"),
        ]
        for name, base, fallback, want, note_has in cases:
            fork, note = resolve_base(root, base, fallback)
            failed += report(name, fork == want and note_has in note, (fork, note))
        errors, _ = errors_in(root, r1)
        failed += report("per push, prose-only r2 after r1 fails", [e.split(":", 1)[0] for e in errors] == [plan], errors)
        errors, _ = errors_in(root, main)
        failed += report("against the target branch, r1's Probes line would cover r2", errors == [], errors)
        git(root, "checkout", "-q", "-B", "topic", main)
        write_commit("Rewritten.\nProbes: none \u2014 test B.\n", "r2'")
        fork, note = resolve_base(root, r2, "target")
        failed += report("a rewritten branch falls back", fork == main and "doesn't descend" in note, (fork, note))
    return failed


def merge_self_test():
    """Per push, a merge of the target branch: a plan revision it brings in isn't the push's,
    and a plan its conflict resolution edits is."""
    # ci-prose: fixtures begin
    p, q = "Notes/plans/2026-12-03-p.md", "Notes/plans/2026-12-03-q.md"
    # ci-prose: fixtures end
    failed = 0

    def report(name, ok, got):
        print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {got}"))
        return not ok

    def since(root, before, target):
        fork, _ = resolve_base(root, before, target)
        errors, _ = errors_in(root, fork, pushed_paths(root, fork, target))
        return sorted(e.split(":", 1)[0] for e in errors)

    with tempfile.TemporaryDirectory() as root:
        def write(path, text):
            f = pathlib.Path(root) / path
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(text.encode("utf-8"))

        def commit(message):
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", message)
            return git(root, "rev-parse", "HEAD").strip()

        git(root, "init", "-q")
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t"), ("core.autocrlf", "false")):
            git(root, "config", key, value)
        write(p, "# P\n\nLine: base.\n\n## Probes\n\nP1.\n")
        write(q, "# Q\n\nProse.\n\n## Probes\n\nQ1.\n")
        git(root, "checkout", "-q", "-b", "target")
        commit("base")
        git(root, "checkout", "-q", "-b", "topic")
        write("a.txt", "topic\n")
        before = commit("topic: no plan")

        # The target revises Q (prose only), and the topic merges it cleanly.
        git(root, "checkout", "-q", "target")
        write(q, "# Q\n\nProse.\nA revision on the target, prose only.\n\n## Probes\n\nQ1.\n")
        commit("target: Q prose")
        git(root, "checkout", "-q", "topic")
        git(root, "merge", "-q", "--no-edit", "target")
        failed += report("a pure merge of the target bringing another plan's revision passes", since(root, before, "target") == [], since(root, before, "target"))
        failed += report("the same merge without a target still passes (the merge resolved nothing)", since(root, before, "") == [], since(root, before, ""))

        # Both sides edit P's line; the merge resolves it with prose and no Probes entry.
        git(root, "checkout", "-q", "target")
        write(p, "# P\n\nLine: the target's.\n\n## Probes\n\nP1.\n")
        commit("target: P")
        git(root, "checkout", "-q", "topic")
        write(p, "# P\n\nLine: the topic's.\n\n## Probes\n\nP1.\nProbes: none \u2014 the topic's probe.\n")
        commit("topic: P with a probe")
        before = git(root, "rev-parse", "HEAD").strip()
        subprocess.run(["git", "merge", "-q", "--no-edit", "target"], cwd=root, capture_output=True)
        write(p, "# P\n\nLine: resolved, prose only.\n\n## Probes\n\nP1.\nProbes: none \u2014 the topic's probe.\n")
        commit("merge target, P resolved")
        failed += report("a merge whose resolution edits a plan without Probes fails", since(root, before, "target") == [p], since(root, before, "target"))

        # The same conflict resolved with a Probes line passes.
        git(root, "reset", "-q", "--hard", before)
        subprocess.run(["git", "merge", "-q", "--no-edit", "target"], cwd=root, capture_output=True)
        write(p, "# P\n\nLine: resolved.\n\n## Probes\n\nP1.\nProbes: none \u2014 the topic's probe.\nProbes: none \u2014 the merge, rerun.\n")
        commit("merge target, P resolved with a probe")
        failed += report("a merge whose resolution adds a Probes entry passes", since(root, before, "target") == [], since(root, before, "target"))

        # A stacked branch (not the target) revises Q in prose only, and the topic merges it:
        # with a target, that commit is the push's, so Q needs its Probes entry.
        before = git(root, "rev-parse", "HEAD").strip()
        git(root, "checkout", "-q", "-b", "stacked")
        write(q, (pathlib.Path(root) / q).read_text(encoding="utf-8").replace("Prose.\n", "Prose.\nA stacked branch's prose.\n", 1))
        commit("stacked: Q prose")
        git(root, "checkout", "-q", "topic")
        write("a.txt", "topic, again\n")
        commit("topic: no plan")
        git(root, "merge", "-q", "--no-ff", "--no-edit", "stacked")
        failed += report("with a target, a merged stacked branch's plan revision is the push's and fails", since(root, before, "target") == [q], since(root, before, "target"))
    return failed


def self_test():
    # ci-prose: fixtures begin
    plan = "Notes/plans/2026-12-03-p.md"
    base_plan = ("# P\n\n## 1. Design\n\nProse.\n\n## Probes\n\n```\n# a shell comment in quoted output\n$ run\nok\n```\n\n"
                 "Output above.\n\n## 3. Later\n\nMore prose.\n")
    numbered = "# P\n\n## 1. Design\n\nProse.\n\n### 13.5 Probes\n\nP1: ok.\n\n### 13.6 Next\n\nText.\n"
    # #1137: the probe files an entry names. `{BASE}` is the fixture's base commit, which the
    # `.out` header must name.
    pf = "Notes/plans/probes/p/P1-x"
    out_ok = "# commit {BASE} \u00b7 Apple Swift version 6.4.3 (swift-6.4.3-RELEASE)\nok\n"
    valid = {pf + ".swift": "// probe: swiftc\nprint(\"ok\")\n", pf + ".out": out_ok}
    entry = f"P2: {pf}.swift, its output in {pf}.out.\n"
    # A new plan also needs its Pull requests section: the fixtures of new plans carry it, so each
    # case isolates the Probes rule, and the Pull requests cases below leave it out or vary it.
    pr_ok = "# P\n\nStatus: open\n\n## Probes\n\nProbes: none \u2014 a data move proved by the tests.\n"
    prs = "\n## Pull requests\n\nPR1: the whole change, one commit.\n"

    def probe_plan(line, files=None):
        return {plan: base_plan.replace("Output above.\n", "Output above.\n\n" + line), **(valid if files is None else files)}
    st_body = "\n\n## Probes\n\nProbes: none \u2014 a fixture.\n\n## Pull requests\n\nPR1.\n"
    st_none = "# P\n\n## Design\n\nDesign.\n\n## Probes\n\nProbes: none \u2014 a fixture.\n"
    st_open = st_none.replace("# P\n", "# P\n\nStatus: open\n")
    cases = [
        ("a revision with prose only fails", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nA contract change.\n", 1)}, [plan]),
        ("a revision with a Probes: line passes", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nA change.\n\nProbes: none \u2014 a typo.\n", 1)}, []),
        ("a list item with a bold Probes: passes", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Probes:** none - a typo.\n", 1)}, []),
        ("an empty Probes: line fails", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nProbes:\n", 1)}, [plan]),
        # #1041: a bold Probes lead-in without the colon, the shapes #1004's squash used.
        ("a bold lead-in `**Probes (...).**` passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", f"Prose.\n\n- **Probes (run 2026-12-03, macOS, debug, at f80ea1f5).** {pf}.out\n", 1), **valid}, []),
        ("a wrapped bold lead-in, its span closing on a later line, passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", f"Prose.\n\n    - **Probes (run 2026-12-03, macOS, debug, {pf}.out before the fix; the failing-\n"
                                  "      first cases).** Output.\n", 1), **valid}, []),
        ("a bold lead-in `**Probes, ...**` passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", f"Prose.\n\n- **Probes, Review r8 (the join tests).** {pf}.out\n", 1), **valid}, []),
        ("a bold lead-in `**Probes.**` with text after passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", f"Prose.\n\n**Probes.** {pf}.out, for 4c.\n", 1), **valid}, []),
        ("a bold lead-in `**Probes.**` with nothing after fails", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n**Probes.**\n", 1)}, [plan]),
        ("a bold lead-in where Probes is mid-word (`**Reprobes**`) fails", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Reprobes** of the join test.\n", 1)}, [plan]),
        ("a bold lead-in where Probes isn't first (`**No Probes**`) fails", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **No Probes** this time.\n", 1)}, [plan]),
        ("a bold word starting with Probes (`**Probesets**`) fails", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Probesets** were rebuilt.\n", 1)}, [plan]),
        ("an unbolded `Probes (...)` lead-in fails (only the bold span widens)", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\nProbes (later) will follow.\n", 1)}, [plan]),
        ("a line added under ## Probes passes", {plan: base_plan}, probe_plan(entry), []),
        ("a line added after a # line in a fenced block is still in the section", {plan: base_plan}, {plan: base_plan.replace("ok\n```", f"ok\nrev 2: {pf}.out\n```"), **valid}, []),
        ("a line added in the section after Probes fails", {plan: base_plan}, {plan: base_plan.replace("More prose.\n", "More prose.\nAnd more.\n")}, [plan]),
        ("a numbered ### 13.5 Probes section counts", {plan: numbered}, {plan: numbered.replace("P1: ok.\n", "P1: ok.\n" + entry), **valid}, []),
        ("a line in the numbered section after it fails", {plan: numbered}, {plan: numbered.replace("Text.\n", "Text.\nMore.\n")}, [plan]),
        ("a heading that only mentions Probes isn't a section", {plan: "# P\n\nStatus: open\n\n## 2. What the probe shows (§ Probes)\n\nx\n"},
         {plan: "# P\n\nStatus: open\n\n## 2. What the probe shows (§ Probes)\n\nx\ny\n"}, [plan]),
        ("an empty line added under Probes isn't an entry", {plan: numbered}, {plan: numbered.replace("P1: ok.\n", "P1: ok.\n\n")}, [plan]),
        ("a new plan without the heading fails", {}, {plan: "# P\n\nStatus: open\n\n## Design\n\nProse.\n" + prs}, [plan]),
        ("a new plan with the heading and `Probes: none \u2014 reason` passes", {}, {plan: "# P\n\nStatus: open\n\n## Probes\n\nProbes: none \u2014 a data move proved by the tests.\n" + prs}, []),
        ("a new plan with the heading and prose only fails (#1137)", {}, {plan: "# P\n\nStatus: open\n\n## Probes\n\nNone: a data move proved by the tests.\n" + prs}, [plan]),
        ("a new plan naming a valid probe file passes", {}, {plan: f"# P\n\nStatus: open\n\n## Probes\n\nP1: {pf}.swift, {pf}.out.\n" + prs, **valid}, []),
        ("a new plan naming a missing probe file fails", {}, {plan: f"# P\n\nStatus: open\n\n## Probes\n\nP1: {pf}.out.\n" + prs}, [plan]),
        ("a new untracked plan without the heading fails", {}, {plan: ("untracked", "# P\n\nStatus: open\n" + prs)}, [plan]),
        # The Pull requests section of a new plan (AGENTS.md, Documentation): a section, or `Pull requests: none \u2014 <reason>`.
        ("a new plan with a Pull requests section passes", {}, {plan: pr_ok + "\n## Pull requests\n\nPR1: #1, one commit.\n"}, []),
        ("a new plan with a numbered `### 9. Pull requests` section passes", {}, {plan: pr_ok + "\n### 9. Pull requests\n\nPR1: #1.\n"}, []),
        ("a new plan with `Pull requests: none \u2014 status update` passes", {}, {plan: pr_ok + "\nPull requests: none \u2014 status update.\n"}, []),
        ("a new plan with `- **Pull requests:** none - a decision record` passes", {}, {plan: pr_ok + "\n- **Pull requests:** none - a decision record.\n"}, []),
        ("a new plan with `Pull requests: none: reason` passes", {}, {plan: pr_ok + "\nPull requests: none: a measurement plan.\n"}, []),
        ("a new plan with a bare `Pull requests: none` fails", {}, {plan: pr_ok + "\nPull requests: none\n"}, [plan]),
        ("a new plan with `Pull requests: none \u2014` and no reason fails", {}, {plan: pr_ok + "\nPull requests: none \u2014\n"}, [plan]),
        ("a new plan with neither the section nor the line fails", {}, {plan: pr_ok}, [plan]),
        ("a new plan whose only Pull requests heading sits in a code fence fails", {}, {plan: pr_ok + "\n```\n## Pull requests\n```\n"}, [plan]),
        ("a new untracked plan without the Pull requests section fails", {}, {plan: ("untracked", pr_ok)}, [plan]),
        ("a changed old plan without the section passes", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nA change.\n\nProbes: none \u2014 a typo.\n", 1)}, []),
        ("README.md is skipped", {"Notes/plans/README.md": "x\n"}, {"Notes/plans/README.md": "x\ny\n"}, []),
        (".zh-TW.md is skipped", {"Notes/plans/p.zh-TW.md": "x\n"}, {"Notes/plans/p.zh-TW.md": "x\ny\n"}, []),
        ("specs/ is skipped", {}, {"Notes/plans/specs/s.md": "x\n"}, []),
        # #1137: the structure of the entries a revision adds.
        ("a probe file and its output with a valid header pass", {plan: base_plan}, probe_plan(entry), []),
        ("a probe file that does not exist fails", {plan: base_plan}, probe_plan(f"P2: {pf}.swift, {pf}.out.\n", {}), [plan]),
        ("a named `.out` that does not exist fails", {plan: base_plan}, probe_plan(entry, {pf + ".swift": "// probe: swiftc\n"}), [plan]),
        ("an `.out` without the commit header fails", {plan: base_plan}, probe_plan(entry, {**valid, pf + ".out": "ok\n"}), [plan]),
        ("an `.out` header with a short sha fails", {plan: base_plan}, probe_plan(entry, {**valid, pf + ".out": "# commit abc123 \u00b7 Apple Swift version 6.4.3\nok\n"}), [plan]),
        ("an `.out` header without the toolchain text fails", {plan: base_plan}, probe_plan(entry, {**valid, pf + ".out": "# commit {BASE} \u00b7\nok\n"}), [plan]),
        ("an `.out` header naming a commit the repository lacks fails", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".out": "# commit " + "1" * 40 + " \u00b7 Apple Swift version 6.4.3\nok\n"}), [plan]),
        ("a path with `..` fails", {plan: base_plan}, probe_plan("P2: Notes/plans/probes/../probes/p/P1-x.out.\n"), [plan]),
        ("`Probes: none \u2014 reason` passes", {plan: base_plan}, probe_plan("Probes: none \u2014 a data move proved by the tests.\n", {}), []),
        ("`Probes: none - reason` passes", {plan: base_plan}, probe_plan("Probes: none - a status update.\n", {}), []),
        ("`Probes: none: reason` passes", {plan: base_plan}, probe_plan("Probes: none: a status update.\n", {}), []),
        ("`Probes: none` without a reason fails", {plan: base_plan}, probe_plan("Probes: none\n", {}), [plan]),
        ("`Probes: none, reason` (no dash) fails", {plan: base_plan}, probe_plan("Probes: none, a typo.\n", {}), [plan]),
        ("an entry that names no probe file and no none fails", {plan: base_plan}, probe_plan("P2: the join test passes.\n", {}), [plan]),
        ("a deferral-only entry (red tests in the PR) fails", {plan: base_plan}, probe_plan("P2: the PR's first commit adds red tests.\n", {}), [plan]),
        ("a deferral-only entry (will probe later) fails", {plan: base_plan}, probe_plan("P2: will probe later.\n", {}), [plan]),
        ("a `none` whose reason defers fails", {plan: base_plan}, probe_plan("Probes: none \u2014 will probe later.\n", {}), [plan]),
        ("a deferral next to a valid probe file still passes", {plan: base_plan}, probe_plan(entry + "P3: red tests in the PR cover the rest.\n"), []),
        # A probe is a pair (Review of #1140, must-fix 1).
        ("a source with no `.out` at all fails", {plan: base_plan}, probe_plan(f"P2: {pf}.swift shows it.\n", {pf + ".swift": "// probe: swiftc\n"}), [plan]),
        ("a source with its output in a `.txt` fails", {plan: base_plan},
         probe_plan(f"P2: {pf}.swift, output in {pf}.txt.\n", {pf + ".swift": "// probe: swiftc\n", pf + ".txt": "ok\n"}), [plan]),
        ("an `.out` with no source fails", {plan: base_plan}, probe_plan(f"P2: {pf}.out.\n", {pf + ".out": out_ok}), [plan]),
        ("an `.out` that is the header and nothing else fails", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".out": "# commit {BASE} \u00b7 Apple Swift version 6.4.3\n"}), [plan]),
        ("an `.out` whose body is blank lines fails", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".out": "# commit {BASE} \u00b7 Apple Swift version 6.4.3\n\n  \n"}), [plan]),
        ("a standalone swiftc probe may import Foundation", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".swift": "// probe: swiftc\nimport Foundation\n"}), []),
        ("a standalone swiftc probe cannot import SwiftStateTree", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".swift": "// probe: swiftc -typecheck\nimport SwiftStateTree\n"}), [plan]),
        # #1146: a probe can be a Python or a shell script too.
        ("a `.py` source with its `.out` passes", {plan: base_plan},
         probe_plan(f"P2: {pf}.py, {pf}.out.\n", {pf + ".py": "print('ok')\n", pf + ".out": out_ok}), []),
        ("a `.sh` source with its `.out` passes", {plan: base_plan},
         probe_plan(f"P2: {pf}.sh, {pf}.out.\n", {pf + ".sh": "echo ok\n", pf + ".out": out_ok}), []),
        ("a `.py` source with no `.out` fails", {plan: base_plan},
         probe_plan(f"P2: {pf}.py.\n", {pf + ".py": "print('ok')\n"}), [plan]),
        ("a source of an unknown kind (`.rb`) with its `.out` fails", {plan: base_plan},
         probe_plan(f"P2: {pf}.rb, {pf}.out.\n", {pf + ".rb": "puts 1\n", pf + ".out": out_ok}), [plan]),
        ("an `.md` source with its `.out` passes", {plan: base_plan},
         probe_plan(f"P2: {pf}.md, {pf}.out.\n", {pf + ".md": "A throwaway test.\n", pf + ".out": out_ok}), []),
        ("a pair named by its `.out` alone passes when the source exists", {plan: base_plan}, probe_plan(f"P2: {pf}.out.\n"), []),
        # Review of #1140, must-fix 2: honest `none` reasons mention defer, deferred, will run, red test.
        ("`none` reordering a defer block passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 the change only reorders a defer block; the existing tests cover it.\n", {}), []),
        ("`none` with `will run unchanged` passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 a data move; the existing tests will run unchanged.\n", {}), []),
        ("`none` naming a deferred-leave test passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 a rename of the deferred-leave test.\n", {}), []),
        ("`none` saying a red test is green passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 status update: the red test from rev 2 is green at abc1234.\n", {}), []),
        ("`none` saying the probe is deferred fails", {plan: base_plan}, probe_plan("Probes: none \u2014 the probe is deferred to step 3.\n", {}), [plan]),
        ("`none` saying a probe is tbd fails", {plan: base_plan}, probe_plan("Probes: none \u2014 the probe is tbd.\n", {}), [plan]),
        ("`none` about a step deferred to another issue passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 status update: the initialization step is deferred to #612.\n", {}), []),
        # #1105, from #1140's delta review: a comma and `and`/`but` end the probe's clause.
        ("`none` joining a probe clause to a deferred step with `, and` passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probes from rev 2 still hold, and step 4 is deferred to #612.\n", {}), []),
        ("`none` joining them with `, but` passes", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe from rev 2 still holds, but step 4 is deferred to #612.\n", {}), []),
        ("`none` with a comma inside the probe's own clause still fails", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe, for now, is deferred to step 3.\n", {}), [plan]),
        # Review-2 on #1143: `, and`/`, but` that continue the probe's own clause still defer it.
        ("`none` with `pending, and deferred` fails", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe is pending, and deferred to rev 3.\n", {}), [plan]),
        ("`none` with `failed to build, and is deferred` fails", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe failed to build, and is deferred to rev 3.\n", {}), [plan]),
        ("`none` with `not run, but deferred` fails", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe is not run, but deferred to step 3.\n", {}), [plan]),
        ("`none` with a step that is tbd passes", {plan: base_plan}, probe_plan("Probes: none \u2014 status update: the naming is tbd.\n", {}), []),
        ("`none` saying the probe comes in a later PR passes, by design (Review judges it)", {plan: base_plan},
         probe_plan("Probes: none \u2014 the probe comes in a later PR.\n", {}), []),
        ("`none` with `red tests in the PR` fails", {plan: base_plan}, probe_plan("Probes: none \u2014 red tests in the PR.\n", {}), [plan]),
        # Review of #1140, should: reachable, not merely present; the example is no evidence; a directory.
        ("an `.out` naming a commit no ref reaches fails", {plan: base_plan},
         probe_plan(entry, {**valid, pf + ".out": "# commit {DANGLING} \u00b7 Apple Swift version 6.4.3\nok\n"}), [plan]),
        ("citing the example as evidence fails", {plan: base_plan},
         probe_plan("P2: Notes/plans/probes/_example/P1-defer-order.swift, Notes/plans/probes/_example/P1-defer-order.out.\n", {}), [plan]),
        ("a directory named beside its files passes", {plan: base_plan}, probe_plan(f"P2: in Notes/plans/probes/p/: {pf}.swift and {pf}.out.\n"), []),
        ("a directory named alone fails", {plan: base_plan}, probe_plan("P2: see Notes/plans/probes/p/.\n"), [plan]),
        ("a plan-relative link fails (paths are from the repository root)", {plan: base_plan}, probe_plan("P2: [output](probes/p/P1-x.out).\n"), [plan]),
        # #1137 part 2: a change to probe files alone checks the plans that name them.
        ("a probe-only deletion of a named `.out` fails its plan", probe_plan(entry), {pf + ".out": None}, [plan]),
        ("a probe-only `.out` header edit to no header fails its plan", probe_plan(entry), {pf + ".out": "ok\n"}, [plan]),
        ("deleting a named `.out` with a prose revision of its plan fails (the revision's entry passes alone)",
         probe_plan(entry), {**{k: v for k, v in probe_plan(entry).items() if k == plan},
                             plan: probe_plan(entry)[plan] + "\n- Probes: none \u2014 a prose revision.\n", pf + ".out": None}, [plan]),
        # (Its committed `.out` keeps the literal `{BASE}`, an invalid header: a check of the plan would fail.)
        ("a change directly in probes/ doesn't check a plan naming a subdirectory's files",
         {**probe_plan(entry), "Notes/plans/probes/legacy.swift": "// old\n"},
         {"Notes/plans/probes/legacy.swift": "// edited\n"}, []),
        ("a probe-only change checks a plan naming its directory without the slash", probe_plan("P2: see Notes/plans/probes/p.\n"),
         {pf + ".out": out_ok}, [plan]),
        ("a probe-only re-run with a valid `.out` passes", probe_plan(entry), {pf + ".out": out_ok}, []),
        ("a probe-only deletion of a file no plan names passes", {**probe_plan(entry), "Notes/plans/probes/q/P1-y.out": out_ok},
         {"Notes/plans/probes/q/P1-y.out": None}, []),
        ("a probe added that no plan names passes (a later revision names and checks it)", {plan: base_plan},
         {"Notes/plans/probes/q/P1-y.swift": "// probe: swiftc\n", "Notes/plans/probes/q/P1-y.out": out_ok}, []),
        # #1772: a new plan's Status line.
        ("a new plan without a Status line fails", {}, {plan: "# P" + st_body}, [plan]),
        ("a new plan with a value that isn't one of the four fails", {}, {plan: "# P\n\nStatus: design, rev 2" + st_body}, [plan]),
        ("a new plan whose Status line is under a ## heading fails", {}, {plan: "# P" + st_body + "Status: open\n"}, [plan]),
        ("a new untracked plan without a Status line fails", {}, {plan: ("untracked", "# P" + st_body)}, [plan]),
        ("a new plan with `**Status:** partial (#1).` passes", {}, {plan: "# P\n\n**Status:** partial (#1)." + st_body}, []),
        ("a changed old plan without a Status line passes", {plan: "# P" + st_body}, {plan: "# P\n\nProbes: none \u2014 a typo." + st_body}, []),
        # #1772: a change of the Status line alone needs no Probes entry.
        ("status: open to done alone passes", {plan: st_open}, {plan: st_open.replace("open", "done (#9)")}, []),
        ("status: new evidence on the line alone passes", {plan: st_open}, {plan: st_open.replace("open", "open (#9)")}, []),
        ("status: a line added to a plan without one passes", {plan: st_none}, {plan: st_none.replace("# P\n", "# P\n\nStatus: done\n")}, []),
        ("status: the line and another line fails", {plan: st_open}, {plan: st_open.replace("open", "done").replace("Design.", "Another design.")}, [plan]),
        ("status: changed to an invalid word fails", {plan: st_open}, {plan: st_open.replace("open", "finished")}, [plan]),
        ("status: the line removed fails", {plan: st_open}, {plan: st_open.replace("Status: open\n\n", "")}, [plan]),
    # ci-prose: fixtures end
        ("a deleted plan is skipped", {plan: base_plan}, {plan: None}, []),
        ("no plan changed passes", {"a.txt": "x\n"}, {"a.txt": "y\n"}, []),
    ]
    failed = 0
    for name, before, after, want in cases:
        with tempfile.TemporaryDirectory() as root:
            git(root, "init", "-q")
            git(root, "config", "user.email", "t@example.invalid")
            git(root, "config", "user.name", "t")
            git(root, "config", "core.autocrlf", "false")
            for path, text in {"seed": "x\n", **before}.items():
                p = pathlib.Path(root) / path
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(text.encode("utf-8"))
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            base_sha = git(root, "rev-parse", "HEAD").strip()
            # A commit no ref reaches (what an amend leaves behind): in the object store only.
            dangling = git(root, "commit-tree", "-p", "HEAD", "-m", "left behind", "HEAD^{tree}").strip()
            for path, text in after.items():
                p = pathlib.Path(root) / path
                if text is None:
                    p.unlink()
                    continue
                staged = not isinstance(text, tuple)
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(((text if staged else text[1]).replace("{BASE}", base_sha).replace("{DANGLING}", dangling)).encode("utf-8"))
                if staged:
                    git(root, "add", "--", path)
            errors, _ = errors_in(root, "HEAD")
            errors += new_plan_status_errors(root, "HEAD")
            got = sorted(e.split(":", 1)[0] for e in errors)
            ok = got == sorted(want)
            print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {errors}, wanted {want}"))
            failed += not ok
    # The committed example, by its form only: the commit lookup would need the repository's
    # history, which a shallow clone doesn't have (CI's plan-probes job fetches all of it).
    example = "Notes/plans/probes/_example/P1-defer-order"
    errors = [e for e in probe_set_errors(".", [example + ".swift", example + ".out"], check_commit=False) if "is no plan's evidence" not in e]
    print(f"{'ok  ' if not errors else 'FAIL'} self-test: the committed example {example} is a valid pair" + ("" if not errors else f": got {errors}"))
    failed += bool(errors)
    # What the failure messages say.
    for name, entries, want in (
        ("a deferral failure prints the phrase it matched", ["P2: will probe later.\n"], "matched `will probe`"),
        ("a `none` that defers prints its phrase", ["Probes: none \u2014 the probe is deferred to the next revision.\n"], "matched `probe is deferred`"),
        ("a `none` without a reason says it needs one", ["Probes: none \u2014\n"], "needs a reason"),
        ("a `none` without a dash or reason says it needs one", ["Probes: none\n"], "needs a reason"),
        ("an inline-output entry gets the migration hint", ["P2: output ok.\n"], "moves to the file form"),
        ("a missing `.out` names the pair", [f"P2: Notes/plans/probes/p/P1-x.swift.\n"], "no such file"),
    ):
        with tempfile.TemporaryDirectory() as root:
            git(root, "init", "-q")
            message = " ".join(probe_errors(root, "plan.md", entries))  # ci-prose: not read
            ok = want in message
            print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {message!r}, wanted {want!r}"))
            failed += not ok
    # Review-2 on #1143: the deferral pattern's windows stay linear on a 1 MB worst-case line.
    worst = ("probe , and x " * 80_000)[:1_000_000]
    started = time.monotonic()
    DEFERRED.search(worst)
    took = time.monotonic() - started
    print(f"{'ok  ' if took < 5 else 'FAIL'} self-test: the deferral pattern scans a 1 MB line in under 5 s" + ("" if took < 5 else f": took {took:.1f} s"))
    failed += took >= 5
    # #1146: no merge base gets the unshallow hint in a shallow clone, not in a full one, and a
    # fallback the clone doesn't have is told to fetch it.
    with tempfile.TemporaryDirectory() as root:
        full, clone = root + "/full", root + "/clone"
        git(root, "init", "-q", full)
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t")):
            git(full, "config", key, value)
        for n in ("1", "2"):
            pathlib.Path(full, "f.txt").write_bytes(n.encode("utf-8"))
            git(full, "add", "-A")
            git(full, "commit", "-q", "-m", n)
        trunk = git(full, "rev-parse", "--abbrev-ref", "HEAD").strip()
        git(full, "checkout", "-q", "--orphan", "other")
        git(full, "commit", "-q", "-m", "unrelated")
        git(root, "clone", "-q", "--depth", "1", "--no-single-branch", "file://" + full, clone)
        for name, where, fallback, want, hint in (
                ("no merge base in a shallow clone suggests `git fetch --unshallow`", clone, "origin/" + trunk, "no merge base", True),
                ("no merge base in a full clone has no unshallow hint", full, trunk, "no merge base", False),
                ("a fallback that isn't in the clone is told to fetch it", clone, "origin/nowhere", "origin/nowhere is not in this clone: fetch it", False)):
            _, why = resolve_base(where, "", fallback)
            ok = want in why and ("git fetch --unshallow" in why) == hint
            print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {why!r}"))
            failed += not ok
    # #1105, from #1140's review: in a shallow clone, a commit beyond the depth gets a hint.
    with tempfile.TemporaryDirectory() as root:
        full, clone = root + "/full", root + "/clone"
        git(root, "init", "-q", full)
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t")):
            git(full, "config", key, value)
        for n in ("1", "2"):
            pathlib.Path(full, "f.txt").write_bytes(n.encode("utf-8"))
            git(full, "add", "-A")
            git(full, "commit", "-q", "-m", n)
        first = git(full, "rev-parse", "HEAD~1").strip()
        git(root, "clone", "-q", "--depth", "1", "file://" + full, clone)
        for name, where, want in (("a commit beyond a shallow clone's depth suggests `git fetch --unshallow`", clone, True),
                                  ("a missing commit in a full clone gets no unshallow hint", full, False)):
            message = commit_problem(where, first if where == clone else "0" * 40)
            ok = ("git fetch --unshallow" in message) == want and message.startswith("commit ")
            print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {message!r}"))
            failed += not ok
    return failed + fallback_self_test() + merge_self_test()


args = sys.argv[1:]
if args[:1] == ["--self-test"]:
    sys.exit(1 if self_test() else 0)
if args[:1] == ["--since"] and len(args) in (2, 3):
    fork, note = resolve_base(".", args[1], args[2] if len(args) == 3 else "")
elif len(args) <= 1 and not (args and args[0].startswith("-")):
    fork, note = resolve_base(".", "", args[0] if args else "origin/main")
    note = "" if fork else note
else:
    print("usage: scripts/check-plan-probes.sh [--self-test] [base] | --since <before> [<target>]", file=sys.stderr)
    sys.exit(2)
if note:
    print(note if note.startswith("::") else f"plan probes: {note}")
if fork is None:
    sys.exit(0 if note.endswith("nothing to compare") else 2)
only = None
if args[:1] == ["--since"]:
    # Per push: only the plans the push changed itself, not a plan revision a merge of the
    # target branch brought in.
    only = pushed_paths(".", fork, args[2] if len(args) == 3 else "")
errors, checked = errors_in(".", fork, only)
# The Status rule compares with the target branch whatever the push: a later push that drops a
# new plan's line changes no "new" file. With no target (a push event), with the push's base.
target = args[2] if len(args) == 3 else ""
new_since = resolve_base(".", "", target)[0] if target else fork
errors += new_plan_status_errors(".", new_since or fork)
for e in errors:
    print(f"::error::{e}")
if not errors:
    print(f"plan probes: {len(checked)} plan(s) changed, or naming a changed probe, since {fork[:12]}: all pass")
sys.exit(1 if errors else 0)
PY
