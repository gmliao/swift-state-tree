# Solutions

Reusable lessons from solved problems: a bug class, a trap in Swift or the toolchain, a measurement pitfall, a testing practice. Each entry says what went wrong, why, how it was fixed, and the rule that prevents it next time.

This isn't a plan (those go in [`../plans/`](../plans/README.md)) or a design document, and it doesn't replace `docs/`. An entry records how a problem was understood when it was solved; the code is the source of truth.

## Before designing a fix

Search here first. The same bug class tends to come back at a new site.

```bash
grep -l -i '<symptom or keyword>' Notes/solutions/*.md
grep -l -i -x '  - <tag>' Notes/solutions/*.md   # by tag (also matches a related: entry)
```

Or list the entries: see [Index](#index).

## When to add an entry

- A fix whose cause could recur elsewhere (a pattern, not a one-off typo).
- A trap that cost more than one attempt to find.
- A review finding that names a rule others should follow.
- A measurement result that turned out to be an artifact of the method or the tool.

Add the entry in the same PR or commit as the fix when you can. Set its `title:` (the index text); adding the file is all it takes. The pre-push check fails on malformed front matter.

## Format

One problem per file, named `YYYY-MM-DD-<slug>.md`, dated when the lesson was established (usually the fix's merge date).

```yaml
---
title: "<the index text: one line, double-quoted, no |>"
module: <module or area, e.g. SwiftStateTreeTransport>
date: YYYY-MM-DD
problem_type: bug_class | gotcha | performance_collapse | measurement_pitfall | testing_practice
component: <subsystem, e.g. outbound-send-path>
symptoms:
  - "<what you would see, in the words you'd search for>"
root_cause: <snake_case summary>
resolution_type: design_rule | architectural_fix | code_fix | design_change | established_pattern | tool_fix_and_method_rule
severity: low | medium | high
tags:
  - <keyword>
related:
  - "#<issue or PR>"
---
```

Body sections: **Problem**, **Symptoms** (optional when the frontmatter covers them), **Root cause**, **Fix**, **Prevention** (the rule to apply next time, and how a test pins it). English, concise; link the code path, the plan in `Notes/plans/` and the `deep-research/` topic where one exists. Cite commits that are on `main`; for squashed PRs, cite the PR and its merge commit.

## Index

The list isn't committed, so that two pull requests that each add a lesson don't conflict (#1772). Print it from the entries' front matter, newest first:

```bash
scripts/solutions-index.py            # every entry
scripts/solutions-index.py timeout    # entries with "timeout" in the title or a tag
scripts/solutions-index.py lost wakeup  # entries with both words
```

`scripts/solutions-index.py --check` (in pre-push and CI) fails on a malformed entry.
