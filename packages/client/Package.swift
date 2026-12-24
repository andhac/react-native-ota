// swift-tools-version: 5.9
import PackageDescription

/// Standalone test package for Store + Resolver + Watchdog + Rollback + Verifier + Downloader.
/// Run on macOS: `swift test --package-path packages/client`
let package = Package(
  name: "RNOtaStore",
  platforms: [.iOS(.v15), .macOS(.v13)],
  products: [
    .library(name: "RNOtaStore", targets: ["RNOtaStore"]),
  ],
  targets: [
    .target(
      name: "RNOtaStore",
      path: "ios/RNOta",
      exclude: [
        "RNOta.swift",
      ],
      // The archive extractor inflates with the system zlib.
      linkerSettings: [.linkedLibrary("z")]
    ),
    .testTarget(
      name: "RNOtaStoreTests",
      dependencies: ["RNOtaStore"],
      path: "ios/RNOtaStoreTests"
    ),
  ]
)
