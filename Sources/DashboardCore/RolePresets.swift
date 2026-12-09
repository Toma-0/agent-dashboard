import Foundation

/// 役の型の1つの役（例: PJM・シナリオライター）
public struct RoleDefinition: Codable, Equatable, Sendable {
    /// 役の名前（英小文字・数字・ハイフン。相方への送り方の宛先にも使うので、この形だけ受ける）
    public let id: String
    /// 画面に出す名前
    public let name: String
    /// AI に渡す、この役がすること
    public let duty: String
    /// この役を担える種類（claude・codex）。無ければどちらでも
    public let kinds: [String]?

    public init(id: String, name: String, duty: String, kinds: [String]? = nil) {
        self.id = id
        self.name = name
        self.duty = duty
        self.kinds = kinds
    }

    /// この種類が担えるか
    public func allows(_ kind: AgentKind) -> Bool {
        kinds.map { $0.contains(kind.rawValue) } ?? (kind == .claude || kind == .codex)
    }
}

/// 役の型（例: 開発・マダミス制作）。直接のワークスペースを作るときに選び、メンバーに役を割り当てる
public struct RolePreset: Codable, Equatable, Sendable {
    /// 型の名前（英小文字・数字・ハイフン）
    public let id: String
    /// 画面に出す名前
    public let name: String
    public let roles: [RoleDefinition]

    public init(id: String, name: String, roles: [RoleDefinition]) {
        self.id = id
        self.name = name
        self.roles = roles
    }
}

/// 役の型の一覧。アプリに入っている型に、使う人が設定ファイル（role-presets.json）で足した型を加える。
/// 設定ファイルは ~/Library/Application Support/AgentDashboard/role-presets.json（direct-pairs.json と同じ場所）に置く。アプリは書かない
public enum RolePresets {
    /// 1つのワークスペースの人数の上限
    public static let maxMembers = 5

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/role-presets.json")
    }

    /// 読めなかった・受けなかった理由（画面に出す決まった文。ファイルの中身は含めない）
    public enum Problem: Equatable, Sendable, CustomStringConvertible {
        /// ファイルはあるのに読めない・JSON の形が違う
        case unreadableFile
        /// 何番目（1から）の型が、形の決まりに合わない
        case invalidPreset(index: Int)
        /// 何番目（1から）の型の名前が、前の型（アプリに入っている型も含む）と同じ
        case duplicatePreset(index: Int)

        public var description: String {
            switch self {
            case .unreadableFile: return "役の型のファイルを読めません"
            case .invalidPreset(let index): return "役の型のファイルの \(index) 番目の型は、形が合わないので使いません"
            case .duplicatePreset(let index): return "役の型のファイルの \(index) 番目の型は、名前が前の型と同じなので使いません"
            }
        }
    }

    /// アプリに入っている型
    public static let builtIn: [RolePreset] = [
        RolePreset(id: "development", name: "開発", roles: [
            RoleDefinition(id: "pjm", name: "PJM",
                           duty: "進行管理をする。作業を分けてメンバーに割り振り、進み具合を見て、止まっている作業を動かす。"),
            RoleDefinition(id: "pdm", name: "PdM",
                           duty: "何を作るかを決める。要件・仕様・優先度を決め、仕様と一緒に、画像（Codex なら画像の生成）や UI（HTML のモック・SwiftUI のコード）を作る。"),
            RoleDefinition(id: "dev", name: "実装係",
                           duty: "仕様にそって実装する。"),
            RoleDefinition(id: "review", name: "レビュー係",
                           duty: "実装をレビューし、直すところを実装係に返す。"),
        ]),
        RolePreset(id: "murder-mystery", name: "マダミス制作", roles: [
            RoleDefinition(id: "pjm", name: "PJM",
                           duty: "進行管理をする。作業を分けてメンバーに割り振り、進み具合を見て、止まっている作業を動かす。"),
            RoleDefinition(id: "writer", name: "シナリオライター",
                           duty: "事件・登場人物・各キャラクターのハンドアウトを書く。"),
            RoleDefinition(id: "graphic", name: "グラフィック",
                           duty: "キャラクターの絵・地図・証拠品などの画像を作る。", kinds: [AgentKind.codex.rawValue]),
            RoleDefinition(id: "gimmick", name: "ギミッカー",
                           duty: "トリック・謎・手がかりの仕掛けを考える。"),
            RoleDefinition(id: "debug", name: "デバッカー",
                           duty: "テストプレイをして、矛盾や解けないところが無いかを確かめ、見つけたら担当に返す。"),
        ]),
    ]

    /// アプリに入っている型と、設定ファイルの型。ファイルが無ければ、アプリに入っている型だけ（problems は空）。
    /// 形が合わない型・名前が重なる型は飛ばして、problems に入れる。ファイルには触らない
    public static func load(url: URL = RolePresets.defaultURL) -> (presets: [RolePreset], problems: [Problem]) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (builtIn, []) }
        // 型は1つずつ読む（欄が足りない・形が違う型があっても、ほかの型は使えるように）
        guard let data = try? Data(contentsOf: url), let added = try? JSONDecoder().decode([Entry].self, from: data) else {
            return (builtIn, [.unreadableFile])
        }
        var presets = builtIn
        var problems: [Problem] = []
        for (offset, entry) in added.enumerated() {
            guard let preset = entry.preset else {
                problems.append(.invalidPreset(index: offset + 1))
                continue
            }
            if !isValid(preset) {
                problems.append(.invalidPreset(index: offset + 1))
            } else if presets.contains(where: { $0.id == preset.id }) {
                problems.append(.duplicatePreset(index: offset + 1))
            } else {
                presets.append(preset)
            }
        }
        return (presets, problems)
    }

    /// 名前が英小文字で始まり、英小文字・数字・ハイフンだけで 32 文字まで
    public static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first), name.unicodeScalars.count <= 32 else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// 型の形の決まり: 名前の形・表示名がある・役が1つ以上で役の名前が重ならない・役の説明がある・種類は claude か codex を1つ以上
    public static func isValid(_ preset: RolePreset) -> Bool {
        guard isValidName(preset.id), !isBlank(preset.name), !preset.roles.isEmpty,
              Set(preset.roles.map(\.id)).count == preset.roles.count else { return false }
        return preset.roles.allSatisfy { role in
            guard isValidName(role.id), !isBlank(role.name), !isBlank(role.duty) else { return false }
            guard let kinds = role.kinds else { return true }
            return !kinds.isEmpty && kinds.allSatisfy { $0 == AgentKind.claude.rawValue || $0 == AgentKind.codex.rawValue }
        }
    }

    /// ファイルの1つの型。読めなければ preset は nil
    private struct Entry: Decodable {
        let preset: RolePreset?

        init(from decoder: Decoder) throws {
            preset = try? RolePreset(from: decoder)
        }
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
