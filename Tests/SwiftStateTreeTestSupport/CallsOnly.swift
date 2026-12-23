// #546 1c-3: a row that holds only in calls mode is skipped in a mail-mode run
// (`SST_MEMBERSHIP_CHANNEL=mail`), and says why.

import SwiftStateTreeTransport
import Testing

extension Trait where Self == ConditionTrait {
    /// Skips the row when the process runs by mail (`MembershipChannel.environmentDefault`).
    /// `reason` names what the row pins that mail doesn't have, and the row that covers it by
    /// mail, if any.
    package static func callsOnly(_ reason: String, sourceLocation: SourceLocation = #_sourceLocation) -> Self {
        .disabled(if: MembershipChannel.environmentDefault == .mail, Comment(rawValue: "calls only: \(reason)"),
                  sourceLocation: sourceLocation)
    }
}
