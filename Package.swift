// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AgentDashboardMac",
    platforms: [.macOS("15.0")],
    targets: [
        // データと操作（Claude の担当）: 直接のワークスペース・取り次ぎ・作業の一言・履歴・送信
        .target(name: "DashboardCore"),
        // 画面（Codex の担当）
        .executableTarget(name: "AgentDashboardMac", dependencies: ["DashboardCore"]),
        // 試し用: 一覧を文字で出す
        .executableTarget(name: "dashboard-dump", dependencies: ["DashboardCore"]),
    ]
)
