#!/usr/bin/env bash
# P3: the rows that read the destroy timer today, by file and API, and the KeeperCorePathTests
# rows named in #1446.
set -euo pipefail
echo "== files and hits: destroyTimerForTesting / keepLastDestroyTicketForTesting / lastDestroyTicketForTesting / .destroyTimerFired"
grep -rc "destroyTimerForTesting\|keepLastDestroyTicketForTesting\|lastDestroyTicketForTesting\|\.destroyTimerFired" Tests | grep -v ":0$" | sort
echo "== KeeperCorePathTests' empty-room rows"
grep -n '@Test("A closed intake still admits the empty-room\|@Test("A destroy-timer firing after the core ended' Tests/SwiftStateTreeTests/KeeperCorePathTests.swift
echo "== files whose lands set a destroy delay"
grep -rc "destroyWhenEmptyAfter\|DestroyWhenEmpty(" Tests | grep -v ":0$" | sort
