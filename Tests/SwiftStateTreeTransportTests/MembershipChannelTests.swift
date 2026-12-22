// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` O1, and the 1c-3 census's
// condition): a land's membership channel is chosen at its creation, `.calls` unless a test asks
// for mail, and a row in both modes can read the mode its adapter actually has.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import Testing

@StateNodeBuilder
private struct ChannelState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
}

private func makeAdapter() -> TransportAdapter {
    let definition = Land("membership-channel", using: ChannelState.self) {
        Rules {}
    }
    let keeper = LandKeeper(definition: definition, initialState: ChannelState()) // keeper-entry: allow the row reads only the adapter's mode
    return TransportAdapter(keeper: keeper, transport: RecordingTransport(), landID: "membership-channel") // keeper-entry: allow the row reads only the adapter's mode
}

@Suite("#546 1c-2: the membership channel", .timeLimit(.minutes(2)))
struct MembershipChannelTests {
    @Test("an adapter is in calls mode unless its creator's task asks for mail")
    func defaultIsCalls() {
        #expect(makeAdapter().membershipChannel == .calls)
        let mail = MembershipChannel.$testDefault.withValue(.mail) { makeAdapter() }
        #expect(mail.membershipChannel == .mail)
        #expect(makeAdapter().membershipChannel == .calls, "the task's mode leaked past its scope")
    }
}
