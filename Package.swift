// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

/// Concurrency rules for every target.
///
/// `MemberImportVisibility` is not enabled: `mew-wallet-ios-logger` exposes swift-log types (`Logger.Level`), which
/// would then need an explicit `import Logging` in every file that uses them. `NonisolatedNonsendingByDefault` is not
/// enabled either: with it, the async pipeline (including JSON decoding in mappers) would run on the caller's actor,
/// which is often the main actor in the app.
let swiftSettings: [SwiftSetting] = [
  .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
  name: "mew-wallet-ios-networking",
  platforms: [
    .iOS(.v16),
    .macOS(.v14),
  ],
  products: [
    .library(
      name: "mew-wallet-ios-networking",
      targets: ["mew-wallet-ios-networking"]
    ),
    .library(
      name: "mew-wallet-ios-networking-websocket",
      targets: ["mew-wallet-ios-networking-websocket"]
    ),
  ],
  dependencies: [
    .package(url: "git@github.com:mewwallet/mew-wallet-ios-extensions.git", .upToNextMajor(from: "3.0.0")),
    .package(url: "git@github.com:mewwallet/mew-wallet-ios-logger.git", .upToNextMajor(from: "2.0.2")),
  ],
  targets: [
    .target(
      name: "mew-wallet-ios-networking",
      dependencies: [
        "mew-wallet-ios-networking-websocket",
        .product(name: "mew-wallet-ios-extensions", package: "mew-wallet-ios-extensions"),
        .product(name: "mew-wallet-ios-logger", package: "mew-wallet-ios-logger"),
      ],
      path: "mew-wallet-ios-networking",
      resources: [
        .copy("Privacy/PrivacyInfo.xcprivacy"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "mew-wallet-ios-networking-tests",
      dependencies: [
        "mew-wallet-ios-networking",
        "mew-wallet-ios-networking-test-support",
        .product(name: "mew-wallet-ios-extensions", package: "mew-wallet-ios-extensions"),
        .product(name: "mew-wallet-ios-logger", package: "mew-wallet-ios-logger"),
      ],
      path: "Tests/mew-wallet-ios-networking-tests",
      swiftSettings: swiftSettings
    ),

    // Websocket
    .target(
      name: "mew-wallet-ios-networking-websocket",
      dependencies: [
        .product(name: "mew-wallet-ios-extensions", package: "mew-wallet-ios-extensions"),
        .product(name: "mew-wallet-ios-logger", package: "mew-wallet-ios-logger"),
      ],
      path: "mew-wallet-ios-networking-websocket",
      resources: [
        .copy("Privacy/PrivacyInfo.xcprivacy"),
      ],
      swiftSettings: swiftSettings
    ),
    .testTarget(
      name: "mew-wallet-ios-networking-websocket-tests",
      dependencies: [
        "mew-wallet-ios-networking-websocket",
        "mew-wallet-ios-networking-test-support",
        .product(name: "mew-wallet-ios-logger", package: "mew-wallet-ios-logger"),
      ],
      path: "Tests/mew-wallet-ios-networking-websocket-tests",
      swiftSettings: swiftSettings
    ),

    // Test support: a local WebSocket server shared by both test targets. No product exposes it.
    .target(
      name: "mew-wallet-ios-networking-test-support",
      dependencies: [
        .product(name: "mew-wallet-ios-logger", package: "mew-wallet-ios-logger"),
      ],
      path: "Tests/mew-wallet-ios-networking-test-support",
      swiftSettings: swiftSettings
    ),
  ],
  swiftLanguageModes: [.v6]
)
