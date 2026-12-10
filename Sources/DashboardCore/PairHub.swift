import Foundation

// 画面の入口（167番 2〜4節、178番と追記1）。
// 画面は組・状態・履歴・答えを待つ要求・送る・答える・許可／拒否・止める・端末の操作を、PairHub からだけ使う。
// PairHub は組の ID の頭（cmux: / direct:）で持ち主を決め、ほかの持ち主には渡さない。

public enum PairOrigin: String, Sendable, Hashable {
    case cmux
    case direct

    var prefix: String { rawValue + ":" }
}

/// cmux のペインを見分ける6項目のうち、種類以外の5つ（種類は TargetKey.agent）。今の画面の照らし合わせ（DashboardModel.swift:54-60）と同じ
public struct CmuxPane: Hashable, Sendable {
    public let surfaceRef: String
    public let workspaceRef: String
    public let workspaceId: String?
    public let paneRef: String
    public let tty: String

    public init(_ agent: Agent) {
        surfaceRef = agent.surfaceRef
        workspaceRef = agent.workspaceRef
        workspaceId = agent.workspaceId
        paneRef = agent.paneRef
        tty = agent.tty
    }

    func matches(_ agent: Agent) -> Bool {
        agent.surfaceRef == surfaceRef && agent.workspaceRef == workspaceRef && agent.workspaceId == workspaceId
            && agent.paneRef == paneRef && agent.tty == tty
    }
}

/// 送り先。確認を開いた時点の値を持ち、送る直前に持ち主が照らし合わせる（169番 必須1）
public struct TargetKey: Hashable, Sendable {
    public let pairId: String
    public let agent: AgentKind
    /// 直接: つなぎの世代。cmux: 0
    public let generation: Int
    /// 直接: Claude の session_id／Codex の threadId（まだ分からなければ nil）。cmux: surfaceRef
    public let conversation: String?
    /// cmux だけ
    public let pane: CmuxPane?
    /// 直接だけ。役（a・b。#26）。同じ種類が2人いても1人に決まる
    public let role: String?

    public init(pairId: String, agent: AgentKind, generation: Int, conversation: String?, pane: CmuxPane?, role: String? = nil) {
        self.pairId = pairId
        self.agent = agent
        self.generation = generation
        self.conversation = conversation
        self.pane = pane
        self.role = role
    }
}

/// 答えを待つ要求の見分け
public struct RequestKey: Hashable, Sendable {
    public let target: TargetKey
    public let requestId: String

    public init(target: TargetKey, requestId: String) {
        self.target = target
        self.requestId = requestId
    }
}

/// 確認を開いた時点の様子。送る直前に今の様子と比べる（今の画面の changedStatus・changedQuestion と同じ確かめ）
public struct SendCheck: Equatable, Sendable {
    public let status: AgentStatus
    public let waitingReason: WaitingReason?
    /// 選択肢の画面に送るとき（force）だけ。確認時の画面の末尾
    public let screenTail: [String]?

    public init(status: AgentStatus, waitingReason: WaitingReason?, screenTail: [String]?) {
        self.status = status
        self.waitingReason = waitingReason
        self.screenTail = screenTail
    }
}

/// 答えを待つ要求（質問・許可・扱えない要求）
public struct PendingRequest: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case question([QuestionItem])
        /// allowable が false なら拒否だけできる
        case permission(tool: String, command: String?, cwd: String?, detail: String?, allowable: Bool)
        /// どちらにも安全に当てはめられない要求。表示はするが、許可はできない
        case unsupported(String)
    }

    public struct QuestionItem: Equatable, Sendable {
        /// 答えの鍵。cmux は並び順の番号（"0"・"1"…）
        public let id: String
        public let header: String?
        public let text: String
        /// 空のときは文章で答える
        public let options: [String]
        public let multiSelect: Bool
        /// 選択肢のほかに自分で書いてよいか
        public let allowsOther: Bool
        /// 秘密の入力。答えを下書き・履歴に残さないこと
        public let isSecret: Bool
    }

    public var id: RequestKey { key }
    public let key: RequestKey
    public let kind: Kind
    public let date: Date?
    /// cmux だけ。今の答え方（記録の質問・選択肢の画面・文の質問）を保つため
    public let cmuxOrigin: InputRequest.Origin?
    /// 直接のワークスペースの許可の求めだけ。持ち主に回した理由（PermissionTriage）。画面に出す決まった文
    public internal(set) var triage: PermissionTriage.Verdict? = nil
    /// 直接のワークスペースの許可の求めだけ。AI の説明（PermissionJudge）。AI の文なので「開く」の中だけに出す
    public internal(set) var advice: PermissionAdvice? = nil
}

