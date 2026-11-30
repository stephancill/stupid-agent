// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StupidAgent",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        // A stupid-app project contains exactly one library product representing the application.
        .library(name: "StupidAgent", targets: ["StupidAgent"]),
        // The keyboard extension (`extensions:` in stupid-app.yml).
        .library(name: "StupidAgentKeyboard", targets: ["StupidAgentKeyboard"]),
        // The widget extension: the Action Button control and the voice request's Live Activity.
        .library(name: "StupidAgentWidget", targets: ["StupidAgentWidget"]),
    ],
    dependencies: [
        // ChatAlbumSending and the empty chat's focus, before their release; back to `from:` once tagged.
        .package(url: "https://github.com/stephancill/stupid-chatkit", revision: "2ee19bbeb948dfd822aba7ac9c8308f3b16bc9ab"),
        .package(url: "https://github.com/stephancill/swift-pi", from: "0.5.0"),
        // NativeScript's iOS runtime (V8 with metadata for the whole iOS SDK), for the ios tool. Three dynamic
        // frameworks, about 49 MB; only the app links them (stupid-app embeds dynamic frameworks in the app only).
        .package(url: "https://github.com/NativeScript/ios-spm", exact: "9.1.1"),
    ],
    targets: [
        // SwiftUI screens.
        .target(name: "StupidAgent", dependencies: [
            "StupidAgentCore",
            "StupidAgentNative",
            "StupidAgentLocalModel",
            "StupidAgentActivity",
            .product(name: "PiAI", package: "swift-pi"),
            .product(name: "PiTools", package: "swift-pi"),
            // iOS-only: the kit is UIKit, and `swift test` builds the package on macOS for the core tests.
            .product(name: "StupidChatKit", package: "stupid-chatkit", condition: .when(platforms: [.iOS])),
        ]),
        // The keyboard assistant: voice in, a fast model with device tools, the reply in the keyboard.
        .target(name: "StupidAgentKeyboard", dependencies: [
            "StupidAgentCore",
            .product(name: "PiAI", package: "swift-pi"),
        ]),
        // The control and Live Activity for asking by voice; the intent itself runs in the app.
        .target(name: "StupidAgentWidget", dependencies: ["StupidAgentActivity"]),
        // The Live Activity's attributes, shared by the app and the widget extension.
        .target(name: "StupidAgentActivity"),
        // The NativeScript runtime behind the ios tool. iOS-only: on macOS (`swift test`) it compiles empty.
        .target(name: "StupidAgentNative", dependencies: [
            "StupidAgentCore",
            "NativeScriptShim",
        ]),
        // The on-device model's runtime: llama.cpp through its C API. iOS-only: on macOS it compiles empty.
        .target(name: "StupidAgentLocalModel", dependencies: [
            "StupidAgentCore",
            .product(name: "PiAI", package: "swift-pi"),
            .target(name: "llama", condition: .when(platforms: [.iOS])),
        ]),
        // llama.cpp b12774 built for iOS devices (with dot product: A13 and later) and the simulator (upstream's
        // release has no simulator slice): scripts/build-llama-xcframework.sh. A dynamic framework, about 14 MB.
        .binaryTarget(
            name: "llama",
            url: "https://github.com/stephancill/stupid-agent/releases/download/llama-b12774-dotprod/llama-b12774-ios-dotprod.xcframework.zip",
            checksum: "65e63350202fa39f0c1a40e30510c94a982c8b4e2eb46e7c80376c7350562ba8"
        ),
        // NativeScript's Objective-C API for Swift: its framework ships no module map.
        .target(name: "NativeScriptShim", dependencies: [
            .product(name: "NativeScriptSDK", package: "ios-spm", condition: .when(platforms: [.iOS])),
        ]),
        // Settings, storage and the agent session, without UI.
        .target(name: "StupidAgentCore", dependencies: [
            .product(name: "PiAI", package: "swift-pi"),
            .product(name: "PiAgent", package: "swift-pi"),
            .product(name: "PiTools", package: "swift-pi"),
            .product(name: "PiJavaScript", package: "swift-pi"),
        ]),
        .testTarget(name: "StupidAgentCoreTests", dependencies: [
            "StupidAgentCore",
            .product(name: "PiAI", package: "swift-pi"),
            .product(name: "PiAgent", package: "swift-pi"),
            .product(name: "PiTools", package: "swift-pi"),
        ]),
    ]
)
