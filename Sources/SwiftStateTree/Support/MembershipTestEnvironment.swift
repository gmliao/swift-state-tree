// #546 cut 1, 1c-3 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md`): a test process's
// membership mode, read once from the environment, for both halves: the adapter's channel
// (`MembershipChannel.environmentDefault`, SwiftStateTreeTransport) and the keeper's facade
// entrance.

import Foundation

/// Whether this test process runs its lands' memberships by mail: `SST_MEMBERSHIP_CHANNEL=mail`.
/// Unset or `calls`: no. Any other value stops the process, so a misspelt run can't pass as calls.
/// Debug builds only; a release build is always `false` (production is calls until 1c-flip).
package enum MembershipTestEnvironment {
    /// The variable's name.
    package static let key = "SST_MEMBERSHIP_CHANNEL"

    /// Read once, at first use, in whatever task first asks: a detached task sees the same value.
    package static let mail: Bool = {
        #if DEBUG
        switch EnvHelpers.getEnvString(key: key, defaultValue: "calls") {
        case "calls": return false
        case "mail": return true
        case let other: preconditionFailure("\(key) is `calls` or `mail`, not `\(other)`")
        }
        #else
        return false
        #endif
    }()
}
