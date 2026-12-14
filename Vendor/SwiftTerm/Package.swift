// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "SwiftTerm",
    platforms: [.macOS(.v13)],
    products: [.library(name: "SwiftTerm", targets: ["SwiftTerm"])],
    targets: [
        .target(name: "SwiftTerm",
                exclude: ["Mac/README.md", "Apple/Metal/Shaders.metal"],
                plugins: [.plugin(name: "SwiftTermBuildInfoPlugin")]),
        .executableTarget(name: "SwiftTermBuildInfoGenerator"),
        .plugin(name: "SwiftTermBuildInfoPlugin", capability: .buildTool(),
                dependencies: ["SwiftTermBuildInfoGenerator"])
    ]
)
