// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FanPilot",
    platforms: [.macOS(.v13)],
    targets: [
        // Структура обмена с драйвером AppleSMC. Описана на C, чтобы раскладка
        // в памяти гарантированно совпадала с той, что ждёт ядро (80 байт).
        .target(name: "CSMC"),
        .target(
            name: "SMCKit",
            dependencies: ["CSMC"],
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        // Приложение в строке меню (SwiftUI).
        .executableTarget(name: "FanPilot", dependencies: ["SMCKit"]),
        // Фоновая служба с правами root: только она меняет обороты.
        .executableTarget(name: "fanpilotd", dependencies: ["SMCKit"]),
    ]
)
