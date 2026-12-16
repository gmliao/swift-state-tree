// X3' negative: storing the handle in a captured Mutex (X3's escape) is refused.
import Synchronization
struct CallerHandle: ~Copyable, ~Escapable {
    let raw: UInt64
    @_lifetime(immortal) init(raw: UInt64) { self.raw = raw }
}
final class Box: Sendable { let slot = Mutex<CallerHandle?>(nil) }
let box = Box()
let body: @Sendable (consuming CallerHandle?) -> Void = { caller in
    box.slot.withLock { $0 = caller }
}
