// probe: swiftc -parse-as-library
// P6 (#1568 rev 0.4, Review must 2): a release layout check that can fail. `TurnCore` is a final
// class, so `MemoryLayout<TurnCore<M>>.size` is a reference's size whatever it stores: that
// check can't fail. If the journal's storage is one struct field of the core, `MemoryLayout`
// of that struct is the check: it measures the field, and it grows when the storage grows.

final class Small<T> { var a: T; init(_ a: T) { self.a = a } }
final class Big<T> { var a: T, b: T, c: T, d: T; init(_ a: T) { self.a = a; b = a; c = a; d = a } }

final class Ring {}
/// The release form: one optional reference, nil in release.
struct JournalStorage { var ring: Ring? = nil }
/// A regression: a second field added in release.
struct JournalStorageGrown { var ring: Ring? = nil; var sequence: UInt64 = 0 }

@main struct Probe {
    static func main() {
        print("MemoryLayout<Small<Int>>.size:", MemoryLayout<Small<Int>>.size)
        print("MemoryLayout<Big<Int>>.size:", MemoryLayout<Big<Int>>.size)
        let budget = MemoryLayout<UnsafeRawPointer>.size
        let ok = MemoryLayout<JournalStorage>.size
        let grown = MemoryLayout<JournalStorageGrown>.size
        print("JournalStorage:", ok, "within one reference:", ok <= budget)
        print("JournalStorageGrown:", grown, "within one reference:", grown <= budget)
    }
}
