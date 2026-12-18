// probe: swiftc -O -parse-as-library
// Should 3 (Review on rev 0.1): the hand-off with nothing owed (swap the core's list with `[]`,
// call the hook with the taken list) must not allocate. Swift's empty arrays share one static
// storage object; this checks that the swapped-in `[]`, the taken list and a fresh `[]` all use
// it, over many entries, and that a non-empty take does allocate (the control).
struct Owed { var a: Int; var b: Int }

final class Core { var owed: [Owed] = [] }

@inline(never) func runOwed(_ owed: [Owed]) -> Int { owed.count }

/// The array's buffer object, the one pointer an `Array` holds.
func storage(_ a: [Owed]) -> UInt { unsafeBitCast(a, to: UInt.self) }

@main struct Probe {
    static func main() {
        let core = Core()
        let empty: [Owed] = []
        let shared = storage(empty)
        var sameEveryTime = true
        var total = 0
        for _ in 0..<1_000_000 {
            var taken: [Owed] = []
            swap(&taken, &core.owed)
            if storage(taken) != shared || storage(core.owed) != shared { sameEveryTime = false }
            total &+= runOwed(taken)
        }
        print("empty hand-offs share the static empty storage: \(sameEveryTime), owed run: \(total)")
        core.owed.append(Owed(a: 1, b: 2))
        var taken: [Owed] = []
        swap(&taken, &core.owed)
        print("control, a non-empty take has its own storage: \(storage(taken) != shared), back to shared: \(storage(core.owed) == shared)")
    }
}
