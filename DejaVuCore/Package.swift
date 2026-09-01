// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "DejaVuCore",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "DejaVuCore", targets: ["DejaVuCore"])
  ],
  dependencies: [
    .package(url: "https://github.com/sqlcipher/SQLCipher.swift.git", from: "4.18.0")
  ],
  targets: [
    .target(
      name: "DejaVuCore",
      dependencies: [.product(name: "SQLCipher", package: "SQLCipher.swift")],
      swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    .testTarget(
      name: "DejaVuCoreTests",
      dependencies: ["DejaVuCore"],
      swiftSettings: [.swiftLanguageMode(.v5)]
    )
  ]
)
