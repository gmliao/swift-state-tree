#!/usr/bin/env python3
"""No tracked shell script, and no workflow `run:` block, under `pipefail` pipes into a reader that
stops before its input ends.

`head`, `grep -q`/`-m`/`-l`/`-L` (and egrep, fgrep, rg), `read`, an `awk` that exits outside its
END block, and a `sed` with a `q` command exit once they have what they need. The command writing
into them then gets SIGPIPE, and under `set -o pipefail` the pipeline fails with 141: under `set -e`
the script stops with no message, and in an `if` a match reads as a miss. It happens only when the
writer still has output left, so small inputs hide it. Readers that take the whole input are used
instead: `sed -n '1,Np'` for head, and `awk '/re/ {found = 1} END {exit !found}'` for grep -q.

A command that stops reading a *file* early (`grep -m1 pat file | ...`) is fine: nothing writes into it.

How the check reads a script: lines continued with a trailing `|` or `\\` are joined; each line is
split into words with shell quoting (shlex), so a `|` inside a quoted pattern isn't a pipe; the
command after each pipe is checked, past a `command`/`env`/`stdbuf`/`nice` prefix.

Known gaps (not caught):
- `... | while read ...; do ... break; done` and other loops that leave early (a loop spans lines);
- a reader whose early exit depends on its program beyond these forms (a `python3 -c` or `node -e`
  that stops reading, a `perl` one-liner);
- a line shlex can't split (an unbalanced quote across lines): only that line is skipped;
- scripts that aren't `*.sh`/`*.bash` files or workflow `run:` blocks (ShellCheck in CI covers
  every tracked `*.sh`, but it doesn't flag this class);
- in workflows: shell run by an action (`uses:`), a composite action's `action.yml`, a `shell:`
  or `runs-on:` given as an expression (`${{ ... }}`; the text is matched as written), YAML
  anchors, and flow collections spanning lines;
- in workflow YAML, quoted scalars are unquoted with the common escapes only (a doubled `'` in
  single quotes; a backslash before a quote, a backslash, `n` or `t` in double quotes), and a folded block (`run: >`) is read line by line, unfolded, which
  still splits pipes at their lines. A `run:` key the reader doesn't parse fails the tracked test
  (keys seen in the text against keys parsed), so a dropped shape shows instead of passing.

Workflow `run:` blocks (`workflow_offenders`): GitHub runs a step whose effective shell is `bash`
(the step's `shell`, else the job's `defaults.run.shell`, else the workflow's) as
`bash --noprofile --norc -eo pipefail {0}`, on Windows with Git Bash too, so such a block is
checked as if it began with `set -o pipefail`. With no shell set, GitHub runs `bash -e {0}`
(pwsh on Windows): no pipefail, so the block counts only if it sets pipefail itself, as a script
does. A custom shell string counts when it sets pipefail with `-o pipefail` among its options
(`bash -eo pipefail {0}`; `+o pipefail` turns it off). A quoted shell (`"bash"`) is unquoted
first. Blocks for pwsh, powershell, cmd and python are skipped.

Run: python3 test_pipefail_readers.py (standard library only; needs git and bash).
"""
import pathlib
import re
import shlex
import subprocess
import unittest

REPO = pathlib.Path(__file__).resolve().parent.parent
GREPS = {"grep", "egrep", "fgrep", "rg"}
GREP_EARLY_SHORT = set("qmlL")
GREP_EARLY_LONG = ("--quiet", "--silent", "--max-count", "--files-with-matches", "--files-without-match")
PREFIXES = {"command", "exec", "env", "nice", "stdbuf", "!"}


def logical_lines(text):
    """(first line number, line) with `|`- and backslash-continued lines joined; comment lines dropped."""
    out, buf, first = [], "", None
    for i, raw in enumerate(text.splitlines(), 1):
        if not buf and raw.lstrip().startswith("#"):
            continue
        first = i if not buf else first
        stripped = raw.rstrip()
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
            continue
        if stripped.endswith("|") and not stripped.endswith("||"):
            buf += stripped + " "
            continue
        out.append((first, buf + raw))
        buf = ""
    if buf:
        out.append((first, buf))
    return out


