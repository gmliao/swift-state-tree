---
title: "Releasing an object isn't closing its file: a test that deletes a directory must await the close"
module: SwiftStateTree, tests
date: 2026-12-09
problem_type: testing_practice
component: reevaluation-recorder
symptoms:
  - "A test's spool directory removal fails once in a few runs on Windows with NSCocoaErrorDomain Code=513 and Win32Error(code: 5)"
  - "The same removal fails with file-not-found (Code=4, Win32Error(code: 2)) on the file the recorder was about to delete"
  - "The test passes every time on macOS and Linux, and the suite alone rarely reproduces it"
root_cause: file_handle_open_until_async_discard
resolution_type: test_support_api
severity: low
tags:
  - testing
  - windows
  - ntfs
  - file-handle
  - recorder
  - cleanup
related:
  - "#971"
  - "#669"
  - "#910"
---

# Releasing an object isn't closing its file: a test that deletes a directory must await the close

## Problem
A test that never saves its `ReevaluationRecorder` leaves the spool file open. The recorder's `deinit` discards the file with `writer.discard()`, which closes and unlinks it later on the writer's queue and does not wait. A test that removes its spool directory right after releasing the recorder races that close.

POSIX unlinks a file that is open, so macOS and Linux never fail. NTFS refuses to delete a file whose open handle lacks `FILE_SHARE_DELETE`: the removal fails with access denied (Win32 error 5, #971). When the discard's unlink lands in the middle of the removal instead, the removal stops on a file it no longer finds (file-not-found, the #669 variant). Both are the same race.

## Evidence
A throwaway stress test (create an unsaved recorder, record one tick, release it, remove the directory at once, 300 times per run) failed 12–31 of 300 per run with the old pattern: about 99 % file-not-found, and access denied in the rest. With `discardSpoolForTesting()` before the removal it failed 0 of 1500. The record-log suites' own 30× and 40× (under 12 CPU burners) runs did not reproduce it on the same host, before or after the change, so only a loop that repeats the race itself separates the two.

## Solution
Await the close before deleting. `ReevaluationRecorder.discardSpoolForTesting()` (package, test support) sets the phase to closing, awaits `finish(movingTo: nil)` on the writer and the state writer, and sets a terminal phase. A recorder that is saved, failed or closing is left alone. Production `deinit` is unchanged.

A `defer` can't await, so a test calls it as its last statement, or before an early return, and its `defer` only removes the directory.

## Prevention
- A test that deletes a directory a writer spools into must wait for the writer's close, not for the object's release: release starts the close, it doesn't finish it.
- Don't turn a Windows-only failure into a retry on access denied; closing first is the portable fix.
- A flaky Windows cleanup that the suite doesn't reproduce is best shown by a loop of the race itself (hundreds of iterations), not by running the suite again.
