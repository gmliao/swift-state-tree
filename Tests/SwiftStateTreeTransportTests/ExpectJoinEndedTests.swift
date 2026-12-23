// #546 cut 1, 1c-3: the self-test of `expectJoinEnded`'s check (`joinEndMismatch`), each end by
// both entrances' errors, and what it must refuse.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Testing

private struct LandOwnError: Error, CustomStringConvertible {
    var description: String { "the land's own refusal" }
}

@Suite("#546 1c-3: a join's end by either entrance")
struct ExpectJoinEndedTests {
    /// By calls and by mail a closed land has two names, and by calls the other one is another answer.
    /// Mutant: both names pass in either mode.
    @Test("the land closed: each mode takes its own answer and refuses the other's")
    func landClosed() {
        #expect(joinEndMismatch(LandInputRejection.landClosed, .landClosed, by: .calls) == nil)
        #expect(joinEndMismatch(JoinError.landShuttingDown, .landClosed, by: .calls) != nil, "by calls another answer")
        #expect(joinEndMismatch(JoinError.landShuttingDown, .landClosed, by: .mail) == nil)
        #expect(joinEndMismatch(LandInputRejection.landClosed, .landClosed, by: .mail) != nil, "by mail another answer")
        for channel in [MembershipChannel.calls, .mail] {
            #expect(joinEndMismatch(LandInputRejection.senderSuperseded, .landClosed, by: channel) != nil)
            #expect(joinEndMismatch(JoinFlipError.landClosed, .landClosed, by: channel) != nil, "an admission's failure isn't the land's end")
            #expect(joinEndMismatch(nil, .landClosed, by: channel) != nil, "a join that didn't fail")
        }
    }

    @Test("a refusal: the text must be in the error, by calls in an object of the row's type, by mail in the reply's reason")
    func refused() {
        let own = ExpectedJoinEnd.refused(containing: "land's own", byCalls: { $0 is LandOwnError })
        #expect(joinEndMismatch(LandOwnError(), own, by: .calls) == nil)
        #expect(joinEndMismatch(JoinError.custom("the land's own refusal"), own, by: .calls) != nil, "the text in an error of another type")
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .other("the land's own refusal")), own, by: .mail) == nil)
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .other("the land's own refusal")), .refused(containing: "land's own"), by: .calls) != nil, "a reply's reason, by calls")
        for channel in [MembershipChannel.calls, .mail] {
            #expect(joinEndMismatch(JoinError.custom("the land's own refusal"), .refused(containing: "land's own"), by: channel) == nil)
            #expect(joinEndMismatch(LandOwnError(), .refused(containing: "a resolver timed out"), by: channel) != nil, "another text")
            #expect(joinEndMismatch(CancellationError(), .refused(containing: "Cancellation"), by: channel) != nil, "a cancellation isn't a refusal")
            #expect(joinEndMismatch(MailedJoinRefusal(refusal: .cancelled("the land's own cancel")), .refused(containing: "land's own"), by: channel) != nil, "nor is a mailed one")
            #expect(joinEndMismatch(LandOwnError(), .refused(containing: ""), by: channel) != nil, "an empty text would match anything")
            #expect(joinEndMismatch(nil, .refused(containing: "land's own"), by: channel) != nil)
        }
    }

    @Test("a refusal's text is the error's own message, apostrophes and quotes as given")
    func messageAsGiven() {
        #expect(joinEndMessage(JoinError.custom("the land's \"own\" refusal")) == "the land's \"own\" refusal")
        #expect(joinEndMismatch(JoinError.custom("it's full"), .refused(containing: "it's full")) == nil)
    }

    @Test("a cancellation: by calls CancellationError only, by mail also a refusal that kept its cancellation")
    func cancelled() {
        let mailed = MailedJoinRefusal(refusal: .cancelled("cancelled"))
        #expect(joinEndMismatch(mailed, .cancelled, by: .mail) == nil)
        #expect(joinEndMismatch(mailed, .cancelled, by: .calls) != nil, "a reply's reason, by calls")
        for channel in [MembershipChannel.calls, .mail] {
            #expect(joinEndMismatch(CancellationError(), .cancelled, by: channel) == nil, "by mail from the keeper's own facade")
            #expect(joinEndMismatch(MailedJoinRefusal(refusal: .other("cancelled")), .cancelled, by: channel) != nil, "text alone isn't a cancellation")
            #expect(joinEndMismatch(LandInputRejection.landClosed, .cancelled, by: channel) != nil)
        }
    }

    @Test("joinFailure returns what the body threw, or nil")
    func failureOfABody() async {
        #expect(await joinFailure { throw LandInputRejection.landClosed } as? LandInputRejection == .landClosed)
        #expect(await joinFailure {} == nil)
    }
}
