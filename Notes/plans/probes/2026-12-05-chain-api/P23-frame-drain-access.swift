// P23: run by P23-frame-drain-access.sh (swiftc -swift-version 6 -parse-as-library -emit-sil, -Onone and -O, one case per -D)
// P23 (rev 0.5.17): the host's drain takes `inout Frame` and reaches the side and the staging as
// disjoint stored projections. The frame holds the side as `held: Side?` behind a computed `side`
// (`_read`/`_modify`, as in P22) and the staging as a stored `staged`. Cases (one per -D):
// CASE_A `drain(&frame.side, &frame.staged)`: the computed `side` is a whole-frame access.
// CASE_B `drain(&frame.held!, &frame.staged)`: two stored projections.
// CASE_C `frame.drain()`: a mutating method reaching `held!`, then `staged`.
// CASE_D two non-escaping callbacks, one after the other, each capturing the same `inout` ~Copyable
//        turn (D2: both passed to one call).
// CASE_E a reply closure stored in an enum payload, capturing the `inout` turn.
final class Shared { var hits = 0 }
struct Side {
    let shared: Shared
    var scopes: [String] = []
}
struct Staging { var items: [Int] = [] }

struct Frame {
    var held: Side?
    var staged = Staging()
    var side: Side {
        _read { yield held! }
        _modify { yield &held! }
    }

    /// The drain as a method: the side, then the staging, one access after the other.
    mutating func drain() -> Int {
        held!.scopes.append("drained")
        staged.items.append(1)
        return held!.scopes.count + staged.items.count
    }
}

/// The drain as a free function over both parts.
func drain(_ side: inout Side, _ staged: inout Staging) -> Int {
    side.scopes.append("drained")
    staged.items.append(2)
    return side.scopes.count + staged.items.count
}

struct Turn: ~Copyable {
    var commits: [Int] = []
    var replies = 0
}

func commitResult(_ commit: (Int) -> Void) { commit(7) }
func sendReply(_ reply: () -> Void) { reply() }
func both(_ commit: (Int) -> Void, _ reply: () -> Void) { commit(8); reply() }

enum Reply { case send(() -> Void) }

@main struct P23 {
    static func main() {
        var frame = Frame(held: Side(shared: Shared()))
#if CASE_A
        print("A:", drain(&frame.side, &frame.staged))
#elseif CASE_B
        print("B: drain over held! and staged returned", drain(&frame.held!, &frame.staged), "side", frame.side.scopes, "staged", frame.staged.items)
#elseif CASE_C
        print("C: frame.drain() returned", frame.drain(), "side", frame.side.scopes, "staged", frame.staged.items)
#elseif CASE_D
        var turn = Turn()
        runD(&turn)
        print("D: commits", turn.commits, "replies", turn.replies)
#elseif CASE_D2
        var turn = Turn()
        runD2(&turn)
        print("D2: commits", turn.commits, "replies", turn.replies)
#elseif CASE_E
        var turn = Turn()
        if case .send(let reply) = runE(&turn) { reply() }
        print("E: replies", turn.replies)
#endif
        _ = frame
    }
}

#if CASE_D
func runD(_ turn: inout Turn) {
    commitResult { turn.commits.append($0) }
    sendReply { turn.replies += 1 }
}
#elseif CASE_D2
func runD2(_ turn: inout Turn) {
    both({ turn.commits.append($0) }, { turn.replies += 1 })
}
#elseif CASE_E
func runE(_ turn: inout Turn) -> Reply {
    .send({ turn.replies += 1 })
}
#endif
