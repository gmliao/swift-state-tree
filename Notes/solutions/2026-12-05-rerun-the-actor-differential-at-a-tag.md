---
title: "Rerun the actor-against-core differential at a tag after the actor is deleted"
module: SwiftStateTree
date: 2026-12-05
problem_type: testing_practice
component: keeper-core-differential
symptoms:
  - "a question about how the actor keeper behaved, after K2-3 deleted it"
  - "KeeperCoreDifferentialTests no longer compares two keepers: its cases are core-only"
  - "looking for the actor path or LandKeeperTesting.path, which no longer exist"
root_cause: reference_implementation_deleted_by_design
resolution_type: established_pattern
severity: low
tags:
  - testing
  - differential
  - turn-core
  - actor-keeper
  - reproducibility
related:
  - "#700"
  - "#135"
---

## Problem

Through K2-2 the live keeper had two implementations: the actor path and the turn core. `KeeperCoreDifferentialTests` ran every case on both and compared them. K2-3 deleted the actor's live path, so that comparison has no reference any more. The suite now holds core-only cases.

## Root cause

This was decided, not lost (decision B, #135, in `Notes/plans/2026-12-04-k2-3-delete-the-actor-path.md`). A moved copy or an `#if` would keep a second keeper compiling and drifting. A tag keeps the comparison runnable at the commit where it last ran.

## Fix

`actor-reference-final` is an annotated tag on main's last commit with the actor keeper and the differential suites: the parent of K2-3's squash commit. It is created right after K2-3 merges:

```bash
git tag -a actor-reference-final <K2-3 merge commit>^ -m "Last commit with the actor keeper and the differential suites"
git show actor-reference-final:Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift >/dev/null   # the file exists at the tag
git push origin actor-reference-final
```

To rerun the comparison:

```bash
git checkout actor-reference-final
swift test --filter KeeperCoreDifferentialTests
```

The suites are meant to pass at the tag on CI's pinned toolchain (`swift:6.4.3-noble`): the tagged commit is main's last CI-green head before K2-3's squash. Confirm that run before relying on it. Run them in a container from that image for a like-for-like result. A newer toolchain may need source changes, which belong on a scratch branch, never on main.

## Prevention

- When a reference implementation is deleted by design, tag the last commit that has it and record the rerun command in the same change. Don't keep a dormant copy.
- #555's NIO golden harness is not covered by this entry. It stays and runs on the core; its goldens were not re-recorded.