def segments(line):
    """The commands after each `|` (not `||`), as word lists; None if the line can't be split."""
    lexer = shlex.shlex(line, posix=True, punctuation_chars="|&;()<>")
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        words = list(lexer)
    except ValueError:
        return None
    out, cur, after_pipe = [], [], False
    for w in words:
        if w == "|":
            if after_pipe:
                out.append(cur)
            cur, after_pipe = [], True
        elif re.fullmatch(r"[|&;()<>]+", w):
            if after_pipe:
                out.append(cur)
            cur, after_pipe = [], False
        else:
            cur.append(w)
    if after_pipe:
        out.append(cur)
    return out


def strip_end_blocks(program):
    """An awk program without its END { ... } blocks (braces balanced)."""
    out, i = [], 0
    for m in re.finditer(r"\bEND\s*\{", program):
        if m.start() < i:
            continue
        out.append(program[i:m.start()])
        depth, j = 1, m.end()
        while j < len(program) and depth:
            depth += {"{": 1, "}": -1}.get(program[j], 0)
            j += 1
        i = j
    out.append(program[i:])
    return "".join(out)


def stops_early(words):
    """Why the command `words` can stop before its input ends, or None."""
    while words and (words[0] in PREFIXES or re.fullmatch(r"\w+=.*", words[0])
                     or (words[0].startswith("-") and len(words) > 1)):
        words = words[1:]
    if not words:
        return None
    cmd, args = pathlib.PurePath(words[0]).name, words[1:]
    if cmd in ("head", "read"):
        return cmd
    if cmd in GREPS:
        for a in args:
            if a == "--":
                break
            if a.startswith("--") and a.split("=")[0] in GREP_EARLY_LONG:
                return f"{cmd} {a}"
            if re.fullmatch(r"-[A-Za-z][A-Za-z0-9]*", a) and GREP_EARLY_SHORT & set(re.match(r"[A-Za-z]+", a[1:]).group()):
                return f"{cmd} {a}"
        return None
    if cmd == "awk":
        # The program is the first word that isn't an option or an option's value (-v x=1, -F ,).
        rest, program = list(args), ""
        while rest:
            a = rest.pop(0)
            if a in ("-v", "-F", "-f"):
                rest = rest[1:]
            elif not a.startswith("-"):
                program = a
                break
        if re.search(r"\bexit\b", strip_end_blocks(program)):
            return "awk exit outside END"
        return None
    if cmd == "sed":
        scripts = [a for a in args if not a.startswith("-")][:1]
        scripts += [args[i + 1] for i, a in enumerate(args[:-1]) if a in ("-e", "--expression")]
        for sc in scripts:
            if re.search(r"(^|[;{}\s0-9$/])q(\s*$|[\s;}0-9])", sc):
                return "sed q"
        return None
    return None


def offenders(text):
    if "pipefail" not in text:
        return []
    found = []
    for n, line in logical_lines(text):
        for words in segments(line) or []:
            why = stops_early(words)
            if why:
                found.append((n, f"{why}: {line.strip()}"))
                break
    return found


class Scalar(str):
    """A YAML scalar with the file line of its first character of content."""

    def __new__(cls, value, line):
        s = super().__new__(cls, value)
        s.line = line
        return s


def unquote(v):
    """A quoted YAML scalar's value (`'it''s'`; in double quotes the common backslash escapes only);
    a plain scalar as written."""
    if len(v) >= 2 and v[0] == v[-1] == "'":
        return v[1:-1].replace("''", "'")
    if len(v) >= 2 and v[0] == v[-1] == '"':
        return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), v[1:-1])
    return v


