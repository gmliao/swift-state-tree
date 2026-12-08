// swift-tools-version: 6.4
// An adopter of SwiftStateTurns in its own package, so the core is reached across a package
// boundary as a real adopter reaches it (#1097 §8, case 2). scripts/check-turns-inlinable.sh builds
// it and reads its symbols; its `detector` mode checks the runtime detector (`TurnDiagnostics`).
// Three shapes of an adopter's state on the turn core:
//   E: the actor declared concrete in the app module, over the library's machine;
//   C: a non-generic machine and actor in ProbeLib, whose per-state work is a table the app builds;
//   G: a generic actor<State> in ProbeLib, used from the app. The negative control: its step path
//      must stay unspecialized, and the detector must report it.
import PackageDescription

let package = Package(
    name: "TurnsAdopterProbe",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "swift-state-tree", path: "../.."),
    ],
    targets: [
        .target(
            name: "ProbeLib",
            dependencies: [.product(name: "SwiftStateTurns", package: "swift-state-tree")]
        ),
        .executableTarget(
            name: "ProbeApp",
            dependencies: ["ProbeLib", .product(name: "SwiftStateTurns", package: "swift-state-tree")]
        ),
    ]
)