public enum MemberConnection: Equatable, Sendable {
    /// 起動の途中（Codex は会話の用意を待つ）。この間は送れない
    case connecting
    case connected
    case disconnected(String)
    case failed(String)
}

/// 組の中の1人の様子
public struct MemberState: Equatable, Sendable {
    public let target: TargetKey
    public let status: AgentStatus
    public let connection: MemberConnection
    public let contextPercent: Double?
    public let fiveHour: Double?
    public let sevenDay: Double?
    public let task: String?
    /// 作業の進み具合（済んだ数/全体）。AI が書いていなければ nil
    public let progress: TaskProgress?
    /// 古い順。画面は先頭を1つずつ出す
    public let pending: [PendingRequest]
    /// cmux だけ。端末の末尾・sections など、今の表示を続けるため
    public let cmuxAgent: Agent?
    /// 直接の組だけ。担当の役の画面に出す名前（例: PdM）。担当なし・役の型が無い・まだ開いていないときは nil
    public var duty: String? = nil
}

public struct PairCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// 末尾を読む・キーを送る（cmux の組だけ）
    public static let terminal = PairCapabilities(rawValue: 1 << 0)
    /// 閉じる・一覧から外す・開き直す（直接の組だけ）
    public static let manage = PairCapabilities(rawValue: 1 << 1)
}

public struct PairState: Identifiable, Equatable, Sendable {
    /// 持ち主の頭つき（"cmux:…"・"direct:…"）
    public let id: String
    public let name: String
    public let origin: PairOrigin
    /// 直接の組だけ
    public let folder: String?
    public let members: [MemberState]
    public let capabilities: PairCapabilities
    /// cmux だけ。見張りのワークスペース名
    public let watchedBy: String?
}

public struct PairSnapshot: Equatable, Sendable {
    /// 集め直すたびに増える
    public let revision: Int
    public let pairs: [PairState]
    /// 持ち主ごとの失敗。その持ち主の組だけに関わる（全体を失敗にしない）
    public let sourceErrors: [PairOrigin: String]
}

/// 入口の失敗。画面に出す文は、送る本文を含まない決まった文だけ
public enum PairHubError: Error, Equatable, CustomStringConvertible {
    /// 宛先が置き換わった・つなぎ直した・返信先と宛先が合わない
    case staleTarget
    /// もう答えられない要求・同じ要求を処理中
    case staleRequest
    /// 宛先の状態・待っている理由が変わった
    case changedStatus
    /// 宛先の質問・確認画面が変わった
    case changedQuestion
    /// その組ではできない操作
    case notSupported
    case notFound
    /// 答えの形が要求と合わない
    case invalidAnswer
    /// 持ち主から返った失敗の説明（本文は入れない）
    case failed(String)

    public var description: String {
        switch self {
        case .staleTarget: return "送信先が変わりました。もう一度確かめてから送ってください。"
        case .staleRequest: return "その要求にはもう答えられません。"
        case .changedStatus: return "宛先の状態が変わりました。送信内容をもう一度確認してください。"
        case .changedQuestion: return "宛先の質問・確認画面が変わりました。送信内容をもう一度確認してください。"
        case .notSupported: return "このワークスペースではできない操作です。"
        case .notFound: return "ワークスペースが見つかりません。"
        case .invalidAnswer: return "答えの形が質問と合いません。"
        case .failed(let text): return text
        }
    }
}