def yaml_tree(text):
    """The block-style YAML subset GitHub workflows use: mappings, `- ` lists, block scalars
    (`|`, `>` and their chomping marks), and plain or quoted scalars continued on more-indented
    lines. Flow collections are kept as their text. Scalars are `Scalar`s carrying their line."""
    raw = text.splitlines()

    def indent(s):
        return len(s) - len(s.lstrip(" "))

    def skip(i):
        while i < len(raw) and (not raw[i].strip() or raw[i].lstrip().startswith("#")):
            i += 1
        return i

    def value(i, key_indent, rest):
        """The value written after `key:` on line i; returns (value, next line index)."""
        v = rest.strip()
        if re.fullmatch(r"[|>][-+0-9]*(\s+#.*)?", v):
            body, j, block_indent, first = [], i + 1, None, i + 2
            while j < len(raw):
                s = raw[j]
                if not s.strip():
                    body.append("")
                elif indent(s) <= key_indent:
                    break
                else:
                    if block_indent is None:
                        block_indent, first = indent(s), j + 1
                    body.append(s[block_indent:])
                j += 1
            while body and not body[-1]:
                body.pop()
            return Scalar("\n".join(body) + "\n", first), j
        if not (v.startswith("'") or v.startswith('"')):
            v = re.sub(r"\s+#.*$", "", v)
        parts, j = [v], i + 1
        while j < len(raw) and (not raw[j].strip() or indent(raw[j]) > key_indent):
            if raw[j].strip():
                parts.append(raw[j].strip())
            j += 1
        return Scalar(unquote(" ".join(parts)), i + 1), j

    def node(i, ind):
        if raw[i].lstrip().startswith("-") and raw[i].lstrip()[1:2] in ("", " "):
            return sequence(i, ind)
        return mapping(i, ind)

    def sequence(i, ind):
        items = []
        while True:
            i = skip(i)
            if i >= len(raw) or indent(raw[i]) != ind or not raw[i].lstrip().startswith("-"):
                return items, i
            after_dash = raw[i].lstrip()[1:]
            rest = after_dash.lstrip()
            column = ind + 1 + len(after_dash) - len(rest)
            if not rest:
                j = skip(i + 1)
                item, i = node(j, indent(raw[j])) if j < len(raw) and indent(raw[j]) > ind else (None, i + 1)
            elif re.match(r"""(?:"[^"]*"|'[^']*'|[^\s#'"][^:#]*?)\s*:(?:\s|$)""", rest):
                # A mapping whose first key sits on the dash's line: read it at the item's column.
                raw[i] = " " * column + rest
                item, i = mapping(i, column)
            else:
                item, i = value(i, ind, rest)
            items.append(item)

    def mapping(i, ind):
        out = {}
        while True:
            i = skip(i)
            if i >= len(raw) or indent(raw[i]) != ind or raw[i].lstrip().startswith("- "):
                return out, i
            m = re.match(r"""\s*("[^"]*"|'[^']*'|[^\s#'"][^:#]*?)\s*:(?:\s+(.*))?$""", raw[i])
            if not m:
                raise ValueError(f"line {i + 1}: not a mapping key: {raw[i]!r}")
            key, rest = m.group(1).strip("'\""), m.group(2) or ""
            if rest.strip() and not rest.lstrip().startswith("#"):
                out[key], i = value(i, ind, rest)
                continue
            j = skip(i + 1)
            if j < len(raw) and (indent(raw[j]) > ind or (indent(raw[j]) == ind and raw[j].lstrip().startswith("- "))):
                out[key], i = node(j, indent(raw[j]))
            else:
                out[key], i = None, i + 1

    i = skip(0)
    return node(i, indent(raw[i]))[0] if i < len(raw) else {}


# `-o pipefail` among a custom shell string's options (-eo, -euo ...); `+o pipefail` turns it off.
SETS_PIPEFAIL = re.compile(r"(?:^|\s)-[A-Za-z]*o\s+pipefail\b")


def default_shell(tree):
    defaults = tree.get("defaults") if isinstance(tree, dict) else None
    run = defaults.get("run") if isinstance(defaults, dict) else None
    return run.get("shell") if isinstance(run, dict) else None


def workflow_offenders(text):
    """Early-exit readers in the `run:` blocks of a workflow, as (file line, finding).

    A block runs under pipefail when its effective shell (the step's `shell`, else the job's
    `defaults.run.shell`, else the workflow's) is `bash`, which GitHub runs as
    `bash --noprofile --norc -eo pipefail {0}`, or a custom string that sets pipefail; with no
    shell set, GitHub runs `bash -e {0}` (pwsh on Windows), so only a block that sets pipefail
    itself counts, as in a script. Blocks for pwsh, powershell, cmd and python aren't shell."""
    tree = yaml_tree(text)
    found = []
    jobs = tree.get("jobs") if isinstance(tree, dict) else None
    for job in (jobs or {}).values():
        if not isinstance(job, dict):
            continue
        job_shell = default_shell(job) or default_shell(tree)
        windows = "windows" in str(job.get("runs-on") or "")
        for step in job.get("steps") or []:
            if not isinstance(step, dict) or not isinstance(step.get("run"), Scalar):
                continue
            shell = str(step.get("shell") or job_shell or "").strip()
            if shell:
                program = pathlib.PurePath(shell.split()[0]).name
                if program not in ("bash", "sh"):
                    continue
                under_pipefail = shell == "bash" or bool(SETS_PIPEFAIL.search(shell))
            else:
                if windows:
                    continue
                under_pipefail = False
            run = step["run"]
            prelude = "set -o pipefail\n" if under_pipefail else ""
            for n, why in offenders(prelude + run):
                found.append((run.line + n - 1 - prelude.count("\n"), why))
    return found


