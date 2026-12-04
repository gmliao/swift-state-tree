#!/usr/bin/env python3
"""Refuses a shell command that opens a pull request that isn't a draft.

Pull requests open as drafts: a draft runs only the cheap checks, and `gh pr ready` after
Review's GO starts the full CI once, on the head that will merge (CLAUDE.md, Git Conventions).
This is the check an agent session's PreToolUse hook on its Bash tool runs (the snippet is in
CLAUDE.md, Local setup): it reads the hook's JSON on stdin and exits 2, with the reason on stderr,
when the command runs `gh pr create` or `gh pr new` without `--draft` (or `-d`). Anything else
exits 0.

How a command is read:
- It is split into simple commands at `;`, `&&`, `||`, `|`, `&`, parentheses and new lines.
- `$( ... )` and backquoted substitutions, outside single quotes, are read as commands of their
  own, also inside double quotes and unquoted here-documents.
- Text in single quotes, in double quotes outside a substitution, and in quoted here-documents
  (`<<'EOF'`, `<<"EOF"`) is data: `--body '--draft'` or `--title --draft` isn't the flag.
- Leading `NAME=value` assignments and the wrappers `env`, `command`, `exec`, `time`, `nohup`,
  `nice` are skipped; `bash -c`, `sh -c`, `zsh -c` (and `-lc`, ...) read their command string.
- A gh flag that takes a value consumes the next word (or `--flag=value`), short flags may be
  clustered (`-dw` is draft and web), `--draft=false` isn't a draft, and `--` ends the flags.
- Inside `$( ... )` a here-document's body is skipped to its terminator line, as bash parses a
  command substitution: `--body "$(cat <<'EOF' ... EOF)"` with an apostrophe or a lone
  parenthesis in the body reads fine. A delimiter is any word with quote removal (`<<'END-BODY'`,
  `<<\\EOF`, `<<"X"`); `<<<` is a here-string. A `#` at a word's start, outside quotes, comments
  out the rest of the line.
- Reserved words before a command (`if`, `then`, `else`, `while`, `until`, `do`, `!`, `{`) are
  skipped like the wrappers, and the last `--draft` / `--draft=false` wins.
- A command it can't read (an unbalanced quote or substitution) is refused when it contains
  `gh pr create` or `gh pr new`: fail closed. Any other unreadable command passes: it can't open
  a pull request. Input that isn't the hook's JSON is refused.

Known limitations (not caught):
- a pull request opened another way: `gh api` (POST .../pulls), the GitHub web page, another
  client or wrapper (an alias, a function, a script file that runs gh, `xargs gh ...`, `eval`);
- a command assembled at run time (`$cmd`, `${GH:-gh}`, a variable holding the flags);
- a create spelled with quotes (`gh "pr" create`, `g\\h pr create`) in a command the reader
  can't parse: the fail-closed match looks for the plain words, so that command passes;
- a human at a terminal, whose commands don't go through the hook.

Usage: scripts/check-draft-pr.py < hook-input.json
       scripts/check-draft-pr.py --command '<shell command>'
       scripts/check-draft-pr.py --self-test
"""
import json
import os
import re
import shlex
import subprocess
import sys

BLOCK = ("Open pull requests as drafts: add --draft to `gh pr create` (Review reads the draft; "
         "`gh pr ready` after its GO starts the full CI).")

# gh pr create flags that take a value (gh 2.x): the next word is the value, not a flag.
VALUE_FLAGS_LONG = {"--title", "--body", "--body-file", "--base", "--head", "--label", "--assignee",
                    "--reviewer", "--milestone", "--project", "--template", "--repo", "--recover"}
VALUE_FLAGS_SHORT = set("tbFBHlarmpTR")
# Reserved words that can precede a command (`if gh pr create ...; then`, `! gh ...`).
KEYWORDS = {"if", "then", "elif", "else", "while", "until", "do", "!", "{"}
WRAPPERS = {"env", "command", "exec", "time", "nohup", "nice"}
SHELLS = {"bash", "sh", "zsh", "dash"}
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=.*", re.S)


CREATE = re.compile(r"\bgh\s+pr\s+(?:create|new)\b")


class Unreadable(Exception):
    pass


HEREDOC = re.compile(r"""<<(-?)[ \t]*((?:'[^'\n]*'|"[^"\n]*"|\\.|[^\s;&|()<>'"\\])+)""")
COMMENT_AFTER = set(" \t\n;&|()<>")


