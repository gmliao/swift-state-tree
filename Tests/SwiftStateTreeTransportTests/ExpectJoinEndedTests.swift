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
    @Test("the land closed: the call's landClosed and the reply's landShuttingDown match; nothing else does")
    func landClosed() {
        #expect(joinEndMismatch(LandInputRejection.landClosed, .landClosed) == nil)
        #expect(joinEndMismatch(JoinError.landShuttingDown, .landClosed) == nil)
        #expect(joinEndMismatch(LandInputRejection.senderSuperseded, .landClosed) != nil)
        #expect(joinEndMismatch(JoinFlipError.landClosed, .landClosed) != nil, "an admission's failure isn't the land's end")
        #expect(joinEndMismatch(nil, .landClosed) != nil, "a join that didn't fail")
    }

    @Test("a refusal: the text must be in the error, by the call's object or by the reply's reason")
    func refused() {
        #expect(joinEndMismatch(LandOwnError(), .refused(containing: "land's own")) == nil)
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .other("the land's own refusal")), .refused(containing: "land's own")) == nil)
        #expect(joinEndMismatch(JoinError.custom("the land's own refusal"), .refused(containing: "land's own")) == nil)
        #expect(joinEndMismatch(LandOwnError(), .refused(containing: "a resolver timed out")) != nil, "another text")
        #expect(joinEndMismatch(CancellationError(), .refused(containing: "Cancellation")) != nil, "a cancellation isn't a refusal")
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .cancelled("the land's own cancel")), .refused(containing: "land's own")) != nil, "by mail neither")
        #expect(joinEndMismatch(LandOwnError(), .refused(containing: "")) != nil, "an empty text would match anything")
        #expect(joinEndMismatch(nil, .refused(containing: "land's own")) != nil)
    }

    @Test("a refusal's text is the error's own message, apostrophes and quotes as given")
    func messageAsGiven() {
        #expect(joinEndMessage(JoinError.custom("the land's \"own\" refusal")) == "the land's \"own\" refusal")
        #expect(joinEndMismatch(JoinError.custom("it's full"), .refused(containing: "it's full")) == nil)
    }

    @Test("a cancellation: CancellationError, or a refusal that kept its cancellation")
    func cancelled() {
        #expect(joinEndMismatch(CancellationError(), .cancelled) == nil)
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .cancelled("cancelled")), .cancelled) == nil)
        #expect(joinEndMismatch(MailedJoinRefusal(refusal: .other("cancelled")), .cancelled) != nil, "text alone isn't a cancellation")
        #expect(joinEndMismatch(LandInputRejection.landClosed, .cancelled) != nil)
    }

    @Test("joinFailure returns what the body threw, or nil")
    func failureOfABody() async {
        #expect(await joinFailure { throw LandInputRejection.landClosed } as? LandInputRejection == .landClosed)
        #expect(await joinFailure {} == nil)
    }
}
