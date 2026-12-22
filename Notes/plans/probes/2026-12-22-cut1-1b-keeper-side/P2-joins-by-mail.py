"""P2: sends every facade join as mail (#546 1b-4). Edits two source files in place; restore them
with `git checkout -- Sources` afterwards. Run from the repository root, at 1b-4's
sources as they were then (since rev 0.5.2 the token travels beside the message, not in it):

    python3 -I <this file> && swift build --build-tests
    SST_MAIL=1 swift test --skip-build --filter SwiftStateTreeTests \\
        --skip PrologueR2RowsTests --skip PrologueR3RowsTests
    SST_MAIL=1 swift test --skip-build --filter SwiftStateTreeTransportTests
    git checkout -- Sources

The begin step uses the caller's own call, so the test harness's marks stay. The two skipped suites
step the core outside an entry, so a mailed join's reply is never handed off there.
"""
p='Sources/SwiftStateTree/Runtime/KeeperOwner.swift'; s=open(p).read()
o='        call.routerAttempt = routerAttempt\n'; assert s.count(o)==1
s=s.replace(o,o+'        if ProcessInfo.processInfo.environment["SST_MAIL"] != nil { return try await joinByMailProbe(call) }\n')
s+='''

private final class ProbeCredit: ReplyCredit<KeeperAttemptReply>, @unchecked Sendable {
    let resume: @Sendable (KeeperAttemptReply) -> Void
    init(token: UInt64, _ resume: @escaping @Sendable (KeeperAttemptReply) -> Void) { self.resume = resume; super.init(token: token) }
    override func accept() {}
    override func post(_ reply: KeeperAttemptReply) { resume(reply) }
    override func cancel() {}
}
nonisolated(unsafe) private var probeToken: UInt64 = 1 << 40
let probeLock = NSLock()
nonisolated(unsafe) var probeCalls: [UInt64: KeeperJoinCall] = [:]
extension LiveLandTurns {
    func joinByMailProbe(_ call: KeeperJoinCall) async throws -> KeeperJoinOutcome {
        let token = probeLock.withLock { probeToken += 1; return probeToken }
        let reply: KeeperAttemptReply = await withCheckedContinuation { c in
            let credit = ProbeCredit(token: token) { c.resume(returning: $0) }
            keeperBehavior.flowReads!.attemptReplies.register(credit)
            probeLock.withLock { probeCalls[token] = call }
            post(guaranteed: .requested(KeeperAttemptJoin(
                attempt: KeeperAttemptID(sessionID: call.sessionID, startKey: token), session: call.session, clientID: call.clientID, services: call.services,
                admitThroughTransport: call.admitThroughTransport, routerAttempt: call.routerAttempt, token: token)))
        }
        guard case let .join(join) = reply else { throw JoinError.landShuttingDown }
        switch join {
        case let .inserted(g, admitted): return .inserted(entryGeneration: g, admitted: admitted)
        case let .denied(reason): return .notInserted(.deny(reason: reason))
        case .stale: return .notInserted(.allow, refusedStale: true)
        case .landClosed: throw JoinError.landShuttingDown
        case let .failedAfterAdmission(_, r), let .refused(r):
            switch r { case let .join(e): throw e; case .cancelled: throw CancellationError(); case let .other(t): throw JoinError.custom(t) }
        }
    }
}
'''
assert s.count('\nimport SwiftStateTurns\n')==1; s=s.replace('\nimport SwiftStateTurns\n','\n@testable import SwiftStateTurns\n')
open(p,'w').write(s)
k='Sources/SwiftStateTree/Runtime/KeeperMachine.swift'; t=open(k).read()
o='joinFlowBegin(behavior, store, &turn, join.call, answers: .conversation(token: join.token))'; assert t.count(o)==1
open(k,'w').write(t.replace(o,'joinFlowBegin(behavior, store, &turn, probeLock.withLock { probeCalls.removeValue(forKey: join.token) } ?? join.call, answers: .conversation(token: join.token))'))
