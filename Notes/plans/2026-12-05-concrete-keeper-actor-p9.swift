// Probe P9 of Notes/plans/2026-12-05-concrete-keeper-actor.md (#1097 rev 2). Not part of the build.
// Two modules in one file: split it at the marker into Lib.swift and main.swift, then
//   swiftc -O -parse-as-library -enable-library-evolution -emit-library -emit-module -module-name Lib Lib.swift -o libLib.so
//   swiftc -O main.swift -I . -L . -lLib -o app -Xlinker -rpath -Xlinker $PWD && ./app      (and the same with -Onone)
//
// ---- Lib.swift ----
// P9: can the turn core tell, cheaply, that its step path runs unspecialized?
// `_isConcrete(T.self)` (stdlib, transparent) folds to a constant once the optimizer knows T:
// true in a specialized copy, false in the generic one. The library mimics the core: an
// @inlinable protocol-extension step (TurnActor.runSegment's position) that checks its Self.
public protocol Machine { mutating func handle(_ x: Int) -> Int }
public protocol Driver: AnyObject { associatedtype M: Machine; var machine: M { get set } }

public nonisolated(unsafe) var unspecializedReports = 0

extension Driver {
    @inlinable
    public func step(_ x: Int) -> Int {
        if !_isConcrete(Self.self) { noteUnspecialized() }
        return machine.handle(x)
    }
}

@inline(never) public func noteUnspecialized() { unspecializedReports &+= 1 }

/// A generic machine and driver declared in the library: the keeper's shape today.
public struct GenericMachine<S>: Machine {
    public var count = 0
    public init() {}
    public mutating func handle(_ x: Int) -> Int { count &+= x; return count }
}
public final class GenericDriver<S>: Driver {
    public var machine = GenericMachine<S>()
    public init() {}
    public func run(_ n: Int) -> Int { var t = 0; for i in 0 ..< n { t &+= step(i) }; return t }
}
/// A non-generic machine and driver in the library: rev 0's C shape.
public struct ErasedMachine: Machine {
    public var count = 0
    public init() {}
    public mutating func handle(_ x: Int) -> Int { count &+= x; return count }
}
public final class ErasedDriver: Driver {
    public var machine = ErasedMachine()
    public init() {}
    public func run(_ n: Int) -> Int { var t = 0; for i in 0 ..< n { t &+= step(i) }; return t }
}

// ---- main.swift ----
// import Lib
// struct AppState {}
// /// A concrete driver in the app over the library's generic machine (E).
// final class AppDriver: Driver {
//     var machine = GenericMachine<AppState>()
//     func run(_ n: Int) -> Int { var t = 0; for i in 0 ..< n { t &+= step(i) }; return t }
// }
// let n = 1000
// for (name, run) in [("G (generic driver in the library)", { GenericDriver<AppState>().run(n) }),
//                     ("C (non-generic driver in the library)", { ErasedDriver().run(n) }),
//                     ("E (concrete driver in the app)", { AppDriver().run(n) })] {
//     let before = unspecializedReports
//     _ = run()
//     print("\(name): unspecialized steps = \(unspecializedReports - before) of \(n)")
// }
// (main.swift is commented out here so this file reads as one module.)