def bash(script):
    return subprocess.run(["bash", "-c", "set -euo pipefail\n" + script], capture_output=True, text=True, encoding="utf-8")


# ~2 MB on stdout, far more than a pipe holds; the match is on the first line. (Not python: it
# ignores SIGPIPE and exits 1, which would hide the 141.)
PRODUCER = "{ echo CONFIG_X=m; seq 1 300000; }"


class Scripts(unittest.TestCase):
    def test_no_tracked_pipefail_script_pipes_into_an_early_exit_reader(self):
        files = subprocess.run(["git", "ls-files", "*.sh", "*.bash"], cwd=REPO, capture_output=True, text=True, check=True, encoding="utf-8").stdout.split()
        self.assertTrue(files)
        found = [f"{f}:{i}: {line}" for f in files for i, line in offenders((REPO / f).read_text(errors="replace", encoding="utf-8"))]
        self.assertEqual(found, [], "early-exit reader in a pipefail pipeline:\n  " + "\n  ".join(found))

    def test_the_pattern_flags_each_form_and_passes_the_full_readers(self):
        bad = ["find . | sort | head -n 2", "x=$(lsof -t | head -1)", "zcat c.gz | grep -q '^A=m'",
               "cmd | grep -m1 x", "cmd | grep --quiet x", "cmd | awk 'NR==1 {print; exit}'", "cmd | sed '1q'",
               "cmd | grep -l x",
               # joined continuations, other greps, a quoted | before -q, END elsewhere, sed q forms, -L, read
               "find . |\n  sort |\n  head -n 2", "cmd \\\n  | head -1", "cmd | grep \\\n  -q x", "cmd | egrep -q x", "cmd | fgrep -q x",
               "cmd | rg -q x", "cmd | grep -E 'a|b' -q", "cmd | awk 'NR==1 {exit} END {print n}'",
               "cmd | sed '/x/{p;q}'", "cmd | sed 1q", "cmd | sed -n -e '2q'", "cmd | grep -L x", "cmd | read first",
               "cmd | stdbuf -oL head -1", "cmd | /usr/bin/grep -q x", "x=$(cmd | grep --max-count=1 x)"]
        good = ["find . | sort | sed -n '1,2p'", "cmd | awk '/x/ {found = 1} END {exit !found}'",
                "grep -m1 'saved' log | sed 's/.*: //'", "a || head -n 1 f", "cmd | tail -n +2 | wc -l",
                "cmd | grep -oE 'v[0-9]+' | cut -d' ' -f2", "# cmd | head -1",
                "cmd | grep -E 'head|q' | wc -l", "cmd | awk -v re='^x' '$0 ~ re {found = 1} END {exit !found}'",
                "cmd | sed 's/seq/x/'", "a || head -1", "cmd | grep -c x", "echo 'a | head -1'",
                "cmd | awk 'END { if (n) exit 1 }'"]
        for line in bad:
            self.assertTrue(offenders("set -o pipefail\n" + line), line)
        for line in good:
            self.assertFalse(offenders("set -o pipefail\n" + line), line)
        self.assertFalse(offenders("cmd | head -1"), "a script without pipefail isn't affected")


def workflow(steps, job_defaults="", workflow_defaults="", runs_on="ubuntu-latest"):
    """A one-job workflow with `steps` (YAML list items, indented for `steps:`)."""
    return (f"name: t\non: push\n{workflow_defaults}jobs:\n  build:\n    runs-on: {runs_on}\n"
            f"{job_defaults}    steps:\n{steps}")


# The #1007 step's check, without the step's own `set -o pipefail`: the shell alone decides.
TR_GREP_Q = ("          if ! tr -d '\\r' < \"$log\" | grep -qF \"Test \\\"x\\\" passed\"; then\n"
             "            exit 1\n          fi\n")
