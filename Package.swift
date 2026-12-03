// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "FormbricksSDK",
    platforms: [
        .iOS(.v16)
    ],
    products: [
        .library(
            name: "FormbricksSDK",
            targets: ["FormbricksSDK"]
        )
    ],
    targets: [
        .target(
            name: "FormbricksSDK",
            path: "Sources/FormbricksSDK",
            resources: [
                // The bundled SDK Core and the {version, sha256} it was published with.
                .copy("SdkCore/Bundled/mobile.umd.cjs"),
                .copy("SdkCore/Bundled/mobile-build.json"),
            ]
        ),
        .testTarget(
            name: "FormbricksSDKTests",
            dependencies: ["FormbricksSDK"],
            resources: [
                // The fake SDK Core every shell runs (the monorepo's conformance script).
                .copy("SdkCore/Resources/conformance.umd.cjs"),
                // The monorepo's committed `start` fixture for this release (shell-starts/ios-2.4.0.json).
                .copy("SdkCore/Resources/shell-start-ios-2.4.0.json"),
                // What the released 2.3 SDK saved in `UserDefaults.standard`, for the storage migration.
                .copy("SdkCore/Resources/old-sdk-2.3-anonymous.plist"),
                .copy("SdkCore/Resources/old-sdk-2.3-identified.plist"),
                .copy("SdkCore/Resources/old-sdk-2.3-broken.plist"),
            ]
        ),
    ]
)
