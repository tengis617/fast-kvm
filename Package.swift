// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KVMCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "KVMCore", targets: ["KVMCore"])],
    targets: [
        .target(name: "KVMCore"),
        .executableTarget(name: "kvm-bench", dependencies: ["KVMCore"]),
        .testTarget(name: "KVMCoreTests", dependencies: ["KVMCore"]),
    ]
)
