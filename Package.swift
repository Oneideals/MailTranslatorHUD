// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MailTranslatorHUD",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "MailTranslatorHUD",
            targets: ["MailTranslatorHUD"]
        )
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "MailTranslatorHUD",
            dependencies: [],
            path: "Sources/MailTranslatorHUD"
        ),
        .testTarget(
            name: "MailTranslatorHUDTests",
            dependencies: ["MailTranslatorHUD"]
        )
    ]
)