def heredoc_at(text, i):
    """(end, word, quoted, strip_tabs) for a here-document operator at `i`, or None.

    The delimiter is any word, with quote removal (POSIX 2.7.4): `<<'END-BODY'`, `<<\\EOF` and
    `<<"X"` are delimiters too, and any quoting makes the body literal. `<<<` is a here-string."""
    if text.startswith("<<<", i) or (i > 0 and text[i - 1] == "<"):
        return None
    m = HEREDOC.match(text, i)
    if not m:
        return None
    raw = m.group(2)
    quoted = any(c in raw for c in "'\"\\")
    word = re.sub(r"""'([^']*)'|"([^"]*)"|\\(.)""", lambda x: next(g for g in x.groups() if g is not None), raw)
    return m.end(), word, quoted, m.group(1) == "-"


def comment_at(text, i):
    """Whether a `#` at `i`, outside quotes, starts a comment: it does at a word's start."""
    return text[i] == "#" and (i == 0 or text[i - 1] in COMMENT_AFTER)


def comment_end(text, i):
    """The index of the new line that ends the comment starting at `i` (or the text's end)."""
    nl = text.find("\n", i)
    return len(text) if nl < 0 else nl


def heredoc_body_end(text, i, word, strip_tabs):
    """The index just past the terminator line of a here-document whose body starts at `i`."""
    while i < len(text):
        nl = text.find("\n", i)
        line = text[i:] if nl < 0 else text[i:nl]
        i = len(text) if nl < 0 else nl + 1
        if (line.lstrip("\t") if strip_tabs else line) == word:
            return i
    raise Unreadable(f"an unterminated here-document ({word})")


def substitution_end(text, start):
    """The index just past the `)` closing the `$(` whose `(` is at `start`.

    As bash parses a command substitution (parse_comsub): quotes, nested parentheses and
    here-documents. A `<<WORD`, `<<'WORD'` or `<<-WORD` outside quotes is recorded, and at the
    next new line its body is skipped up to the terminator line, so an apostrophe or a lone
    parenthesis in the body counts for nothing."""
    depth, i, quote, pending = 1, start + 1, None, []
    while i < len(text):
        c = text[i]
        if quote == "'":
            if c == "'":
                quote = None
        elif quote == '"':
            if c == "\\":
                i += 1
            elif c == '"':
                quote = None
        elif c == "\\":
            i += 1
        elif c in "'\"":
            quote = c
        elif c == "<" and heredoc_at(text, i):
            end, word, _, strip_tabs = heredoc_at(text, i)
            pending.append((word, strip_tabs))
            i = end
            continue
        elif comment_at(text, i):
            i = comment_end(text, i)
            continue
        elif c == "\n" and pending:
            i += 1
            for word, strip_tabs in pending:
                i = heredoc_body_end(text, i, word, strip_tabs)
            pending = []
            continue
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise Unreadable("an unclosed $(")


def split_out(text):
    """(text with substitutions and here-document bodies replaced, [nested commands]).

    Walks the text once, tracking quotes. A `$(...)` or backquoted substitution outside single
    quotes becomes a nested command and a placeholder word; a here-document's body is dropped
    (quoted) or scanned for substitutions only (unquoted); a new line outside quotes becomes `;`."""
    out, nested, i, quote = [], [], 0, None
    pending_heredocs = []
    while i < len(text):
        c = text[i]
        if quote == "'":
            out.append(c)
            if c == "'":
                quote = None
            i += 1
            continue
        if c == "\\" and i + 1 < len(text):
            out.append(text[i:i + 2])
            i += 2
            continue
        if c == "$" and text[i + 1:i + 2] == "(" and text[i + 2:i + 3] != "(":
            end = substitution_end(text, i + 1)
            nested.append(text[i + 2:end - 1])
            out.append("__SUBST__")
            i = end
            continue
        if c == "`":
            end = text.find("`", i + 1)
            if end < 0:
                raise Unreadable("an unclosed backquote")
            nested.append(text[i + 1:end])
            out.append("__SUBST__")
            i = end + 1
            continue
        if quote == '"':
            out.append(c)
            if c == '"':
                quote = None
            i += 1
            continue
        if c in "'\"":
            quote = c
            out.append(c)
            i += 1
            continue
        heredoc = heredoc_at(text, i) if c == "<" else None
        if heredoc:
            end, word, quoted, strip_tabs = heredoc
            pending_heredocs.append((word, quoted, strip_tabs))
            out.append(" ")
            i = end
            continue
        if comment_at(text, i):
            i = comment_end(text, i)
            continue
        if c == "\n":
            out.append(" ; ")
            i += 1
            # The bodies of the here-documents opened on the line just ended.
            for word, quoted, strip_tabs in pending_heredocs:
                body = []
                while i <= len(text):
                    nl = text.find("\n", i)
                    line = text[i:] if nl < 0 else text[i:nl]
                    i = len(text) + 1 if nl < 0 else nl + 1
                    if (line.lstrip("\t") if strip_tabs else line) == word:
                        break
                    body.append(line)
                else:
                    raise Unreadable(f"an unterminated here-document ({word})")
                if not quoted:
                    _, more = split_out_body("\n".join(body))
                    nested.extend(more)
            pending_heredocs = []
            i = min(i, len(text))
            continue
        out.append(c)
        i += 1
    if quote:
        raise Unreadable("an unbalanced quote")
    if pending_heredocs:
        raise Unreadable("a here-document with no body")
    return "".join(out), nested


