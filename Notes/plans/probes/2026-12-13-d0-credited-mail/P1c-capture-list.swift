// P1c: escaping Task closure captures a ~Copyable value (trivial storage) and consumes it.
final class Box: @unchecked Sendable { var spent = 0 }
struct Credit: ~Copyable, @unchecked Sendable {
    let ref: Unmanaged<Box>
    consuming func spend() { ref.takeUnretainedValue().spent += 1; discard self }
    deinit { ref.takeUnretainedValue().spent -= 1 }
}
func run(_ c: consuming Credit) {
    let task = Task { [c = consume c] in c.spend() }
    _ = task
}
