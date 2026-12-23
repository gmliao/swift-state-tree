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
    @Test("an adapter has the process's mode unless its creator's task picks one")
    func defaultIsTheProcesss() {
        let process = MembershipChannel.environmentDefault
        let other: MembershipChannel = process == .calls ? .mail : .calls
        #expect(makeAdapter().membershipChannel == process)
        let picked = MembershipChannel.$testDefault.withValue(other) { makeAdapter() }
        #expect(picked.membershipChannel == other)
        #expect(makeAdapter().membershipChannel == process, "the task's mode leaked past its scope")
    }

    /// The pin of the mail-mode CI step (#546 1c-3): the step fails when this row didn't run, and the row
    /// when the process's mode isn't what the variable asks for.
    @Test("the process's mode (SST_MEMBERSHIP_CHANNEL) reaches a direct adapter, a LandManager's and one made in a detached task")
    func processModeReachesEveryAdapter() async {
        let process = MembershipChannel.environmentDefault
        // The variable, read here on its own: a mode that nothing asked for, or that didn't take, is red.
        let asked = ProcessInfo.processInfo.environment[MembershipTestEnvironment.key]
        #if DEBUG
        #expect(process == (asked == "mail" ? .mail : .calls), "\(MembershipTestEnvironment.key)=\(asked ?? "unset")")
        #else
        #expect(process == .calls, "a release build runs by calls whatever \(MembershipTestEnvironment.key) says")
        #endif
        #expect(makeAdapter().membershipChannel == process, "a direct adapter")
        let manager = LandManager<ChannelState>(
            landFactory: { id in Land(id.stringValue, using: ChannelState.self) { Rules {} } },
            initialStateFactory: { _ in ChannelState() }
        )
        let managers = await manager.membershipChannel
        #expect(managers == process, "a LandManager")
        let detached = await Task.detached { makeAdapter().membershipChannel }.value
        #expect(detached == process, "an adapter made in a detached task")
    }
}
