// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LumaCast",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "LumaCast", targets: ["TVStream"])],
    targets: [
        .executableTarget(name: "LumaMediaRunner", path: "Sources/MediaRunner"),
        .executableTarget(name: "TVStream", dependencies: ["LumaMediaRunner"], path: "Sources/TVStream",
                          resources: [.process("Localization/Localizable.xcstrings"), .process("Localization/InfoPlist.xcstrings")])
    ]
)
