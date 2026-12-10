// probe: swiftc -O -parse-as-library, output varies
// Plan #1248 (chain-api rev 0.5.9 §7.5): `FlowHost.Frame`, passed `inout` from a generic engine
// entry to a link's closure. Does the `inout` pass add a copy? Three hosts: no frame at all (today's
// shape), `Frame = FlowNoFrame` (an empty struct), and a keeper-like frame (two class references and
// an array, like the turn side and the outputs). Two ways to build the keeper's frame from the
// step's own side and outputs: by copy (the frame and the step both hold the array while the body
// appends), and by take (the step's array is moved into the frame and written back after).
// The SIL half is in the .out: `-emit-sil` of this file, the specialized engine bodies.
import Foundation

struct FlowNoFrame {}

protocol FlowHost {
    associatedtype Frame = FlowNoFrame
}

final class TurnSide { var writes = 0 }
final class Recorder { var events = 0 }

struct KeeperFlowFrame {
    var side: TurnSide
    var recorder: Recorder
    var outputs: [Int]
}

struct NoFrameHost: FlowHost {}
struct KeeperHost: FlowHost { typealias Frame = KeeperFlowFrame }

// Today's shape: an engine entry whose link closure takes no frame.
@inline(never)
func stepBaseline(_ x: Int, _ body: (Int) -> Int) -> Int {
    body(x)
}

// The rev 0.5.9 shape: the entry takes the host's frame `inout` and hands it to the link's closure.
@inline(never)
func step<H: FlowHost>(_ host: H.Type, _ frame: inout H.Frame, _ x: Int, _ body: (inout H.Frame, Int) -> Int) -> Int {
    body(&frame, x)
}

/// The base address of an array's buffer: it changes when an append copies the buffer.
func base(_ a: [Int]) -> UInt {
    a.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
}

/// The keeper's step owns a side and outputs and opens the frame from them.
struct KeeperStep {
    var side = TurnSide()
    var recorder = Recorder()
    var outputs: [Int] = []

    /// Copy in, write back: the frame is built from the step's fields while the step still holds them.
    mutating func runCopying(_ x: Int, _ body: (inout KeeperFlowFrame, Int) -> Int) -> (Int, copied: Bool) {
        let before = base(outputs)
        var frame = KeeperFlowFrame(side: side, recorder: recorder, outputs: outputs)
        let r = step(KeeperHost.self, &frame, x, body)
        let copied = base(frame.outputs) != before
        outputs = frame.outputs
        return (r, copied)
    }

    /// Take, write back: the step's array is moved into the frame, so the frame holds the only reference.
    mutating func runTaking(_ x: Int, _ body: (inout KeeperFlowFrame, Int) -> Int) -> (Int, copied: Bool) {
        let before = base(outputs)
        var frame = KeeperFlowFrame(side: side, recorder: recorder, outputs: [])
        swap(&frame.outputs, &outputs)
        let r = step(KeeperHost.self, &frame, x, body)
        let copied = base(frame.outputs) != before
        swap(&frame.outputs, &outputs)
        return (r, copied)
    }
}

/// The link body: writes the side, the recorder and the outputs through the frame.
func keeperBody(_ frame: inout KeeperFlowFrame, _ x: Int) -> Int {
    frame.side.writes += 1
    frame.recorder.events += 1
    frame.outputs.append(x)
    return x &+ 1
}

func ns(_ body: () -> Int) -> (Double, Int) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let r = body()
    return (Double(DispatchTime.now().uptimeNanoseconds - t0), r)
}

@main struct Main {
    static func main() {
        // Deterministic part: does the frame's array keep its buffer across the inout pass?
        var copying = KeeperStep()
        copying.outputs.reserveCapacity(64)
        copying.outputs.append(0)
        let (_, copiedByCopy) = copying.runCopying(1, keeperBody)
        var taking = KeeperStep()
        taking.outputs.reserveCapacity(64)
        taking.outputs.append(0)
        let (_, copiedByTake) = taking.runTaking(1, keeperBody)
        print("frame built by copy: the body's append copied the outputs buffer: \(copiedByCopy)")
        print("frame built by take: the body's append copied the outputs buffer: \(copiedByTake)")
        print("written back: copy \(copying.outputs), take \(taking.outputs); side writes \(copying.side.writes) \(taking.side.writes)")

        // Timed part (varies): ns per step, 10,000,000 steps per arm, three rounds.
        let n = 10_000_000
        for round in 1...3 {
            let (b, rb) = ns {
                var acc = 0
                for i in 0..<n { acc &+= stepBaseline(i) { $0 &+ 1 } }
                return acc
            }
            let (e, re) = ns {
                var acc = 0
                var frame = FlowNoFrame()
                for i in 0..<n { acc &+= step(NoFrameHost.self, &frame, i) { _, x in x &+ 1 } }
                return acc
            }
            let (k, rk) = ns {
                var acc = 0
                var frame = KeeperFlowFrame(side: TurnSide(), recorder: Recorder(), outputs: [])
                for i in 0..<n {
                    acc &+= step(KeeperHost.self, &frame, i) { frame, x in
                        frame.side.writes &+= 1
                        return x &+ 1
                    }
                }
                return acc &+ frame.side.writes
            }
            // The same side write with no frame: the closure captures the side instead.
            let (c, rc) = ns {
                var acc = 0
                let side = TurnSide()
                for i in 0..<n {
                    acc &+= stepBaseline(i) { x in
                        side.writes &+= 1
                        return x &+ 1
                    }
                }
                return acc &+ side.writes
            }
            precondition(rb == re && rk == rb &+ n && rc == rk)
            print(String(format: "round %d ns/step: no frame %.3f, FlowNoFrame %.3f; side write captured, no frame %.3f, through the keeper frame inout %.3f",
                         round, b / Double(n), e / Double(n), c / Double(n), k / Double(n)))
        }
    }
}
