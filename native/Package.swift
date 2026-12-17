// swift-tools-version: 6.0
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let rustLibraryPath = "\(packageRoot)/RustCore/target/release"
let rustLinkFlags: [LinkerSetting] = [
    .unsafeFlags(["-L", rustLibraryPath, "-letch_core", "-lc++"])
]

let package = Package(
    name: "EtchNative",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Etch", targets: ["EtchApp"]),
        .library(name: "EtchKit", targets: ["EtchKit"]),
    ],
    targets: [
        .target(name: "EtchText"),
        .systemLibrary(
            name: "CEtchCore",
            path: "Sources/CEtchCore"
        ),
        .target(
            name: "CEtchNativeSupport",
            path: "NativeSupport",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags([
                    "-fobjc-arc",
                    "-fblocks",
                    "-mmacosx-version-min=13.0",
                    "-Wall",
                    "-Wextra",
                    "-Wno-deprecated-declarations",
                    "-Werror=unguarded-availability-new",
                ])
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Carbon"),
                .linkedFramework("Accelerate"),
            ]
        ),
        .target(
            name: "EtchKit",
            dependencies: ["CEtchCore", "CEtchNativeSupport", "EtchText"],
            path: "Sources/EtchKit",
            resources: [.copy("Abyss")],
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: rustLinkFlags
        ),
        .executableTarget(
            name: "EtchApp",
            dependencies: ["EtchKit"],
            path: "Sources/EtchApp",
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: rustLinkFlags
        ),
        .executableTarget(
            name: "EtchOCRHelper",
            dependencies: ["EtchText"],
            path: "Sources/EtchOCRHelper",
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: [
                .linkedFramework("Vision"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .testTarget(
            name: "EtchKitTests",
            dependencies: ["EtchKit", "EtchText"],
            path: "Tests/EtchKitTests",
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: rustLinkFlags
        ),
    ],
    swiftLanguageModes: [.v5]
)
