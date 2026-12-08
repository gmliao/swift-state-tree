// Tests/SwiftStateTreeTestSupport/HangBound.swift
//
// A bound for a test's wait on an event that a regression may never send (#458): a suite's
// `.timeLimit` reports a test but doesn't end a wait that never resumes.

import SwiftStateTree

/// Runs `wait` under `testHangBound`: `true` when it returned on its own, `false` when the bound
/// ran out first. `wait` runs in its own task, and the bound doesn't await it: a task group would
/// wait for its cancelled child, so a wait that ignores cancellation (the keeper's
/// `.ignoresCancel` test waits) would hang past the bound (Review on #1089). On the bound the
/// task is cancelled and left to end on its own.
package func withinHangBound(_ wait: @escaping @Sendable () async -> Void) async -> Bool {
    let ended = EventLog()
    let task = Task {
        await wait()
        ended.append("returned")
    }
    let returned = await ended.waitFor("returned")
    if !returned { task.cancel() }
    return returned
}