def split_out_body(body):
    """An unquoted here-document's body: only its substitutions run."""
    nested, i = [], 0
    while i < len(body):
        if body[i] == "\\":
            i += 2
            continue
        if body.startswith("$(", i) and not body.startswith("$((", i):
            end = substitution_end(body, i + 1)
            nested.append(body[i + 2:end - 1])
            i = end
            continue
        if body[i] == "`":
            end = body.find("`", i + 1)
            if end < 0:
                raise Unreadable("an unclosed backquote")
            nested.append(body[i + 1:end])
            i = end + 1
            continue
        i += 1
    return body, nested


def simple_commands(text):
    """Word lists of the simple commands in `text`, nested ones included."""
    flat, nested = split_out(text)
    lexer = shlex.shlex(flat, posix=True, punctuation_chars=";&|()<>")
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        words = list(lexer)
    except ValueError as error:
        raise Unreadable(str(error))
    commands, current = [], []
    for w in words:
        if re.fullmatch(r"[;&|()<>]+", w):
            if current:
                commands.append(current)
            current = []
        else:
            current.append(w)
    if current:
        commands.append(current)
    for inner in nested:
        commands.extend(simple_commands(inner))
    return commands


def refusal(words):
    """Why the simple command `words` opens a non-draft pull request, or None."""
    allowed = False
    while words:
        head = words[0]
        if ASSIGNMENT.fullmatch(head):
            allowed = allowed or head == "ALLOW_READY_PR=1"
            words = words[1:]
        elif head in KEYWORDS:
            words = words[1:]
        elif head in WRAPPERS:
            words = words[1:]
            while words and (words[0].startswith("-") or (head == "env" and ASSIGNMENT.fullmatch(words[0]))):
                if head == "env" and words[0] == "ALLOW_READY_PR=1":
                    allowed = True
                words = words[1:]
        else:
            break
    if not words:
        return None
    name = words[0].rsplit("/", 1)[-1].removesuffix(".exe")
    if name in SHELLS:
        for k, w in enumerate(words[1:], 1):
            if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", w):
                if k + 1 < len(words):
                    for cmd in simple_commands(words[k + 1]):
                        why = refusal(cmd)
                        if why:
                            return why
                return None
        return None
    if name != "gh" or words[1:3] not in (["pr", "create"], ["pr", "new"]):
        return None
    if allowed:
        return None
    args, k, draft = words[3:], 0, False
    while k < len(args):
        a = args[k]
        if a == "--":
            break
        if a.startswith("--"):
            flag, eq, value = a.partition("=")
            if flag == "--draft":
                # The last --draft wins, as gh's flag parsing reads it.
                draft = not eq or value.lower() in ("true", "1", "t")
            elif flag in VALUE_FLAGS_LONG and not eq:
                k += 1
        elif a.startswith("-") and len(a) > 1:
            for j, letter in enumerate(a[1:]):
                if letter == "d":
                    draft = True
                if letter in VALUE_FLAGS_SHORT:
                    if j == len(a) - 2:
                        k += 1
                    break
        k += 1
    return None if draft else BLOCK


