// P1d: the fallback, a final class credit with an atomic spent flag, captured by an escaping
// Task and spent there; deinit releases an unspent credit.
import Synchronization
final class Box: @unchecked Sendable { var released = 0 }
final class Credit: Sendable {
    let box: Box
    let spent = Atomic<Bool>(false)
    init(box: Box) { self.box = box }
    func spend() {
        let (exchanged, _) = spent.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing)
        precondition(exchanged, "a credit spent twice")
    }
    deinit { if !spent.load(ordering: .acquiring) { box.released += 1 } }
}
func run(_ c: Credit) {
    Task { c.spend() }
}
