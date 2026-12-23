// #546 cut 1, 1c-2 (Review's Q4): one row per case of the mail-mode answer's map.

@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns
import Testing

private let success = AttemptSuccess(entry: Epoch(rawValue: 4), player: PlayerID("p1"), slot: 3, requestSync: true)

@Suite("#546 1c-2: a mail-mode attempt's answer to its caller")
struct MailedJoinAnswerTests {
    @Test("each answer kind maps to one caller answer", arguments: [
        (AttemptAnswer.success(success), MailedJoinAnswer.bind(success)),
        (.timedOut, .failure(.timedOut)),
        (.denied(reason: "full"), .none),
        (.stale, .none),
        (.refused(.join(.roomIsFull)), .failure(.join(.roomIsFull))),
        (.refused(.cancelled("CancellationError()")), .failure(.refused(MailedJoinRefusal(refusal: .cancelled("CancellationError()"))))),
        (.refused(.other("boom")), .failure(.refused(MailedJoinRefusal(refusal: .other("boom"))))),
        (.failedAfterAdmission(.join(.landShuttingDown)), .failure(.join(.landShuttingDown))),
        (.admissionFailed(.timeout), .failure(.flip(.timeout))),
        (.admissionFailed(.superseded), .failure(.flip(.superseded))),
        (.admissionFailed(.removedByHost), .failure(.flip(.removedByHost))),
        (.notAttached, .failure(.flip(.notAttached))),
        (.landClosed, .failure(.join(.landShuttingDown))),
    ])
    func maps(answer: AttemptAnswer, expected: MailedJoinAnswer) {
        #expect(MailedJoinAnswer.of(answer) == expected)
    }

    @Test("a refusal's text survives: a cancellation of the resolver's own keeps its words")
    func cancellationKeepsText() {
        #expect("\(MailedJoinRefusal(refusal: .cancelled("Resolver 'X' failed: CancellationError()")))" == "Resolver 'X' failed: CancellationError()")
    }
}