/// 持ち主（cmux・直接）が守る約束
public protocol PairSource: AnyObject, Sendable {
    var origin: PairOrigin { get }
    func snapshot() async throws -> [PairState]
    func history(pairId: String) async -> [PairMessage]
    func send(_ text: String, attachments: [String], to target: TargetKey, replyTo: RequestKey?, check: SendCheck?) async throws
    func answer(_ key: RequestKey, answers: [String: [String]]) async throws
    func decide(_ key: RequestKey, allow: Bool) async throws
    func interrupt(_ target: TargetKey) async throws
    /// 組は出せるが知らせたいこと（保存の失敗など）。無ければ nil
    func warning() async -> String?
}

extension PairSource {
    public func warning() async -> String? { nil }
}

/// 画面の末尾を読める持ち主（cmux は端末の画面、直接の組は会話・道具・状態から作った行。284番）
public protocol ScreenPairSource: PairSource {
    func readScreen(_ target: TargetKey, lines: Int) async throws -> [String]
}

/// 端末の操作ができる持ち主（cmux だけ。178番 追記1 任意1）
public protocol TerminalPairSource: ScreenPairSource {
    func sendKey(_ key: String, to target: TargetKey, replyTo: RequestKey?, check: SendCheck?) async throws
}

/// 直接の組の組み合わせ（#27。Gemini は外した: #24 のコメント 2026-12-09）
public enum PairCombination: String, CaseIterable, Sendable {
    case claudeCodex, claudeClaude, codexCodex

    /// 役 a の種類
    public var a: AgentKind { self == .codexCodex ? .codex : .claude }
    /// 役 b の種類
    public var b: AgentKind { self == .claudeClaude ? .claude : .codex }
    /// 画面に出す名前
    public var label: String {
        switch self {
        case .claudeCodex: return "Claude ＋ Codex"
        case .claudeClaude: return "Claude ＋ Claude"
        case .codexCodex: return "Codex ＋ Codex"
        }
    }
}

/// 直接の組を管理できる持ち主
public protocol ManagedPairSource: PairSource {
    func createPair(name: String, folder: URL, a: AgentKind, b: AgentKind, worktree: Bool) async throws -> String
    /// 人数（2〜5）・種類・役の型・担当を決めて作る（members は役 a・b・c… の順。preset が nil なら duties は空）
    func createPair(name: String, folder: URL, members: [AgentKind], preset: String?, duties: [String?], worktree: Bool) async throws -> String
    func openPair(_ pairId: String) async throws
    func closePair(_ pairId: String) async throws
    func removePair(_ pairId: String) async throws
    func renamePair(_ pairId: String, name: String) async throws
}

