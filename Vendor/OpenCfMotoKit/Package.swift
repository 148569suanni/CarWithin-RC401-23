// swift-tools-version:5.9
// SPDX-License-Identifier: AGPL-3.0-or-later
import PackageDescription
let package = Package(name: "OpenCfMotoKit", platforms: [.iOS(.v15), .macOS(.v13)],
    products: [.library(name: "OpenCfMotoCore", targets: ["OpenCfMotoCore"])],
    targets: [.target(name: "OpenCfMotoCore"),
              .testTarget(name: "OpenCfMotoCoreTests", dependencies: ["OpenCfMotoCore"], resources: [.copy("Fixtures")])])
