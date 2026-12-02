// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VisorCore",
    // Windows ignores this. iOS 17 is the app's floor (ios/project.yml); macOS 14 lets CI compile VisorCore on the host.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "VisorCore", targets: ["VisorCore"]),
    ],
    dependencies: [
        // CryptoKit-compatible API on Windows (BoringSSL); on iOS it re-exports CryptoKit.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0"),
    ],
    targets: [
        // Classic Bluetooth (RFCOMM, radio, pairing list) for Windows; empty stubs elsewhere.
        .target(name: "CVisorBluetooth",
                linkerSettings: [.linkedLibrary("Bthprops", .when(platforms: [.windows])),
                                 .linkedLibrary("WS2_32", .when(platforms: [.windows])),
                                 .linkedLibrary("Ole32", .when(platforms: [.windows]))]),
        .target(name: "CVisorWifiDirect",
                linkerSettings: [.linkedLibrary("windowsapp", .when(platforms: [.windows])),
                                 .linkedLibrary("wlanapi", .when(platforms: [.windows]))]),
        .target(name: "CVisorImaging",
                linkerSettings: [.linkedLibrary("Ole32", .when(platforms: [.windows])),
                                 .linkedLibrary("Windowscodecs", .when(platforms: [.windows])),
                                 .linkedLibrary("Mfplat", .when(platforms: [.windows])),
                                 .linkedLibrary("Mfreadwrite", .when(platforms: [.windows])),
                                 .linkedLibrary("Mfuuid", .when(platforms: [.windows]))]),
        .target(name: "CVisorSpeech",
                linkerSettings: [.linkedLibrary("sapi", .when(platforms: [.windows])),
                                 .linkedLibrary("Ole32", .when(platforms: [.windows]))]),
        .target(name: "VisorCore", dependencies: [
            .target(name: "CVisorImaging", condition: .when(platforms: [.windows])),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "_CryptoExtras", package: "swift-crypto"),
            .target(name: "CVisorBluetooth", condition: .when(platforms: [.windows])),
            .target(name: "CVisorWifiDirect", condition: .when(platforms: [.windows])),
            .target(name: "CVisorSpeech", condition: .when(platforms: [.windows])),
        ], resources: [
            .copy("Assistant/AssistantAppsCatalogue.json"),
            .copy("Assistant/HandsetCatalogue.json"),
            .copy("Assistant/events.tsv"),
            .copy("Assistant/varm_template.bin"),
            .copy("Settings/settings.tsv"),
            .copy("Settings/settings_ui.json"),
            .copy("Identity/functions.txt"),
        ]),
    ],
    cxxLanguageStandard: .cxx20
)
