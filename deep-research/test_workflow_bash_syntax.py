#!/usr/bin/env python3
"""Every workflow `run:` block that GitHub runs with bash parses (`bash -n`).

A YAML parse of a workflow says nothing about the shell inside its `run:` blocks. A quote that
closes early (`grep -qF "✔ Test "A name" with 4 test cases passed"`) parses as YAML, passes
ShellCheck's file list (which holds scripts, not workflows), and fails only when the step runs:
#1094's first head had four such blocks, and every job that reached them would have failed.

Which blocks: the same effective-shell rule as `test_pipefail_readers.workflow_offenders`. A step's
`shell`, else the job's `defaults.run.shell`, else the workflow's; a shell whose program is `bash`
or `sh` is checked, and so is a step with no shell on a non-Windows runner (GitHub runs it as
`bash -e {0}`). pwsh, powershell, cmd and python blocks, and no-shell steps on Windows (pwsh
there), are skipped. Every block is checked with `bash -n`: an `sh` block that bash accepts and
dash refuses would pass.

`${{ ... }}` expressions are left as written: GitHub substitutes them before the shell runs, and
`bash -n` doesn't expand them, so they parse as text. Known gaps: those of the workflow reader in
`test_pipefail_readers.py` (YAML anchors, flow collections spanning lines, a `shell:` given as an
expression), and shell run by an action (`uses:`). A `runs-on:` given as an expression
(`${{ matrix.os }}`) isn't read as Windows, so a no-shell step there is checked as bash: a pwsh
block in such a job most likely fails this test loudly (pwsh is rarely valid bash) instead of
passing silently, and the fix is an explicit `shell: pwsh` on the step.

Run: python3 test_workflow_bash_syntax.py (standard library only; needs git and bash).
"""
import pathlib
import re
import subprocess
import sys
import unittest

# The workflow reader lives beside this file; `python3 -I` leaves the script's directory off the path.
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from test_pipefail_readers import REPO, Scalar, default_shell, yaml_tree  # noqa: E402

BASH_LINE = re.compile(r"line (\d+):")


def bash_blocks(text):
    """The `run:` blocks of a workflow that GitHub runs with bash or sh, as `Scalar`s."""
    tree = yaml_tree(text)
    jobs = tree.get("jobs") if isinstance(tree, dict) else None
    blocks = []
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
                if pathlib.PurePath(shell.split()[0]).name not in ("bash", "sh"):
                    continue
            elif windows:
                continue
            blocks.append(step["run"])
    return blocks


def syntax_errors(text):
    """`bash -n` errors in a workflow's bash blocks, as (file line, message)."""
    found = []
    for block in bash_blocks(text):
        result = subprocess.run(["bash", "-n"], input=str(block), capture_output=True, text=True, encoding="utf-8")
        if result.returncode == 0:
            continue
        message = result.stderr.strip() or f"bash -n exited {result.returncode}"
        m = BASH_LINE.search(message)
        line = block.line + int(m.group(1)) - 1 if m else block.line
        found.append((line, message.splitlines()[0]))
    return found


def workflow(steps, runs_on="ubuntu-latest", job_defaults=""):
    """A one-job workflow with `steps` (YAML list items, indented for `steps:`)."""
    return f"name: t\non: push\njobs:\n  build:\n    runs-on: {runs_on}\n{job_defaults}    steps:\n{steps}"


# #1094's first head: the name's own quotes close the grep pattern early.
BROKEN = ('      - name: check\n        shell: bash\n        run: |\n'
          '          log="$RUNNER_TEMP/x.log"\n'
          '          if ! grep -qF "✔ Test "A timer started beside a chain stops it before the chain\'s cap" with 4 test cases passed" "$log"; then\n'
          '            exit 1\n          fi\n')
# The fix: the name in a variable, its quotes escaped in the pattern.
FIXED = ('      - name: check\n        shell: bash\n        run: |\n'
         '          log="$RUNNER_TEMP/x.log"\n'
         '          name="A timer started beside a chain stops it before the chain\'s cap"\n'
         '          if ! grep -qF "Test \\"$name\\" with 4 test cases passed" "$log"; then\n'
         '            exit 1\n          fi\n')


class Workflows(unittest.TestCase):
    def test_every_tracked_workflow_bash_block_parses(self):
        files = subprocess.run(["git", "ls-files", ".github/workflows/*.yml", ".github/workflows/*.yaml"], cwd=REPO, capture_output=True, text=True, check=True, encoding="utf-8").stdout.split()
        self.assertTrue(files)
        blocks = 0
        found = []
        for f in files:
            text = (REPO / f).read_text(errors="replace", encoding="utf-8")
            blocks += len(bash_blocks(text))
            found += [f"{f}:{line}: {message}" for line, message in syntax_errors(text)]
        self.assertTrue(blocks, "no bash run block parsed: the check would pass on nothing")
        self.assertEqual(found, [], "a workflow run block that bash can't parse:\n  " + "\n  ".join(found))

    def test_the_broken_quoting_fails_and_its_fix_passes(self):
        errors = syntax_errors(workflow(BROKEN))
        self.assertEqual(len(errors), 1, errors)
        line, message = errors[0]
        # Here the apostrophe in "chain's" opens a quote that never closes; in a longer block a
        # later `(` is reported instead ("syntax error near unexpected token").
        self.assertRegex(message, "syntax error|unexpected EOF")
        # The workflow's lines: 1-5 the header, 6 `steps:`'s first item, 9 the block's first line.
        self.assertGreaterEqual(line, 9)
        self.assertEqual(syntax_errors(workflow(FIXED)), [])

    def test_which_blocks_are_checked(self):
        bad = "          if then\n"

        def step(shell=None):
            shell_line = f"        shell: {shell}\n" if shell else ""
            return f"      - name: s\n{shell_line}        run: |\n{bad}"

        # bash, a custom bash string, sh, and no shell off Windows: checked.
        for shell in ("bash", "bash -eo pipefail {0}", "sh", None):
            self.assertEqual(len(syntax_errors(workflow(step(shell)))), 1, shell)
        self.assertEqual(len(syntax_errors(workflow(step(), job_defaults="    defaults:\n      run:\n        shell: bash\n"))), 1)
        # pwsh, python, and no shell on Windows (pwsh there): skipped.
        for shell in ("pwsh", "python"):
            self.assertEqual(syntax_errors(workflow(step(shell))), [], shell)
        self.assertEqual(syntax_errors(workflow(step(), runs_on="windows-latest")), [])
        self.assertEqual(len(syntax_errors(workflow(step("bash"), runs_on="windows-latest"))), 1)

    def test_expressions_parse_as_text(self):
        steps = ('      - name: s\n        shell: bash\n        run: |\n'
                 '          echo "${{ github.sha }}" ${{ matrix.os }}\n'
                 '          if [ "${{ steps.build.outcome }}" = success ]; then echo ok; fi\n')
        self.assertEqual(syntax_errors(workflow(steps)), [])


if __name__ == "__main__":
    unittest.main()
