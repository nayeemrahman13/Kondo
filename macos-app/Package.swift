// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Kondo",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "KondoCore", targets: ["KondoCore"]),
        .executable(name: "Kondo", targets: ["Kondo"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(
            name: "KondoCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "Kondo",
            dependencies: [
                "KondoCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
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
