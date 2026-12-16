// swift-tools-version:6.0
import PackageDescription
import Foundation

// Android-ядро NEXUS. Собирается Swift SDK for Android (scripts/android/build-core.sh).
// Пути к собранным OpenSSL и libssh2 передаёт build-core.sh через NEXUS_NATIVE_DIR (для нужного ABI).
// Без NEXUS_NATIVE_DIR собираются проверки на Mac: libssh2 из Homebrew (`brew install libssh2`).
let native = ProcessInfo.processInfo.environment["NEXUS_NATIVE_DIR"] ?? "/opt/homebrew/opt/libssh2"

let package = Package(
    name: "NEXUSAndroidCore",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "nexuscore", type: .dynamic, targets: ["NEXUSAndroid"]),
        .executable(name: "LogicChecks", targets: ["LogicChecks"]),
        .executable(name: "SSHChecks", targets: ["SSHChecks"])
    ],
    dependencies: [
        .package(path: "../../Vendor/SwiftTerm")
    ],
    targets: [
        .target(name: "CStb", path: "Sources/CStb", publicHeadersPath: "include"),
        .target(name: "CJNI", path: "Sources/CJNI", publicHeadersPath: "include"),
        .target(
            name: "CSSH2", path: "Sources/CSSH2", publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-I\(native)/include"])],
            linkerSettings: [.linkedLibrary("z")]
        ),
        // Логика без сети и без JNI: общие с десктопом файлы (символические ссылки) и снимки терминала.
        .target(
            name: "NEXUSLogic",
            dependencies: ["CStb", .product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/NEXUSLogic"
        ),
        .target(
            name: "NEXUSAndroid",
            dependencies: ["NEXUSLogic", "CSSH2", "CStb", "CJNI", .product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/NEXUSAndroid",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I\(native)/include"])],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-z", "-Xlinker", "max-page-size=16384", "-Xlinker", "--gc-sections",
                // Статические OpenSSL и libssh2 одной группой (порядок не важен); неразрешённые символы ломают сборку, а не запуск.
                "-Xlinker", "--start-group", "\(native)/lib/libssh2.a", "\(native)/lib/libssl.a", "\(native)/lib/libcrypto.a", "-Xlinker", "--end-group",
                "-Xlinker", "--no-undefined",
            ], .when(platforms: [.android])),
            .unsafeFlags(["-L\(native)/lib", "-lssh2"], .when(platforms: [.macOS]))]
        ),
        .executableTarget(name: "LogicChecks", dependencies: ["NEXUSLogic", .product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources/LogicChecks"),
        // SSH-слой Android против локального sshd на Mac, через тот же nexus_call, что вызывает Kotlin.
        .executableTarget(name: "SSHChecks", dependencies: ["NEXUSAndroid"], path: "Sources/SSHChecks",
                          swiftSettings: [.unsafeFlags(["-Xcc", "-I\(native)/include"])])
    ],
    // Общие файлы десктопа написаны в режиме Swift 5 (как и NEXUSKit).
    swiftLanguageModes: [.v5]
)
