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
        // The widget extension: the Home Screen widgets the agent writes, the Action Button control and the voice
        // request's Live Activity.
        .library(name: "StupidAgentWidget", targets: ["StupidAgentWidget"]),
    ],
    dependencies: [
        .package(url: "https://github.com/stephancill/stupid-chatkit", from: "0.10.37"),
        .package(url: "https://github.com/stephancill/swift-pi", from: "0.6.1"),
        // NativeScript's iOS runtime (V8 with metadata for the whole iOS SDK), for the ios tool. Three dynamic
        // frameworks, about 49 MB; only the app links them (stupid-app embeds dynamic frameworks in the app only).
        .package(url: "https://github.com/NativeScript/ios-spm", exact: "9.1.1"),
        // SSH for the shell tool's ssh and scp: Citadel, pure Swift on SwiftNIO SSH (Citadel's fork of it).
        // 0.9: its connect(on:) adds handlers on the channel's event loop and waits for login; 0.12 does neither, which
        // breaks connecting over Network.framework.
        .package(url: "https://github.com/orlandos-nl/Citadel", .upToNextMinor(from: "0.9.2")),
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", "0.3.2" ..< "0.4.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
        // Linux on the iPhone: Alpine in SwiptermKit's emulator, for the shell's linux command.
        .package(url: "https://github.com/swipt-automation/SwiptermKit", exact: "0.2.2026122604"),
    ],
    targets: [
        // SwiftUI screens.
        .target(name: "StupidAgent", dependencies: [
            "StupidAgentCore",
            "StupidAgentNative",
            "StupidAgentLocalModel",
            "StupidAgentActivity",
            "StupidAgentSSH",
            "StupidAgentLinux",
            "StupidAgentWidgetScripts",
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
        // Home Screen widgets that run widgets/*.js, and the control and Live Activity for asking by voice (the
        // intent itself runs in the app).
        .target(name: "StupidAgentWidget", dependencies: ["StupidAgentActivity", "StupidAgentWidgetScripts"]),
        // The widgets' Scriptable-compatible JavaScript runtime (JavaScriptCore) and their SwiftUI rendering, shared
        // by the app's previews and the widget extension. iOS-only: on macOS it compiles empty.
        .target(name: "StupidAgentWidgetScripts"),
        // The Live Activity's attributes, shared by the app and the widget extension.
        .target(name: "StupidAgentActivity"),
        // The NativeScript runtime behind the ios tool. iOS-only: on macOS (`swift test`) it compiles empty.
        .target(name: "StupidAgentNative", dependencies: [
            "StupidAgentCore",
            "NativeBridge",
            "NativeScriptShim",
            .product(name: "PiAI", package: "swift-pi"),
        ]),
        // The ios tool's host.native methods: a JSON bridge to the C and Objective-C runtime (NativeBridge.mm).
        .target(name: "NativeBridge"),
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
        // ssh and scp for the shell tool, with Citadel. App only, like the runtimes above.
        .target(name: "StupidAgentSSH", dependencies: [
            "StupidAgentCore",
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
        ]),
        // The shell's linux command: Alpine Linux in SwiptermKit's emulator. App only, like the other runtimes.
        .target(
            name: "StupidAgentLinux",
            dependencies: [
                "StupidAgentCore",
                .product(name: "SwiptermKit", package: "SwiptermKit", condition: .when(platforms: [.iOS])),
            ]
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
        // The agent on a Mac, for stupid projects: sessions over JSON lines on stdin and stdout. macOS only, and never
        // part of the iOS app; scripts/build-host.sh signs it into a bundle that can read the synced Keychain.
        .executableTarget(name: "StupidAgentHost", dependencies: [
            "StupidAgentCore",
            .product(name: "PiAI", package: "swift-pi"),
            .product(name: "PiAgent", package: "swift-pi"),
            .product(name: "PiTools", package: "swift-pi"),
        ]),
        .testTarget(name: "StupidAgentCoreTests", dependencies: [
            "StupidAgentCore",
            .product(name: "PiAI", package: "swift-pi"),
            .product(name: "PiAgent", package: "swift-pi"),
            .product(name: "PiTools", package: "swift-pi"),
        ]),
    ]
)