def check(command):
    """The refusal for a whole shell command, or None."""
    try:
        commands = simple_commands(command)
    except Unreadable as error:
        if CREATE.search(command):
            return f"Couldn't read this command ({error}), and it may open a pull request. " + BLOCK
        return None
    for words in commands:
        why = refusal(words)
        if why:
            return why
    return None


CASES = [
    # (command, refused)
    ("gh pr create --draft --title T --body B", False),
    ("gh pr create -d -t T", False),
    ("gh pr create -dw", False),
    ("gh pr create --draft=true", False),
    ("gh pr create --title T --body B", True),
    ("gh pr new -t T", True),
    ("gh pr create --draft=false -t T", True),
    ("gh pr create --body '--draft' -t T", True),
    ("gh pr create --title --draft", True),
    ("gh pr create -t -d", True),
    ("gh pr create -- --draft", True),
    ("gh pr ready 12", False),
    ("gh pr view 12 --json isDraft", False),
    ("echo 'gh pr create'", False),
    ('echo "gh pr create"', False),
    ("git status && gh pr create -t T", True),
    ("git push || gh pr create -t T; echo done", True),
    ("true | gh pr create -t T", True),
    ("(cd x && gh pr create -t T)", True),
    ("url=$(gh pr create -t T)", True),
    ('echo "$(gh pr create -t T)"', True),
    ("echo `gh pr create -t T`", True),
    ("url=$(gh pr create --draft -t T)", False),
    ("GH_TOKEN=x gh pr create -t T", True),
    ("env GH_TOKEN=x gh pr create -t T", True),
    ("command gh pr create -t T", True),
    ("/usr/bin/gh pr create -t T", True),
    ("gh.exe pr create -t T", True),
    ("bash -c 'gh pr create -t T'", True),
    ("bash -lc 'cd x && gh pr create -t T'", True),
    ("bash -c 'gh pr create --draft -t T'", False),
    ("cat <<'EOF'\ngh pr create -t T\nEOF", False),
    ("gh pr create --draft --body-file - <<'EOF'\nUse gh pr create here.\nEOF", False),
    ("gh pr create --body-file - <<'EOF'\n--draft\nEOF", True),
    ("cat <<EOF\n$(gh pr create -t T)\nEOF", True),
    ("cat <<EOF\ngh pr create -t T\nEOF", False),
    ("ALLOW_READY_PR=1 gh pr create -t T", False),
    ("env ALLOW_READY_PR=1 gh pr create -t T", False),
    ("ALLOW_READY_PR=1 true && gh pr create -t T", True),
    ("ALLOW_READY_PR=0 gh pr create -t T", True),
    ("gh pr create -t 'unbalanced", True),
    ("echo 'unbalanced", False),
    ("gh pr create -t T $(echo unclosed", True),
    ("gh issue create -t T", False),
    ("gh pr create --web", True),
    ("gh pr create\n", True),
    # Review's probes (#1034): a here-document inside $( ) with an apostrophe or a lone paren.
    ("gh pr create --draft --title x --body \"$(cat <<'EOF'\nIt doesn't break.\nEOF\n)\"", False),
    ("gh pr create --draft --title x --body \"$(cat <<'EOF'\nFixes a race (see #1022.\nEOF\n)\"", False),
    ("gh pr comment 5 --body \"$(cat <<'EOF'\nCan't repro.\nEOF\n)\"", False),
    ("gh pr review 5 --comment --body \"$(cat <<'EOF'\nIt's fine.\nEOF\n)\"", False),
    # Our own shapes: issue create, unquoted and <<- here-documents, a create without --draft.
    ("gh issue create --title x --body \"$(cat <<'EOF'\nWe don't know (yet.\nEOF\n)\"", False),
    ("gh pr comment 5 --body \"$(cat <<EOF\nIt's done (see above.\nEOF\n)\"", False),
    ("gh pr create --draft -t x -b \"$(cat <<-'EOF'\n\tIt's tabbed.\n\tEOF\n)\"", False),
    ("gh pr create -t x --body \"$(cat <<'EOF'\nIt doesn't say draft.\nEOF\n)\"", True),
    ("gh pr create -t x --body \"$(cat <<'EOF'\n--draft\nEOF\n)\"", True),
    # Fail closed only where a create was seen.
    ("gh pr view 5 $(echo unclosed", False),
    ("gh pr comment 5 --body 'unbalanced", False),
    # Shell keywords before the command.
    ("if gh pr create -t x; then echo ok; fi", True),
    ("if gh pr create --draft -t x; then echo ok; fi", False),
    ("while true; do gh pr create -t x; done", True),
    ("until gh pr create -t x; do sleep 1; done", True),
    ("! gh pr create -t x", True),
    ("{ gh pr create -t x; }", True),
    ("if true; then gh pr create -t x; else echo no; fi", True),
    # A delimiter is any word, quotes removed (POSIX 2.7.4); `<<<` is a here-string.
    ("gh pr create --draft -t x --body \"$(cat <<'END-BODY'\nIt's here (see #1.\nEND-BODY\n)\"", False),
    ("gh pr create --draft -t x --body \"$(cat <<\\EOF\nIt's here.\nEOF\n)\"", False),
    ("gh pr create --draft -t x --body \"$(cat <<\"X\"\nIt's (here.\nX\n)\"", False),
    ("cat <<<EOF\ngh pr create -t x\nEOF", True),
    # A comment at a word's start ends the command.
    ("git show # gh pr create (it's broken", False),
    ("gh pr create -t x # add --draft later", True),
    ("echo a#b && gh pr create -t x", True),
    # The last --draft wins.
    ("gh pr create --draft --draft=false -t x", True),
    ("gh pr create --draft=false --draft -t x", False),
    ("gh pr create -d --draft=false -t x", True),
]


