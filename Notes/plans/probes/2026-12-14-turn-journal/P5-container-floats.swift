// probe: swiftc -parse-as-library
// P5 (#1568 rev 0.4, Review must 1): floats inside wrappers and collections. `==` on Optional,
// Array, Dictionary and a struct with a synthesized `==` compares a nested Double with `==`, so
// -0 reads equal to +0 and NaN reads unequal (or equal, for an Array that shares its buffer).
// A comparison that recurses through the containers and compares the leaves by bit pattern
// (IEEE 754-2008 §5.10 `totalOrder`'s identity, Rust `f64::total_cmp`) gives the same answer
// for shared and separate storage, and sees -0.
// Rev 0.5 (Review must 1): a Set's elements and a Dictionary's keys are matched by their own
// hashing and `==`, so a float inside them can't be walked by bits position by position: `+0`
// and `-0` hash and compare equal. The rule marks such a Set or Dictionary `unknown`.
// "rule: unknown" below is a printed literal: the plan's policy for these cases, not something
// this probe computes. The equality results printed beside it are real.

/// What the generator would emit, by hand: a structural walk to float leaves.
protocol BitwiseSame { func bitwiseSame(_ other: Self) -> Bool }
extension Double: BitwiseSame { func bitwiseSame(_ o: Double) -> Bool { bitPattern == o.bitPattern } }
extension Optional: BitwiseSame where Wrapped: BitwiseSame {
    func bitwiseSame(_ o: Self) -> Bool {
        switch (self, o) {
        case (nil, nil): true
        case let (a?, b?): a.bitwiseSame(b)
        default: false
        }
    }
}
extension Array: BitwiseSame where Element: BitwiseSame {
    func bitwiseSame(_ o: Self) -> Bool { count == o.count && zip(self, o).allSatisfy { $0.bitwiseSame($1) } }
}
extension Dictionary: BitwiseSame where Value: BitwiseSame {
    func bitwiseSame(_ o: Self) -> Bool {
        count == o.count && allSatisfy { k, v in o[k].map { v.bitwiseSame($0) } ?? false }
    }
}
struct Pos: Hashable, BitwiseSame {
    var x: Double
    func bitwiseSame(_ o: Pos) -> Bool { x.bitwiseSame(o.x) }
}

@main struct Probe {
    static func main() {
        let nan = Double.nan
        let shared = [nan]
        print("== separate [nan]:", [nan] == [nan], " bitwise:", [nan].bitwiseSame([nan]))
        print("== shared   [nan]:", shared == shared, " bitwise:", shared.bitwiseSame(shared))
        print("== Optional(nan):", Optional(nan) == Optional(nan), " bitwise:", Optional(nan).bitwiseSame(Optional(nan)))
        print("== [k: nan]:", ["k": nan] == ["k": nan], " bitwise:", ["k": nan].bitwiseSame(["k": nan]))
        print("== [Pos(nan)]:", [Pos(x: nan)] == [Pos(x: nan)], " bitwise:", [Pos(x: nan)].bitwiseSame([Pos(x: nan)]))
        print("== Optional(+0) vs Optional(-0):", Optional(0.0) == Optional(-0.0), " bitwise:", Optional(0.0).bitwiseSame(Optional(-0.0)))
        print("== [+0] vs [-0]:", [0.0] == [-0.0], " bitwise:", [0.0].bitwiseSame([-0.0]))
        print("== [k:+0] vs [k:-0]:", ["k": 0.0] == ["k": -0.0], " bitwise:", ["k": 0.0].bitwiseSame(["k": -0.0]))
        print("== [Pos(+0)] vs [Pos(-0)]:", [Pos(x: 0)] == [Pos(x: -0.0)], " bitwise:", [Pos(x: 0)].bitwiseSame([Pos(x: -0.0)]))
        // Rev 0.5: unordered containers. `==` reads -0 as +0; the rule reports unknown.
        print("== Set([Pos(+0)]) vs Set([Pos(-0)]):", Set([Pos(x: 0)]) == Set([Pos(x: -0.0)]), " rule: unknown")
        print("== Set([+0.0]) vs Set([-0.0]):", Set([0.0]) == Set([-0.0]), " rule: unknown")
        let k: [Double: Int] = [0.0: 1], kn: [Double: Int] = [-0.0: 1]
        print("== [+0: 1] vs [-0: 1]:", k == kn, " key bits differ:", k.keys.first!.bitPattern != kn.keys.first!.bitPattern, " rule: unknown")
    }
}
