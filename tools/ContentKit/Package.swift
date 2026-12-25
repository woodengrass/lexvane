// swift-tools-version: 6.0
import PackageDescription

#if os(Linux)
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.4.0"),
]
let hashDependencies: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
#else
let dependencies: [Package.Dependency] = []
let hashDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "ContentKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VocabularyFormat", targets: ["VocabularyFormat"]),
        .library(name: "ContentModel", targets: ["ContentModel"]),
        .library(name: "ContentCLI", targets: ["ContentCLI"]),
        .executable(name: "contentkit", targets: ["contentkit"]),
    ],
    dependencies: dependencies,
    targets: [
        .target(name: "VocabularyFormat", dependencies: hashDependencies),
        .target(name: "ContentModel", dependencies: hashDependencies),
        .target(name: "ContentCLI", dependencies: ["ContentModel", "VocabularyFormat"]),
        .executableTarget(name: "contentkit", dependencies: ["ContentCLI", "ContentModel"]),
        .testTarget(name: "ContentKitTests", dependencies: ["ContentModel", "ContentCLI", "VocabularyFormat"]),
    ]
)
