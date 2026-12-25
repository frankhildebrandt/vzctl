// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "meshspike", platforms: [.macOS(.v26)], targets: [
  .executableTarget(name: "meshspike", swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Ounchecked"])],
    linkerSettings: [.linkedFramework("vmnet")])
])
