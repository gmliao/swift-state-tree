// P1a: an escaping Task closure captures a ~Copyable credit and consumes it.
final class Box: @unchecked Sendable { var spent = 0 }
struct Credit: ~Copyable, Sendable {
    let ref: Unmanaged<Box>
    var box: Box { ref.takeUnretainedValue() }
    consuming func spend() { box.spent += 1; discard self }
    deinit { box.spent -= 1 }
}
func run(_ c: consuming Credit) {
    Task { c.spend() }
}
