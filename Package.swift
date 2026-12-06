// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fotosort",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "FotosortCore"),
        .executableTarget(name: "FotosortApp", dependencies: ["FotosortCore"]),
        .testTarget(
            name: "FotosortCoreTests",
            dependencies: ["FotosortCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "FotosortAppTests",
            dependencies: ["FotosortApp", "FotosortCore"]
        ),
    ]
)
