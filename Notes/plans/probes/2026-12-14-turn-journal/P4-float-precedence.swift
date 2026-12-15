// probe: swiftc -parse-as-library
// P4 (#1568 rev 0.3, S8): comparison precedence for a field diff. A Double field is Equatable,
// so a generator that tries `==` first reports NaN -> NaN as changed; comparing floats by bit
// pattern first reports it unchanged. A struct holding a Double gets a synthesized `==` that
// uses the Double's `==`, so the same false change appears one level down unless the generator
// recurses structurally into a participating type before falling back to its `==`.

struct Pos: Equatable { var x: Double }

@main struct Probe {
    static func main() {
        let a = Double.nan, b = Double.nan
        print("Double ==:", a == b)
        print("Double bitPattern ==:", a.bitPattern == b.bitPattern)
        let p = Pos(x: .nan), q = Pos(x: .nan)
        print("synthesized Pos ==:", p == q)
        print("structural Pos (x by bits):", p.x.bitPattern == q.x.bitPattern)
        // The other direction: +0 and -0 are == but differ in bits (a real write of -0 shows up).
        print("+0 == -0:", 0.0 == -0.0, "bits equal:", (0.0).bitPattern == (-0.0).bitPattern)
    }
}
