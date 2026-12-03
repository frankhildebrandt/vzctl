// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VzctlMac",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "vzctl-macos", targets: ["VzctlMacApp"]),
        .library(name: "SupervisorKit", targets: ["SupervisorKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        // Only the Apple renderer is used; no trait keeps the portable PNG decoder out.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.5", traits: []),
    ],
    targets: [
        .target(name: "CHTTPTransport", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "SupervisorKit", dependencies: ["CHTTPTransport", "Yams"]),
        .target(name: "NativeToolsKit", dependencies: [
            "SupervisorKit", .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
        .executableTarget(
            name: "VzctlMacApp",
            dependencies: ["SupervisorKit", "NativeToolsKit", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "SupervisorKitTests", dependencies: ["SupervisorKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "NativeToolsKitTests", dependencies: ["NativeToolsKit", "SupervisorKit"]),
        .testTarget(name: "VzctlMacAppTests", dependencies: ["VzctlMacApp", "SupervisorKit"]),
    ]
)
