// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CookYourBooksKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CookYourBooksDomain", targets: ["CookYourBooksDomain"]),
        .library(name: "CookYourBooksData", targets: ["CookYourBooksData"]),
        .library(name: "CookYourBooksSearch", targets: ["CookYourBooksSearch"]),
        .library(name: "CookYourBooksSync", targets: ["CookYourBooksSync"]),
        .library(
            name: "CookYourBooksKit",
            targets: [
                "CookYourBooksDomain",
                "CookYourBooksData",
                "CookYourBooksSearch",
                "CookYourBooksSync",
            ]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        // Pure domain model — zero third-party dependencies.
        .target(
            name: "CookYourBooksDomain",
            dependencies: []
        ),
        // High-performance GRDB.swift WAL-mode SQLite local store.
        .target(
            name: "CookYourBooksData",
            dependencies: [
                "CookYourBooksDomain",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // Hybrid FTS5 + SIMD vector cosine semantic search engine.
        .target(
            name: "CookYourBooksSearch",
            dependencies: [
                "CookYourBooksDomain",
                "CookYourBooksData",
            ]
        ),
        // Supabase sync engine: columnar MessagePack snapshots, keyset pulls,
        // FIFO outbox push, Auth/Storage/Edge Functions, and Realtime.
        .target(
            name: "CookYourBooksSync",
            dependencies: [
                "CookYourBooksDomain",
                "CookYourBooksData",
                "CookYourBooksSearch",
            ]
        ),
        // Unit & performance test suites (run on Linux CI + macOS/iOS).
        .testTarget(
            name: "CookYourBooksDomainTests",
            dependencies: ["CookYourBooksDomain"]
        ),
        .testTarget(
            name: "CookYourBooksDataTests",
            dependencies: ["CookYourBooksDomain", "CookYourBooksData"]
        ),
        .testTarget(
            name: "CookYourBooksSearchTests",
            dependencies: ["CookYourBooksDomain", "CookYourBooksData", "CookYourBooksSearch"]
        ),
        .testTarget(
            name: "CookYourBooksSyncTests",
            dependencies: ["CookYourBooksDomain", "CookYourBooksData", "CookYourBooksSearch", "CookYourBooksSync"]
        ),
    ]
)