GREP_FILE = ("          if ! grep -qF \"Test \\\"x\\\" passed\" \"$log\"; then\n"
             "            exit 1\n          fi\n")


def run_step(body, shell=None):
    shell_line = f"        shell: {shell}\n" if shell else ""
    return f"      - name: check\n{shell_line}        run: |\n          log=\"$RUNNER_TEMP/x.log\"\n{body}"


class Workflows(unittest.TestCase):
    """`run:` blocks of .github/workflows/*.yml, under the step's effective shell.

    GitHub runs an explicit `shell: bash` (on the step, or as `defaults.run.shell` of the job or
    the workflow; the most specific wins) as `bash --noprofile --norc -eo pipefail {0}`, Git Bash
    on Windows too. With no shell set it runs `bash -e {0}` (Linux, macOS) or pwsh (Windows): no
    pipefail. So a block counts as under pipefail when its effective shell is `bash` or a custom
    string that sets pipefail, or when the block sets pipefail itself."""

    def test_no_tracked_workflow_run_block_pipes_into_an_early_exit_reader(self):
        files = subprocess.run(["git", "ls-files", ".github/workflows/*.yml", ".github/workflows/*.yaml"], cwd=REPO, capture_output=True, text=True, check=True, encoding="utf-8").stdout.split()
        self.assertTrue(files)
        trees = [yaml_tree((REPO / f).read_text(errors="replace", encoding="utf-8")) for f in files]
        bash_steps = [s for t in trees for j in (t.get("jobs") or {}).values() if isinstance(j, dict)
                      for s in j.get("steps") or [] if isinstance(s, dict) and s.get("shell") == "bash" and "run" in s]
        self.assertTrue(bash_steps, "no `shell: bash` run step parsed: the scan would pass on nothing")
        # Every `run:` key with a value in a file is a step the reader parsed: a shape it drops
        # (a list form, a quoting) would otherwise skip that step without a word. `run:` lines
        # inside a parsed run block (a heredoc writing YAML) are text, not keys.
        # Other `run` keys (a job output named run) count on both sides.
        run_key = re.compile(r"^[ \t]*(?:-[ \t]+)?run:[ \t]*\S", re.MULTILINE)

        def parsed_runs(node):
            if isinstance(node, dict):
                return [v for k, v in node.items() if k == "run" and isinstance(v, Scalar)] + \
                    [r for v in node.values() for r in parsed_runs(v)]
            if isinstance(node, list):
                return [r for v in node for r in parsed_runs(v)]
            return []

        for f, t in zip(files, trees):
            runs = parsed_runs(t)
            seen = len(run_key.findall((REPO / f).read_text(errors="replace", encoding="utf-8")))
            self.assertEqual(seen - sum(len(run_key.findall(r)) for r in runs), len(runs), f"{f}: `run:` keys seen vs parsed")
        found = [f"{f}:{i}: {line}" for f in files for i, line in workflow_offenders((REPO / f).read_text(errors="replace", encoding="utf-8"))]
        self.assertEqual(found, [], "early-exit reader in a pipefail run: block:\n  " + "\n  ".join(found))

    def test_the_1007_line_under_explicit_bash_is_a_finding_and_the_file_read_is_not(self):
        found = workflow_offenders(workflow(run_step(TR_GREP_Q, shell="bash")))
        self.assertEqual([n for n, _ in found], [11], found)
        self.assertIn("grep -qF", found[0][1])
        self.assertEqual(workflow_offenders(workflow(run_step(GREP_FILE, shell="bash"))), [])

    def test_the_default_shell_has_no_pipefail_unless_the_block_sets_it(self):
        self.assertEqual(workflow_offenders(workflow(run_step(TR_GREP_Q))), [])
        self.assertEqual(workflow_offenders(workflow(run_step(TR_GREP_Q), runs_on="windows-latest")), [])
        set_pipefail = "          set -o pipefail\n" + TR_GREP_Q
        self.assertEqual(len(workflow_offenders(workflow(run_step(set_pipefail)))), 1)

    def test_defaults_and_shells(self):
        bash_defaults = "    defaults:\n      run:\n        shell: bash\n"
        self.assertEqual(len(workflow_offenders(workflow(run_step(TR_GREP_Q), job_defaults=bash_defaults))), 1, "job defaults")
        self.assertEqual(len(workflow_offenders(workflow(run_step(TR_GREP_Q), workflow_defaults="defaults:\n  run:\n    shell: bash\n"))), 1, "workflow defaults")
        self.assertEqual(workflow_offenders(workflow(run_step(TR_GREP_Q, shell="sh"), job_defaults=bash_defaults)), [], "a step's sh overrides the job's bash")
        self.assertEqual(len(workflow_offenders(workflow(run_step(TR_GREP_Q, shell="bash -eo pipefail {0}")))), 1, "custom string with pipefail")
        self.assertEqual(workflow_offenders(workflow(run_step(TR_GREP_Q, shell="bash {0}"))), [], "custom string without pipefail")
        self.assertEqual(workflow_offenders(workflow(run_step(TR_GREP_Q, shell="pwsh"))), [], "pwsh")

    def test_quoted_and_other_scalar_and_list_forms(self):
        pipe = "          cmd | head -1\n"
        step = lambda shell, run=": |\n" + pipe, dash="-": f"      {dash} name: x\n        shell: {shell}\n        run{run}"
        for shell in ('"bash"', "'bash'", '"bash -eo pipefail {0}"'):
            self.assertEqual(len(workflow_offenders(workflow(step(shell)))), 1, f"shell: {shell}")
        self.assertEqual(workflow_offenders(workflow(step("bash +o pipefail {0}"))), [], "+o pipefail turns it off")
        self.assertEqual(workflow_offenders(workflow(step("bash -e +o pipefail {0}"))), [], "+o pipefail after -e")
        self.assertEqual(len(workflow_offenders(workflow(step("bash", run=': "cmd | head -1"\n')))), 1, "double-quoted run:")
        self.assertEqual(len(workflow_offenders(workflow(step("bash", run=": 'cmd | head -1'\n")))), 1, "single-quoted run:")
        self.assertEqual(len(workflow_offenders(workflow(step("bash", run=": >\n" + pipe)))), 1, "folded run: >")
        self.assertEqual(len(workflow_offenders(workflow(step("bash", run=": |2\n  " + pipe)))), 1, "|2 indentation indicator")
        self.assertEqual(len(workflow_offenders(workflow(step("bash", run=": |-\n" + pipe)))), 1, "|- chomping")
        spaced = "      -  name: x\n         shell: bash\n         run: |\n           cmd | head -1\n"
        self.assertEqual(len(workflow_offenders(workflow(spaced))), 1, "`-  key:` list item")

    def test_inline_run_and_other_keys(self):
        inline = "      - name: one line\n        shell: bash\n        run: cmd | head -1\n"
        self.assertEqual([n for n, _ in workflow_offenders(workflow(inline))], [9])
        after = ("      - uses: actions/checkout@v4\n        with:\n          fetch-depth: 0\n"
                 "      - run: |\n          echo ok\n        shell: bash\n"
                 "      - shell: bash\n        env:\n          X: '1'\n        run: |\n          find . | sort | head -n 2\n")
        self.assertEqual([n for n, _ in workflow_offenders(workflow(after))], [17], "shell before or after run:, env between")


class Idioms(unittest.TestCase):
    """The replacements hold under pipefail where the early readers fail."""

    def test_grep_q_fails_and_the_awk_reader_holds(self):
        self.assertEqual(bash(f"if {PRODUCER} | grep -q '^CONFIG_X=m'; then echo match; else echo miss; fi").stdout, "miss\n")
        for pattern, want in (("^CONFIG_X=m", "match\n"), ("^NOPE", "miss\n")):
            awk = "awk -v re='" + pattern + "' '$0 ~ re {found = 1} END {exit !found}'"
            self.assertEqual(bash(f"if {PRODUCER} | {awk}; then echo match; else echo miss; fi").stdout, want, pattern)

    def test_head_stops_the_script_and_sed_does_not(self):
        done = bash(f'x="$({PRODUCER} | head -n 1)"; echo "got $x"')
        self.assertEqual((done.returncode, done.stdout), (141, ""))
        done = bash(f'x="$({PRODUCER} | sed -n 1p)"; echo "got $x"')
        self.assertEqual((done.returncode, done.stdout), (0, "got CONFIG_X=m\n"))


if __name__ == "__main__":
    unittest.main()
