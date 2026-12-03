// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VzctlMac",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "vzctl-macos", targets: ["VzctlMacApp"]),
        .library(name: "SupervisorKit", targets: ["SupervisorKit"]),
    ],
    dependencies: [.package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2")],
    targets: [
        .target(name: "CHTTPTransport", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "SupervisorKit", dependencies: ["CHTTPTransport", "Yams"]),
        .target(name: "NativeToolsKit", dependencies: ["SupervisorKit"]),
        .executableTarget(name: "VzctlMacApp", dependencies: ["SupervisorKit", "NativeToolsKit"]),
        .testTarget(name: "SupervisorKitTests", dependencies: ["SupervisorKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "NativeToolsKitTests", dependencies: ["NativeToolsKit", "SupervisorKit"]),
        .testTarget(name: "VzctlMacAppTests", dependencies: ["VzctlMacApp", "SupervisorKit"]),
    ]
)
