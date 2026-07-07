// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CodexQuotaWatch",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "CodexQuotaWatch", targets: ["CodexQuotaWatch"])
    ],
    targets: [
        .executableTarget(
            name: "CodexQuotaWatch",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
