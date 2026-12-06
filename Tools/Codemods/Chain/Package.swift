// swift-tools-version: 6.0
// A throwaway codemod for #1097 step 2: not part of the library. Deleted in the PR that runs it
// (plan §11).
import PackageDescription

let package = Package(
    name: "ChainCodemod",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-syntax.git", exact: "604.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "ChainCodemod",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ]
        ),
    ]
)
