import Foundation

/// 直接のワークスペースの中の席（#26）。種類（Claude・Codex）とは別に、1人目から順に a・b・c・d・e と呼ぶ（最大 5 人。RolePresets.maxMembers）。
/// ほかの人への送り方（notify.sh の宛先）・作業の一言（set-task.sh）の名前にも使う
public enum MemberRole: String, CaseIterable, Sendable {
    case a, b, c, d, e
}

/// 直接のワークスペースの1人（役・種類・会話）
public struct StoredMember: Codable, Equatable, Sendable {
    /// a〜e
    public let role: String
    /// claude か codex
    public let kind: String
    /// Claude の session_id・Codex の threadId
    public var conversation: String?
    /// 動いた版（記録だけ）
    public var version: String?
    /// 担当の役の名前（ワークスペースの役の型の役。例: pdm）。無ければ担当なし
    public var duty: String?
    /// 持ち主が選んだモデル（#135。Claude は --model、Codex は thread/start・thread/resume の model に渡す）。無ければ各 CLI の決まりのまま
    public var model: String?
    /// 作成時に役から決めた推論量。指定のない組では各 CLI に任せる
    public var effort: String?

    public init(role: String, kind: String, conversation: String? = nil, version: String? = nil, duty: String? = nil,
                model: String? = nil) {
        self.role = role
        self.kind = kind
        self.conversation = conversation
        self.version = version
        self.duty = duty
        self.model = model
    }
}

/// 組に保存できる承認方法。フルアクセスは本人確認した接続に限る。
public enum WorkspaceAccess: String, Codable, Sendable {
    case ask, delegated

    public var mode: MemberAccess {
        switch self {
        case .ask: .ask
        case .delegated: .delegated
        }
    }
}

/// 直接の組の保存。リポジトリの外（~/Library/Application Support/AgentDashboard/direct-pairs.json）に置く。秘密は入れない
public struct StoredPair: Codable, Equatable, Sendable {
    /// 頭（direct:）なしの UUID
    public let id: String
    public var name: String
    public var folder: String
    /// Claude＋Codex の組の会話（#26 より前の形。Claude＋Codex の組では members と同じ値を入れ続ける）
    public var claudeSession: String?
    public var codexThread: String?
    /// 動いた版（記録だけ。版が変わったときの知らせは、まだ作っていない）
    public var claudeVersion: String?
    public var codexVersion: String?
    /// 役ごとの種類・会話（#26）。無い（#26 より前の保存）ときは、a が Claude・b が Codex
    public var members: [StoredMember]?
    /// アプリが作った worktree の元のリポジトリ（#67）。folder がその worktree。外すとき、変更が無ければ worktree を消す
    public var worktreeRepository: String?
    /// 役の型の名前（例: development）。無ければ役の決まりを渡さない。型の中身は開くたびに読み直す
    public var preset: String?
    /// その worktree に Git LFS のファイルがある（#84）。アプリは LFS を動かさずに作るので、中身の代わりにポインタが入っている。
    /// 開くたびに、子に「中身は git lfs pull で取る」と伝える
    public var worktreeLFS: Bool?
    /// ワークスペースを作ったときのフォルダの HEAD のコミット。変更の一覧で「作ってから全部」の比べる元にする。
    /// この欄より前に作ったワークスペース・リポジトリでない・コミットが無いときは nil（「コミット前だけ」で見る）
    public var baseCommit: String?
    /// Claude・Codex の人が使うアカウント（AgentAccount の id。AccountStore に登録したもの）。無ければいつもの（何も渡さない）。
    /// 作るときに決め、あとから変えない（会話の記録がアカウントのフォルダの中にあるため）
    public var claudeAccount: String?
    public var codexAccount: String?
    public var useEditor: Bool?
    public var defaultAccess: WorkspaceAccess?

    /// 役 a・b・c… の順の人。members が無いときは、前の形の値から作る（a が Claude、b が Codex の2人）
    public var resolvedMembers: [StoredMember] {
        if let members { return MemberRole.allCases.compactMap { role in members.first { $0.role == role.rawValue } } }
        return [StoredMember(role: MemberRole.a.rawValue, kind: AgentKind.claude.rawValue, conversation: claudeSession, version: claudeVersion),
                StoredMember(role: MemberRole.b.rawValue, kind: AgentKind.codex.rawValue, conversation: codexThread, version: codexVersion)]
    }

    /// members が無いか、2〜5 人で、役が a から順に1人ずつ（a・b、a・b・c…）、種類が claude か codex
    var hasValidMembers: Bool {
        guard let members else { return true }
        let roles = MemberRole.allCases.prefix(members.count).map(\.rawValue)
        return (2...RolePresets.maxMembers).contains(members.count) && Set(members.map(\.role)) == Set(roles)
            && members.allSatisfy { $0.kind == AgentKind.claude.rawValue || $0.kind == AgentKind.codex.rawValue }
    }

    /// 会話の ID と版を、役のところに記録する。legacy なら前の形の欄（claudeSession など）にも入れる
    /// （Claude＋Codex の組だけ。同じ種類が2人の組は、前の形では表せないので入れない）
    mutating func record(role: MemberRole, conversation: String?, version: String?, legacy: Bool) {
        var list = resolvedMembers
        guard let index = list.firstIndex(where: { $0.role == role.rawValue }) else { return }
        list[index].conversation = conversation
        list[index].version = version
        members = list
        guard legacy else { return }
        if list[index].kind == AgentKind.claude.rawValue {
            claudeSession = conversation
            claudeVersion = version
        } else {
            codexThread = conversation
            codexVersion = version
        }
    }

    /// 役の人のモデルを記録する（#135。nil は各 CLI の決まりに戻す）
    mutating func setModel(role: MemberRole, model: String?) {
        var list = resolvedMembers
        guard let index = list.firstIndex(where: { $0.role == role.rawValue }) else { return }
        list[index].model = model
        members = list
    }
}

public final class PairStore: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/direct-pairs.json")
    }

    private let url: URL
    private let lock = NSLock()

    public init(url: URL = PairStore.defaultURL) {
        self.url = url
    }

    /// 組の ID の形（UUID().uuidString と同じ、大文字の UUID）か。作業用の場所の名前にも使うので、ほかの形は受けない（189番 必須2）
    public static func isValidId(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString == id
    }

    struct InvalidId: Error {}

    /// 無いときは空。あるのに読めない・形が違う・ID が UUID の形でないときは投げる（ファイルには触らない。182番 必須1・189番 必須2）
    public func load() throws -> [StoredPair] {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let data = try Data(contentsOf: url)
            let pairs = try JSONDecoder().decode([StoredPair].self, from: data)
            guard pairs.allSatisfy({ Self.isValidId($0.id) }) else { throw InvalidId() }
            // 役と種類の形が違うもの（#26）も、読めなかった扱いにする（ファイルには触らない）
            guard pairs.allSatisfy(\.hasValidMembers) else { throw InvalidId() }
            return pairs
        }
    }

    public func save(_ pairs: [StoredPair]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(pairs).write(to: url, options: .atomic)
        }
    }
}
