// Tests/SwiftStateTreeNIOTests/Differential/DiffChannelLists.swift
//
// #546 cut 1, 1c-3 (row 11 of the mail sort, Review's design): the differential harness by
// membership channel. A scenario runs by calls and by mail (`SST_MEMBERSHIP_CHANNEL`). By mail it
// is compared with its calls golden, unless it is listed here with a reason:
// - `diffMailGoldens`: mail's result is the intended one and differs from calls, so the scenario
//   has a second golden, `<scenario>.<cell>.mail.json`, read and recorded only by mail. The calls
//   golden stays, so the flip's diff shows each number that changes; at the flip one step makes
//   the mail goldens the only ones (rename them over the calls files, empty both lists, rewrite
//   the index).
// - `diffCallsOnlyScenarios`: the scenario can't run by mail; a mail run skips it and counts it
//   as replaced, so the sweep's fail-closed count still holds. Its reason names the mail row
//   that covers its end.

#if DEBUG
import SwiftStateTreeTransport

/// Scenarios with a golden of their own by mail, each with why mail's result differs.
let diffMailGoldens: [String: String] = [
    "disconnect-during-keeper-join": "the voided join has used a number, so the later sequences are one higher (Review on the 1c-3 sort, row 11)",
]

/// Scenarios that don't run by mail, each with why and the mail row that covers the end.
let diffCallsOnlyScenarios: [String: String] = [:]

/// The channel the process runs, as `SST_MEMBERSHIP_CHANNEL` sets it.
var diffChannel: MembershipChannel { MembershipChannel.environmentDefault }
#endif
