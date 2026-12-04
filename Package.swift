// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [
    .library(name: "NovaKit", targets: ["NovaKit"]),
    .executable(name: "novactl", targets: ["novactl"]),
    .executable(name: "novasim", targets: ["novasim"]),
]

var targets: [Target] = [
    // Protocol core. Foundation + POSIX only, so it builds on macOS and Linux.
    .target(name: "NovaKit"),
    // Command-line client: discover, identify, read/set brightness.
    .executableTarget(name: "novactl", dependencies: ["NovaKit"]),
    // Fake processor for testing without hardware (TCP 5200, UDP 3800, or a serial pty).
    .executableTarget(name: "novasim", dependencies: ["NovaKit"]),
    .testTarget(name: "NovaKitTests", dependencies: ["NovaKit"]),
]

#if os(macOS)
products.append(.executable(name: "NovaMac", targets: ["NovaMac"]))
targets.append(.executableTarget(name: "NovaMac", dependencies: ["NovaKit"]))
#endif

let package = Package(
    name: "NovaMac",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
