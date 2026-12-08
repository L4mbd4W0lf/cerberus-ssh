// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CerberusKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CerberusModels", targets: ["CerberusModels"]),
        .library(name: "CerberusVault", targets: ["CerberusVault"]),
        .library(name: "CerberusSSHCore", targets: ["CerberusSSHCore"]),
        .library(name: "CerberusTerminal", targets: ["CerberusTerminal"]),
    ],
    dependencies: [
        // Vendored swift-nio-ssh 0.15.0 with client-side keyboard-interactive added
        // (see Vendor/swift-nio-ssh/PATCHES.md).
        .package(path: "Vendor/swift-nio-ssh"),
        // RSA keys (the vendored NIOSSH uses it too, so the version must satisfy both).
        .package(url: "https://github.com/apple/swift-crypto.git", "1.0.0"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.104.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.0"),
    ],
    targets: [
        .target(
            name: "CerberusModels"
        ),
        .target(
            name: "CerberusVault",
            dependencies: [
                "CerberusModels",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ]
        ),
        .target(
            name: "CerberusSSHCore",
            dependencies: [
                "CerberusModels",
                "CerberusVault",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        .target(
            name: "CerberusTerminal",
            dependencies: [
                "CerberusSSHCore",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .testTarget(name: "CerberusModelsTests", dependencies: ["CerberusModels"]),
        .testTarget(name: "CerberusVaultTests", dependencies: ["CerberusVault"]),
        .testTarget(name: "CerberusTerminalTests", dependencies: ["CerberusTerminal", "CerberusModels"]),
        .testTarget(
            name: "CerberusSSHCoreTests",
            dependencies: [
                "CerberusSSHCore",
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
