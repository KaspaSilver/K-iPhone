// swift-tools-version:5.9
//
// K's own copy of BoringSSL's X-Wing, ML-KEM and ML-DSA, for iPhones on iOS 16 to 25, where CryptoKit
// has neither (QUANTUM_SAFE_CHATS_BUILD.md). iOS 26 and later use CryptoKit.
//
// Sources/CKPQBoringSSL is swift-crypto 4.5.0's vendored BoringSSL (commit
// 0226f30467f540a3f62ef48d453f93927da199b6, see its hash.txt) with every "CCryptoBoringSSL" renamed
// "CKPQBoringSSL", file names included, so its symbols can't clash with the copies swift-crypto and
// swift-nio-ssl already link. scripts/update_kpq_boringssl.sh redoes it from a newer swift-crypto.

import PackageDescription

let package = Package(
    name: "KPostQuantum",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "KPostQuantum", targets: ["KPostQuantum"]),
    ],
    targets: [
        .target(
            name: "CKPQBoringSSL",
            exclude: [
                "hash.txt",
                // networking BIOs: nothing here uses them
                "crypto/bio/connect.cc",
                "crypto/bio/socket_helper.cc",
                "crypto/bio/socket.cc",
            ],
            resources: [.copy("PrivacyInfo.xcprivacy")],
            // BoringSSL's own code, unchanged: its narrowing conversions are upstream's to look after
            cSettings: [.unsafeFlags(["-Wno-shorten-64-to-32"])],
            cxxSettings: [.unsafeFlags(["-Wno-shorten-64-to-32"])]
        ),
        .target(name: "CKPQShims", dependencies: ["CKPQBoringSSL"]),
        .target(name: "KPostQuantum", dependencies: ["CKPQShims"]),
        .testTarget(name: "KPostQuantumTests", dependencies: ["KPostQuantum"]),
    ],
    cxxLanguageStandard: .cxx17
)
