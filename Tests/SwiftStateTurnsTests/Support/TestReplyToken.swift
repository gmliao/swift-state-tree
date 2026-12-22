import Foundation
import Synchronization

// #1767: a reply credit is reserved for a token the issuer's model made, greater than every token
// reserved before on its mailbox. Rows that don't test the tokens take theirs from this one
// process-wide counter, so the tokens grow on every mailbox, whichever row reserves first.

private let testReplyTokens = Mutex<UInt64>(0)

/// A fresh reply token, greater than every one handed out before in this process.
func nextTestReplyToken() -> UInt64 {
    testReplyTokens.withLock { last in
        last += 1
        return last
    }
}
