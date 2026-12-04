#!/usr/bin/env bash
# Each plan revision records its probes (AGENTS.md, Documentation): a plan under Notes/plans/
# changed since the base must add a Probes entry in that change, and a new plan must have a
# Probes section.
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
import pathlib
import re
import subprocess
import sys
import tempfile

PLANS = "Notes/plans/"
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


def errors_in(root, base, only=None):
    """The plans changed against base without their Probes entry. With `only`, a plan outside it
    isn't checked (the per-push gate: a plan the push didn't change itself)."""
    errors, checked = [], []
    for path, status in changed_plans(root, base):
        if only is not None and path not in only:
            continue
        text = (pathlib.Path(root) / path).read_text(encoding="utf-8", errors="replace")
        inside, has_section = probes_lines(text)
        checked.append(path)
        if status == "A":
            if not has_section:
                errors.append(f"{path}: a new plan without a Probes section: add `## Probes` with the probes run and "
                              "their output, or one line on why none is needed")
            continue
        lines = text.splitlines()
        added = added_lines(root, base, path)
        entry = any(n in inside and lines[n - 1].strip() for n in added if n <= len(lines)) or \
            any(probes_entry(lines[n - 1]) for n in added if n <= len(lines))
        if not entry:
            errors.append(f"{path}: this revision adds no Probes entry: add a line under its Probes section "
                          "(the probes run and their output, or why none is needed), or a line "
                          "`Probes: <the tests it relies on, or why none is needed>`")
    return errors, checked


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
    if fallback:
        return None, f"::error::plan probes: {why}, and no merge base with {fallback}"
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
            p.write_text(body.format(extra), encoding="utf-8", newline="\n")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", message)
            return git(root, "rev-parse", "HEAD").strip()

        git(root, "init", "-q")
        for key, value in (("user.email", "t@example.invalid"), ("user.name", "t"), ("core.autocrlf", "false")):
            git(root, "config", key, value)
        main = write_commit("", "main")
        git(root, "branch", "-f", "target")
        git(root, "checkout", "-q", "-b", "topic")
        r1 = write_commit("Rev 1.\nProbes: test A.\n", "r1")
        r2 = write_commit("Rev 1.\nProbes: test A.\nRev 2, prose only.\n", "r2")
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
        write_commit("Rewritten.\nProbes: test B.\n", "r2'")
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
            f.write_text(text, encoding="utf-8", newline="\n")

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
        write(p, "# P\n\nLine: the topic's.\n\n## Probes\n\nP1.\nP2: the topic's probe.\n")
        commit("topic: P with a probe")
        before = git(root, "rev-parse", "HEAD").strip()
        subprocess.run(["git", "merge", "-q", "--no-edit", "target"], cwd=root, capture_output=True)
        write(p, "# P\n\nLine: resolved, prose only.\n\n## Probes\n\nP1.\nP2: the topic's probe.\n")
        commit("merge target, P resolved")
        failed += report("a merge whose resolution edits a plan without Probes fails", since(root, before, "target") == [p], since(root, before, "target"))

        # The same conflict resolved with a Probes line passes.
        git(root, "reset", "-q", "--hard", before)
        subprocess.run(["git", "merge", "-q", "--no-edit", "target"], cwd=root, capture_output=True)
        write(p, "# P\n\nLine: resolved.\n\n## Probes\n\nP1.\nP2: the topic's probe.\nP3: the merge, rerun.\n")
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
    cases = [
        ("a revision with prose only fails", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nA contract change.\n", 1)}, [plan]),
        ("a revision with a Probes: line passes", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nA change.\n\nProbes: none, a typo.\n", 1)}, []),
        ("a list item with a bold Probes: passes", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Probes:** test X.\n", 1)}, []),
        ("an empty Probes: line fails", {plan: base_plan}, {plan: base_plan.replace("Prose.\n", "Prose.\n\nProbes:\n", 1)}, [plan]),
        # #1041: a bold Probes lead-in without the colon, the shapes #1004's squash used.
        ("a bold lead-in `**Probes (...).**` passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Probes (run 2026-12-03, macOS, debug, at f80ea1f5).**\n", 1)}, []),
        ("a wrapped bold lead-in, its span closing on a later line, passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n    - **Probes (run 2026-12-03, macOS, debug, at f80ea1f5 before the fix; the failing-\n"
                                  "      first cases).** Output.\n", 1)}, []),
        ("a bold lead-in `**Probes, ...**` passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n- **Probes, Review r8 (the join tests).**\n", 1)}, []),
        ("a bold lead-in `**Probes.**` with text after passes", {plan: base_plan},
         {plan: base_plan.replace("Prose.\n", "Prose.\n\n**Probes.** None for 4c: a rename.\n", 1)}, []),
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
        ("a line added under ## Probes passes", {plan: base_plan}, {plan: base_plan.replace("Output above.\n", "Output above.\n\nP2: the join test.\n")}, []),
        ("a line added after a # line in a fenced block is still in the section", {plan: base_plan}, {plan: base_plan.replace("ok\n```", "ok\nrev 2: ok\n```")}, []),
        ("a line added in the section after Probes fails", {plan: base_plan}, {plan: base_plan.replace("More prose.\n", "More prose.\nAnd more.\n")}, [plan]),
        ("a numbered ### 13.5 Probes section counts", {plan: numbered}, {plan: numbered.replace("P1: ok.\n", "P1: ok.\nP2: ok.\n")}, []),
        ("a line in the numbered section after it fails", {plan: numbered}, {plan: numbered.replace("Text.\n", "Text.\nMore.\n")}, [plan]),
        ("a heading that only mentions Probes isn't a section", {plan: "# P\n\n## 2. What the probe shows (§ Probes)\n\nx\n"},
         {plan: "# P\n\n## 2. What the probe shows (§ Probes)\n\nx\ny\n"}, [plan]),
        ("an empty line added under Probes isn't an entry", {plan: numbered}, {plan: numbered.replace("P1: ok.\n", "P1: ok.\n\n")}, [plan]),
        ("a new plan without the heading fails", {}, {plan: "# P\n\n## Design\n\nProse.\n"}, [plan]),
        ("a new plan with the heading passes", {}, {plan: "# P\n\n## Probes\n\nNone: a data move proved by the tests.\n"}, []),
        ("a new untracked plan without the heading fails", {}, {plan: ("untracked", "# P\n")}, [plan]),
        ("README.md is skipped", {"Notes/plans/README.md": "x\n"}, {"Notes/plans/README.md": "x\ny\n"}, []),
        (".zh-TW.md is skipped", {"Notes/plans/p.zh-TW.md": "x\n"}, {"Notes/plans/p.zh-TW.md": "x\ny\n"}, []),
        ("specs/ is skipped", {}, {"Notes/plans/specs/s.md": "x\n"}, []),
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
                p.write_text(text, encoding="utf-8", newline="\n")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            for path, text in after.items():
                p = pathlib.Path(root) / path
                if text is None:
                    p.unlink()
                    continue
                staged = not isinstance(text, tuple)
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(text if staged else text[1], encoding="utf-8", newline="\n")
                if staged:
                    git(root, "add", "--", path)
            errors, _ = errors_in(root, "HEAD")
            got = sorted(e.split(":", 1)[0] for e in errors)
            ok = got == sorted(want)
            print(f"{'ok  ' if ok else 'FAIL'} self-test: {name}" + ("" if ok else f": got {errors}, wanted {want}"))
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
for e in errors:
    print(f"::error::{e}")
if not errors:
    print(f"plan probes: {len(checked)} plan(s) changed since {fork[:12]}, each with a Probes entry")
sys.exit(1 if errors else 0)
PY
