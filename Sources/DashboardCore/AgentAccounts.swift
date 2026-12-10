import Foundation

/// ワークスペースごとに使う Claude・Codex のアカウント（会社用・個人用など）。
/// アカウントは設定フォルダで分ける（Claude は CLAUDE_CONFIG_DIR、Codex は CODEX_HOME。どちらも各 CLI の公式のやり方）。
/// - アプリは合言葉・トークンを持たない。ログインは CLI 自身が、そのフォルダに対して行う（持ち主が1回だけ手で行う。loginCommand）
/// - 登録していない（nil）ときは「いつもの」: 今までどおり何も渡さない（~/.claude・~/.codex のまま）
/// - ワークスペースのアカウントは作るときに決め、あとから変えない（会話の記録がアカウントのフォルダの中にあるため。ユーザーさんが 2026-12-10 に決めた）
public struct AgentAccount: Codable, Equatable, Sendable, Identifiable {
    /// UUID().uuidString の形
    public let id: String
    /// 画面に出す名前（例: 個人）
    public var name: String
    /// claude か codex
    public let kind: String
    /// 設定フォルダの絶対パス
    public let folder: String

    public init(id: String = UUID().uuidString, name: String, kind: AgentKind, folder: String) {
        self.id = id
        self.name = name
        self.kind = kind.rawValue
        self.folder = folder
    }

    public var agentKind: AgentKind? { AgentKind(rawValue: kind) }
}

public enum AgentAccounts {
    /// 名前の長さの上限
    public static let maxNameLength = 30

    /// 子に渡す環境変数の名前
    public static func environmentKey(_ kind: AgentKind) -> String? {
        switch kind {
        case .claude: return "CLAUDE_CONFIG_DIR"
        case .codex: return "CODEX_HOME"
        case .watcher: return nil
        }
    }

    /// 設定フォルダの名前の頭。PermissionTriage がこの頭の名前を鍵の置き場として守るので、ほかの名前は受けない
    public static func folderPrefix(_ kind: AgentKind) -> String? {
        switch kind {
        case .claude: return ".claude"
        case .codex: return ".codex"
        case .watcher: return nil
        }
    }

