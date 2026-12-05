// swift-tools-version:6.0
// #1087 probe, not for merge: an adopter of SwiftStateTurns in its own package, so the core is
// reached across a package boundary as a real adopter reaches it. It measures the per-action
// cost of three ways to put an adopter's State type on the turn core:
//   G: a generic actor<State> in a library module (ProbeLib), used from the app (today's shape);
//   E: the same actor declared concrete in the app module (as a macro would emit it);
//   C: a non-generic machine in ProbeLib whose per-State work is a closure table the app builds.
//   EI: E with the machine's hot path @inlinable (as an @inlinable KeeperModel would be).
// See run.sh.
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
