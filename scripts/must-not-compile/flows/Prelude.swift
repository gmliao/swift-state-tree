// Shared by every snippet in this directory (`scripts/check-must-not-compile.sh`, the flows set):
// a host's access as a flow host writes one (D-A1), and the worker that hands it to a body.
// The snippets are generic over the machine, so none builds a host: each takes a worker whose
// machine's access is `SnippetAccess`.
import Synchronization
import SwiftStateTurns

actor SnippetHost {
    var tickets = 0
    func nextTicket() -> Int { tickets += 1; return tickets }
}

/// Not `Sendable`, and the actor stays private: the operations the host allows a worker.
struct SnippetAccess {
    private unowned let host: SnippetHost
    init(_ host: SnippetHost) { self.host = host }
    func ticket() -> Int { host.assumeIsolated { $0.nextTicket() } }
}

@available(*, unavailable) extension SnippetAccess: Sendable {}

/// Takes the access as its own: a function whose parameter is `sending`.
func keep(_ access: sending SnippetAccess) {}

/// A `Sendable` holder of an access, its lock the only way in.
final class AccessHolder: Sendable {
    let slot = Mutex<SnippetAccess?>(nil)
}