    /// 打たれたフォルダを絶対パスに直す（~ は家のフォルダ）。末尾の / や . は取る
    public static func normalizedFolder(_ text: String, home: String = NSHomeDirectory()) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        if trimmed == "~" { expanded = home }
        else if trimmed.hasPrefix("~/") { expanded = home + "/" + trimmed.dropFirst(2) }
        else { expanded = trimmed }
        return (expanded as NSString).standardizingPath
    }

    /// 登録してよいか。だめなら理由（画面に出す決まった文）。folder は normalizedFolder で直したもの
    /// - 名前: 空でない・maxNameLength 字まで・改行なし・ほかのアカウントと同じでない（同じ種類の中で）
    /// - フォルダ: 家のフォルダの直下・名前が .claude-…（Claude）か .codex-…（Codex）で英数字と . _ - だけ・いつもの（.claude・.codex）でない・ほかのアカウントと同じでない
    public static func problem(name: String, kind: AgentKind, folder: String, existing: [AgentAccount],
                               home: String = NSHomeDirectory()) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = folderPrefix(kind) else { return "Claude か Codex を選んでください" }
        if trimmed.isEmpty { return "名前を入れてください" }
        if trimmed.count > maxNameLength { return "名前は \(maxNameLength) 字までにしてください" }
        if trimmed.contains(where: \.isNewline) { return "名前に改行は入れられません" }
        if existing.contains(where: { $0.kind == kind.rawValue && $0.name == trimmed }) { return "同じ名前のアカウントがあります" }
        let standardHome = (home as NSString).standardizingPath
        guard folder.hasPrefix("/"), (folder as NSString).deletingLastPathComponent == standardHome else {
            return "フォルダは家のフォルダの直下（~/\(prefix)-名前）にしてください"
        }
        let last = (folder as NSString).lastPathComponent
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard last.hasPrefix(prefix + "-"), last.count > prefix.count + 1, last.lowercased() != ".claude-plugin",
              last.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "フォルダの名前は \(prefix)-名前（英数字と . _ - だけ）にしてください"
        }
        if existing.contains(where: { $0.folder == folder }) { return "同じフォルダのアカウントがあります" }
        return nil
    }

    /// 持ち主がターミナルで1回だけ動かす、ログインの命令（フォルダを作ってから、そのフォルダに対してログインする）
    public static func loginCommand(_ account: AgentAccount) -> String? {
        guard let kind = account.agentKind, let key = environmentKey(kind) else { return nil }
        let quoted = shellQuoted(account.folder)
        let login = kind == .claude ? "claude auth login" : "codex login"
        return "mkdir -p \(quoted) && \(key)=\(quoted) \(login)"
    }

    /// いつもの設定フォルダから写すもの（ログイン・会話の記録・アカウントの情報は写さない）
    public static func settingsToCopy(_ kind: AgentKind) -> [String] {
        switch kind {
        case .claude: return ["settings.json", "CLAUDE.md", "agents", "commands", "skills"]
        case .codex: return ["config.toml", "AGENTS.md", "skills"]
        case .watcher: return []
        }
    }

    /// いつもの設定（~/.claude・~/.codex）を、アカウントのフォルダへ写す命令（持ち主が見てから動かす。アプリは写さない）。
    /// どちらかに無いもの・もうあるものには触らない（上書きしない）
    public static func copySettingsCommand(_ account: AgentAccount, home: String = NSHomeDirectory()) -> String? {
        guard let kind = account.agentKind, let prefix = folderPrefix(kind) else { return nil }
        let source = shellQuoted((home as NSString).appendingPathComponent(prefix))
        let dest = shellQuoted(account.folder)
        let names = settingsToCopy(kind).joined(separator: " ")
        return "for f in \(names); do [ -e \(source)/\"$f\" ] && [ ! -e \(dest)/\"$f\" ] && cp -R \(source)/\"$f\" \(dest)/; done"
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// アカウントの登録の保存。リポジトリの外（~/Library/Application Support/AgentDashboard/accounts.json）に置く。
/// 中身は名前・種類・フォルダの場所だけ（合言葉・トークンは入れない）
public final class AccountStore: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/accounts.json")
    }

    private let url: URL
    private let lock = NSLock()

    public init(url: URL = AccountStore.defaultURL) {
        self.url = url
    }

    struct Invalid: Error {}

    /// 無いときは空。あるのに読めない・形が違うときは投げる（ファイルには触らない）
    public func load() throws -> [AgentAccount] {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let accounts = try JSONDecoder().decode([AgentAccount].self, from: Data(contentsOf: url))
            guard accounts.allSatisfy({ UUID(uuidString: $0.id)?.uuidString == $0.id && $0.agentKind.flatMap(AgentAccounts.folderPrefix) != nil }) else {
                throw Invalid()
            }
            return accounts
        }
    }

    public func save(_ accounts: [AgentAccount]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(accounts).write(to: url, options: .atomic)
        }
    }

    /// 足す。だめなら理由を PairHubError.failed で投げる
    @discardableResult
    public func add(name: String, kind: AgentKind, folderText: String, home: String = NSHomeDirectory()) throws -> AgentAccount {
        let existing: [AgentAccount]
        do { existing = try load() } catch { throw PairHubError.failed("アカウントの一覧（accounts.json）を読めませんでした") }
        let folder = AgentAccounts.normalizedFolder(folderText, home: home)
        if let problem = AgentAccounts.problem(name: name, kind: kind, folder: folder, existing: existing, home: home) {
            throw PairHubError.failed(problem)
        }
        let account = AgentAccount(name: name.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, folder: folder)
        do { try save(existing + [account]) } catch { throw PairHubError.failed("アカウントを保存できませんでした") }
        return account
    }

    /// 外す。使っているワークスペースがあれば断る（その名前を返す）。フォルダとログインには触らない
    public func remove(id: String, pairs: PairStore) throws {
        let existing: [AgentAccount]
        do { existing = try load() } catch { throw PairHubError.failed("アカウントの一覧（accounts.json）を読めませんでした") }
        guard existing.contains(where: { $0.id == id }) else { throw PairHubError.failed("アカウントが見つかりません") }
        let stored: [StoredPair]
        do { stored = try pairs.load() } catch { throw PairHubError.failed("ワークスペースの一覧を読めなかったので、外せません") }
        let users = stored.filter { $0.claudeAccount == id || $0.codexAccount == id }.map(\.name)
        if !users.isEmpty {
            throw PairHubError.failed("ワークスペース「\(users.joined(separator: "」「"))」が使っているので、外せません")
        }
        do { try save(existing.filter { $0.id != id }) } catch { throw PairHubError.failed("アカウントを保存できませんでした") }
    }
}
