// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Kondo",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "KondoCore", targets: ["KondoCore"]),
        .executable(name: "Kondo", targets: ["Kondo"]),
    ],
    targets: [
        .target(
            name: "KondoCore",
            resources: [
                .process("Resources/categories.json"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "Kondo",
            dependencies: ["KondoCore"],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .testTarget(
            name: "KondoCoreTests",
            dependencies: ["KondoCore"]
        ),
    ]
)
