// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NEXUS",
    defaultLocalization: "ru",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "NEXUS", targets: ["NEXUS"])
    ],
    dependencies: [
        // Эмулятор терминала (ТЗ §23). Версия закреплена.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6")
    ],
    targets: [
        // Вся логика и UI живут в библиотеке, чтобы их можно было тестировать.
        .target(
            name: "NEXUSKit",
            dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/NEXUSKit",
            resources: [.process("Resources"), .copy("Agent")]
        ),
        // Тонкая точка входа приложения.
        .executableTarget(
            name: "NEXUS",
            dependencies: ["NEXUSKit"],
            path: "Sources/NEXUS"
        ),
        // Автоматические проверки. На машине без Xcode нет XCTest/Swift Testing,
        // поэтому проверки — обычный исполняемый таргет: `swift run NEXUSChecks`.
        .executableTarget(
            name: "NEXUSChecks",
            dependencies: ["NEXUSKit"],
            path: "Sources/NEXUSChecks"
        )
    ]
)
