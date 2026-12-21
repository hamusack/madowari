// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LayoutCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "LayoutCore", targets: ["LayoutCore"]),
        .executable(name: "LayoutCoreChecks", targets: ["LayoutCoreChecks"]),
        .executable(name: "MadoWari", targets: ["MadoWari"]),
    ],
    targets: [
        .target(name: "LayoutCore"),
        .executableTarget(name: "LayoutCoreChecks", dependencies: ["LayoutCore", "MadoWariCore"]),
        .target(name: "MadoWariCore", dependencies: ["LayoutCore"]),
        .executableTarget(name: "MadoWari", dependencies: ["LayoutCore", "MadoWariCore"]),
    ],
    swiftLanguageModes: [.v6]
)