def self_test():
    failed = 0
    for command, refused in CASES:
        got = check(command) is not None
        ok = got == refused
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {'refused' if refused else 'allowed'}: {command!r}" + ("" if ok else f" (got {'refused' if got else 'allowed'})"))
    if BLOCK.find("ALLOW_READY_PR") >= 0:
        print("FAIL the refusal message names the override")
        failed += 1
    # The hook input arrives as UTF-8 JSON whatever the locale. Under a locale that isn't UTF-8
    # (cp950 on a Traditional Chinese Windows) a text-mode read decoded U+2026 (E2 80 A6) as a
    # cp950 pair that took the quote after it, and every such command was refused as unreadable.
    # Replay it through the stdin path in a child forced to cp950 (no -I: -I ignores the variable).
    body = 'gh pr create --draft --title t --body "see …" --base main'
    stdin_cases = [
        ("UTF-8, U+2026 before a quote, --draft", body, "utf-8", 0),
        ("UTF-8, U+2026 before a quote, no --draft", body.replace("--draft ", ""), "utf-8", 2),
        ("UTF-16, --draft", body, "utf-16", 0),
    ]
    for name, command, encoding, want in stdin_cases:
        data = json.dumps({"tool_input": {"command": command}}, ensure_ascii=False).encode(encoding)
        env = dict(os.environ, PYTHONIOENCODING="cp950", PYTHONUTF8="0")
        child = subprocess.run([sys.executable, os.path.abspath(__file__)], input=data, capture_output=True, env=env)
        err = child.stderr.decode("utf-8", "replace")
        ok = child.returncode == want and "couldn't read" not in err
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} stdin under cp950: {name}: rc {child.returncode}"
              + ("" if ok else f" (want {want}): {err[:160]}"))
    total = len(CASES) + len(stdin_cases)
    print(f"check-draft-pr: {total - failed} of {total} cases ok")
    return failed


def main(argv):
    if argv[:1] == ["--self-test"]:
        return 1 if self_test() else 0
    if argv[:1] == ["--command"] and len(argv) == 2:
        command = argv[1]
    elif not argv:
        try:
            # As bytes: json.load detects UTF-8, 16 and 32, whatever the locale (a text-mode
            # read under cp950 misread UTF-8 and refused the command as unreadable).
            data = json.load(sys.stdin.buffer)
            command = data["tool_input"]["command"]
            if not isinstance(command, str):
                raise TypeError("command isn't a string")
        except (ValueError, KeyError, TypeError) as error:
            print(f"check-draft-pr: couldn't read the hook input ({error}). " + BLOCK, file=sys.stderr)
            return 2
    else:
        print("usage: check-draft-pr.py [--self-test | --command '<shell command>'] < hook-input.json", file=sys.stderr)
        return 64
    why = check(command)
    if why:
        print(why, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