public actor PairHub {
    private let sources: [PairSource]
    private var revision = 0
    /// 処理中の答え・許可（同じ鍵の2回目を断る。178番 追記1 必須2）
    private var inFlight: Set<RequestKey> = []

    public init(sources: [PairSource]) {
        self.sources = sources
    }

    /// 持ち主ごとに集める。失敗はその持ち主の sourceErrors に入れ、ほかの持ち主は続ける
    public func snapshot() async -> PairSnapshot {
        var pairs: [PairState] = []
        var errors: [PairOrigin: String] = [:]
        for source in sources {
            do {
                pairs += try await source.snapshot()
                if let warning = await source.warning() { errors[source.origin] = warning }
            } catch {
                errors[source.origin] = (error as? CustomStringConvertible)?.description ?? "読めませんでした"
            }
        }
        revision += 1
        return PairSnapshot(revision: revision, pairs: pairs, sourceErrors: errors)
    }

    public func history(pairId: String) async -> [PairMessage] {
        guard let source = source(for: pairId) else { return [] }
        return await source.history(pairId: pairId)
    }

    public func send(_ text: String, attachments: [String] = [], to target: TargetKey, replyTo: RequestKey? = nil,
                     check: SendCheck? = nil) async throws {
        if let replyTo, replyTo.target != target { throw PairHubError.staleTarget }
        let source = try owner(target.pairId)
        // 返信先つきの文は、その要求への答えとして確定する操作なので、同じ鍵の2回目を断る（180番 必須1）
        if let replyTo { try reserve(replyTo) }
        defer { if let replyTo { inFlight.remove(replyTo) } }
        try await source.send(text, attachments: attachments, to: target, replyTo: replyTo, check: check)
    }

    public func answer(_ key: RequestKey, answers: [String: [String]]) async throws {
        let source = try owner(key.target.pairId)
        try reserve(key)
        defer { inFlight.remove(key) }
        try await source.answer(key, answers: answers)
    }

    public func decide(_ key: RequestKey, allow: Bool) async throws {
        let source = try owner(key.target.pairId)
        try reserve(key)
        defer { inFlight.remove(key) }
        try await source.decide(key, allow: allow)
    }

    public func interrupt(_ target: TargetKey) async throws {
        try await owner(target.pairId).interrupt(target)
    }

    // MARK: - 端末の操作（cmux の組だけ）

    public func readScreen(_ target: TargetKey, lines: Int) async throws -> [String] {
        guard let source = try owner(target.pairId) as? ScreenPairSource else { throw PairHubError.notSupported }
        return try await source.readScreen(target, lines: lines)
    }

    /// キーは選択肢の中の移動として扱い、要求を片づけたことにはしない
    public func sendKey(_ key: String, to target: TargetKey, replyTo: RequestKey? = nil, check: SendCheck? = nil) async throws {
        if let replyTo, replyTo.target != target { throw PairHubError.staleTarget }
        guard let source = try owner(target.pairId) as? TerminalPairSource else { throw PairHubError.notSupported }
        try await source.sendKey(key, to: target, replyTo: replyTo, check: check)
    }

    // MARK: - 直接の組だけ

    /// 作る。組み合わせを省くと Claude ＋ Codex（#27）。worktree が true なら、選んだリポジトリの隣に worktree を作る（#67）
    public func createDirectPair(name: String, folder: URL, combination: PairCombination = .claudeCodex,
                                 worktree: Bool = false) async throws -> String {
        try await managed().createPair(name: name, folder: folder, a: combination.a, b: combination.b, worktree: worktree)
    }

    /// 人数・種類・役の型・担当を決めて作る（members は役 a・b・c… の順の種類。duties は members と同じ順の担当の役の名前で、nil は担当なし）
    public func createDirectPair(name: String, folder: URL, members: [AgentKind], preset: String?, duties: [String?],
                                 worktree: Bool = false) async throws -> String {
        try await managed().createPair(name: name, folder: folder, members: members, preset: preset, duties: duties, worktree: worktree)
    }

    /// 保存した会話で、つなぎ直す
    public func openDirectPair(_ pairId: String) async throws {
        try await managed(pairId).openPair(pairId)
    }

    /// つなぎを止める。一覧と保存は残す
    public func closeDirectPair(_ pairId: String) async throws {
        try await managed(pairId).closePair(pairId)
    }

    /// つなぎを止めて、一覧と保存から外す。会話の記録は消さない（179番 必須3）
    public func removeDirectPair(_ pairId: String) async throws {
        try await managed(pairId).removePair(pairId)
    }

    /// 組の名前を変える（保存も変える）
    public func renameDirectPair(_ pairId: String, name: String) async throws {
        try await managed(pairId).renamePair(pairId, name: name)
    }

    // MARK: - 振り分け

    private func source(for pairId: String) -> PairSource? {
        sources.first { pairId.hasPrefix($0.origin.prefix) }
    }

    private func owner(_ pairId: String) throws -> PairSource {
        guard let source = source(for: pairId) else { throw PairHubError.notFound }
        return source
    }

    private func managed(_ pairId: String? = nil) throws -> ManagedPairSource {
        let found: PairSource?
        if let pairId { found = source(for: pairId) } else { found = sources.first { $0.origin == .direct } }
        guard let source = found as? ManagedPairSource else { throw PairHubError.notSupported }
        return source
    }

    private func reserve(_ key: RequestKey) throws {
        guard !inFlight.contains(key) else { throw PairHubError.staleRequest }
        inFlight.insert(key)
    }
}
