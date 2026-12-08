import Foundation

/// 直接つなぐ組の持ち主（167番 3節、178番）。組ごとに Claude と Codex のつなぎを持つ。
/// - 知らせを読み続ける処理（Task）が、状態・発言・要求・使用率を組の様子に入れる。答え待ちで止めない
/// - つなぎ直すと世代が変わり、前の TargetKey・RequestKey は staleTarget・staleRequest
/// - 会話の ID が分かったら PairStore に保存し、openPair で再開する
/// - 履歴は、このアプリが開いている間に送ったもの・届いた発言だけ（再開前の会話は出ない。178番 D）
/// - 相方への取り次ぎは、まだ作らない（やり方が決まっていない。178番 D）
public actor DirectSource: ManagedPairSource {
    /// つなぎを作る（試しでは、ふりに差し替える）
    public struct Factory: Sendable {
        public var claude: @Sendable () -> AgentConnection
        public var codex: @Sendable () -> AgentConnection

        public static let live = Factory(claude: { ClaudeConnection() }, codex: { CodexConnection() })

        public init(claude: @escaping @Sendable () -> AgentConnection, codex: @escaping @Sendable () -> AgentConnection) {
            self.claude = claude
            self.codex = codex
        }
    }

    private struct Member {
        var connection: AgentConnection?
        var generation = 0
        var conversation: String?
        var status = AgentStatus.idle
        var state = MemberConnection.disconnected("開いていません")
        var contextPercent: Double?
        var fiveHour: Double?
        var sevenDay: Double?
        /// 届いた順
        var pending: [ConnectionRequest] = []
        var pendingDates: [String: Date] = [:]
    }

    private struct Runtime {
        var stored: StoredPair
        var members: [AgentKind: Member] = [.claude: Member(), .codex: Member()]
        var messages: [PairMessage] = []
    }

    public nonisolated let origin = PairOrigin.direct
    private let store: PairStore
    private let factory: Factory
    private var pairs: [String: Runtime] = [:]
    private var order: [String] = []

    public init(store: PairStore = PairStore(), factory: Factory = .live) {
        self.store = store
        self.factory = factory
        for stored in store.load() {
            pairs[stored.id] = Runtime(stored: stored)
            order.append(stored.id)
        }
    }

    // MARK: - 様子

    public func snapshot() async throws -> [PairState] {
        order.compactMap { id in pairs[id].map { state(id, $0) } }
    }

    private func state(_ id: String, _ runtime: Runtime) -> PairState {
        let pairId = PairOrigin.direct.prefix + id
        let members = [AgentKind.claude, .codex].map { kind -> MemberState in
            let m = runtime.members[kind] ?? Member()
            let target = TargetKey(pairId: pairId, agent: kind, generation: m.generation, conversation: m.conversation, pane: nil)
            let pending = m.pending.map { Self.pending($0, target: target, date: m.pendingDates[$0.id]) }
            return MemberState(target: target, status: m.status, connection: m.state, contextPercent: m.contextPercent,
                               fiveHour: m.fiveHour, sevenDay: m.sevenDay, task: nil, pending: pending, cmuxAgent: nil)
        }
        return PairState(id: pairId, name: runtime.stored.name, origin: .direct, folder: runtime.stored.folder,
                         members: members, capabilities: .manage, watchedBy: nil)
    }

    /// つなぎの要求を PendingRequest に移しかえる。質問の ID は並び順の番号
    static func pending(_ request: ConnectionRequest, target: TargetKey, date: Date?) -> PendingRequest {
        let kind: PendingRequest.Kind
        switch request.kind {
        case .question(let questions):
            kind = .question(questions.enumerated().map { index, q in
                PendingRequest.QuestionItem(id: String(index), header: q.header, text: q.text, options: q.options,
                                            multiSelect: q.multiSelect, allowsOther: false, isSecret: false)
            })
        case .permission(let tool, let command, let cwd, let detail):
            kind = .permission(tool: tool, command: command, cwd: cwd, detail: detail, allowable: request.allowable)
        case .unsupported(let name):
            kind = .unsupported(name)
        }
        return PendingRequest(key: RequestKey(target: target, requestId: request.id), kind: kind, date: date, cmuxOrigin: nil)
    }

    public func history(pairId: String) async -> [PairMessage] {
        guard let id = Self.rawId(pairId) else { return [] }
        return pairs[id]?.messages ?? []
    }

    // MARK: - 組を作る・開く・閉じる・外す

    public func createPair(name: String, folder: URL) async throws -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw PairHubError.failed("フォルダが見つかりません")
        }
        let id = UUID().uuidString
        pairs[id] = Runtime(stored: StoredPair(id: id, name: name, folder: folder.path))
        order.append(id)
        try persist()
        try await openPair(PairOrigin.direct.prefix + id)
        return PairOrigin.direct.prefix + id
    }

    /// つなぎ直す（開いていれば止めてから）。保存した会話の ID があれば再開する
    public func openPair(_ pairId: String) async throws {
        guard let id = Self.rawId(pairId), let runtime = pairs[id] else { throw PairHubError.notFound }
        let folder = URL(fileURLWithPath: runtime.stored.folder)
        for kind in [AgentKind.claude, .codex] {
            runtime.members[kind]?.connection?.stop()
            let connection = kind == .claude ? factory.claude() : factory.codex()
            var member = Member()
            member.connection = connection
            member.generation = connection.generation
            member.conversation = kind == .claude ? runtime.stored.claudeSession : runtime.stored.codexThread
            member.state = .connecting
            member.status = .idle
            pairs[id]?.members[kind] = member
            let generation = connection.generation
            Task { [weak self] in
                for await event in connection.events {
                    await self?.apply(id: id, kind: kind, generation: generation, event: event)
                }
            }
            let resume = member.conversation
            // 起動は時間がかかる（Codex は会話の用意を待つ）ので、画面の外の処理で行う
            Task.detached { [weak self] in
                do {
                    try connection.start(folder: folder, resume: resume)
                    await self?.markConnected(id: id, kind: kind, generation: generation)
                } catch {
                    let text = (error as? CustomStringConvertible)?.description ?? "起動できませんでした"
                    await self?.markFailed(id: id, kind: kind, generation: generation, reason: text)
                }
            }
        }
    }

    /// つなぎを止める。一覧と保存は残す
    public func closePair(_ pairId: String) async throws {
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        for kind in [AgentKind.claude, .codex] {
            pairs[id]?.members[kind]?.connection?.stop()
        }
    }

    /// つなぎを止めて、一覧と保存から外す。会話の記録は消さない（179番 必須3）
    public func removePair(_ pairId: String) async throws {
        try await closePair(pairId)
        guard let id = Self.rawId(pairId) else { return }
        pairs[id] = nil
        order.removeAll { $0 == id }
        try persist()
    }

    // MARK: - 送る・答える

    public func send(_ text: String, attachments: [String], to target: TargetKey, replyTo: RequestKey?,
                     check: SendCheck?) async throws {
        // 画像は、Claude 側をまだ試していないので受けない。直接の組の要求は answer・decide で答える
        guard attachments.isEmpty, replyTo == nil else { throw PairHubError.notSupported }
        let (id, connection) = try current(target)
        pairs[id]?.messages.append(PairMessage(source: target.agent, from: .user, to: .agent(target.agent), text: text, date: Date()))
        try await Self.run { try connection.send(text) }
    }

    public func answer(_ key: RequestKey, answers: [String: [String]]) async throws {
        let (id, connection) = try current(key.target)
        guard let request = pairs[id]?.members[key.target.agent]?.pending.first(where: { $0.id == key.requestId }) else {
            throw PairHubError.staleRequest
        }
        guard case .question(let questions) = request.kind else { throw PairHubError.invalidAnswer }
        // 番号 → 質問の文に戻す。全問に1つずつ（複数選べる質問は「、」でつなぐ。Claude での形はまだ確かめていない）
        guard Set(answers.keys) == Set(questions.indices.map(String.init)) else { throw PairHubError.invalidAnswer }
        var byText: [String: String] = [:]
        for (index, q) in questions.enumerated() {
            let chosen = answers[String(index)] ?? []
            guard !chosen.isEmpty, q.multiSelect || chosen.count == 1 else { throw PairHubError.invalidAnswer }
            byText[q.text] = chosen.joined(separator: "、")
        }
        let generation = key.target.generation, requestId = key.requestId
        try await Self.run { try connection.answer(requestId: requestId, generation: generation, answers: byText) }
    }

    public func decide(_ key: RequestKey, allow: Bool) async throws {
        let (_, connection) = try current(key.target)
        let generation = key.target.generation, requestId = key.requestId
        try await Self.run { try connection.decide(requestId: requestId, generation: generation, allow: allow) }
    }

    public func interrupt(_ target: TargetKey) async throws {
        let (_, connection) = try current(target)
        try await Self.run { try connection.interrupt() }
    }

    // MARK: - 中

    static func rawId(_ pairId: String) -> String? {
        pairId.hasPrefix(PairOrigin.direct.prefix) ? String(pairId.dropFirst(PairOrigin.direct.prefix.count)) : nil
    }

    /// 宛先が今のつなぎ（同じ世代・同じ会話）か。違えば staleTarget
    private func current(_ target: TargetKey) throws -> (String, AgentConnection) {
        guard let id = Self.rawId(target.pairId), let member = pairs[id]?.members[target.agent],
              let connection = member.connection, member.state == .connected,
              member.generation == target.generation, member.conversation == target.conversation else {
            throw PairHubError.staleTarget
        }
        return (id, connection)
    }

    /// つなぎの呼び出しは書き込みを待つので、画面の外の処理で行い、失敗を入口の言葉に直す
    private static func run(_ body: @escaping @Sendable () throws -> Void) async throws {
        do { try await Task.detached(priority: .userInitiated, operation: body).value } catch let error as ConnectionError {
            switch error {
            case .staleRequest: throw PairHubError.staleRequest
            case .wrongAnswerKind: throw PairHubError.invalidAnswer
            case .notRunning: throw PairHubError.staleTarget
            default: throw PairHubError.failed(error.description)
            }
        }
    }

    private func persist() throws {
        try store.save(order.compactMap { pairs[$0]?.stored })
    }

    /// 起動し終えた。途中で切れていなければ「つながっている」にする
    private func markConnected(id: String, kind: AgentKind, generation: Int) {
        guard pairs[id]?.members[kind]?.generation == generation, pairs[id]?.members[kind]?.state == .connecting else { return }
        pairs[id]?.members[kind]?.state = .connected
    }

    private func markFailed(id: String, kind: AgentKind, generation: Int, reason: String) {
        guard pairs[id]?.members[kind]?.generation == generation else { return }
        pairs[id]?.members[kind]?.state = .failed(reason)
    }

    /// 知らせを組の様子に入れる。世代が違う（つなぎ直した前の）知らせは捨てる
    private func apply(id: String, kind: AgentKind, generation: Int, event: ConnectionEvent) {
        guard var member = pairs[id]?.members[kind], member.generation == generation else { return }
        switch event {
        case .started(let sessionId, let version, _):
            member.conversation = sessionId
            if kind == .claude {
                pairs[id]?.stored.claudeSession = sessionId
                pairs[id]?.stored.claudeVersion = version
            } else {
                pairs[id]?.stored.codexThread = sessionId
                pairs[id]?.stored.codexVersion = version
            }
            try? persist()
        case .status(let status):
            member.status = status
        case .message(let message):
            pairs[id]?.messages.append(PairMessage(source: kind, from: .agent(kind), to: .user, text: message.text,
                                                   date: message.date ?? Date()))
        case .request(let request):
            member.pending.append(request)
            member.pendingDates[request.id] = Date()
        case .requestResolved(let requestId, _):
            member.pending.removeAll { $0.id == requestId }
            member.pendingDates[requestId] = nil
        case .usage(let usage):
            if let percent = usage.contextPercent { member.contextPercent = percent }
            // Claude の utilization の単位（0〜1 か %）はまだ確かめていない。届いた値のまま入れる
            switch usage.window {
            case "five_hour": member.fiveHour = usage.utilization ?? member.fiveHour
            case "seven_day": member.sevenDay = usage.utilization ?? member.sevenDay
            default: break
            }
        case .turnFinished:
            break
        case .ended(let reason):
            member.connection = nil
            member.pending.removeAll()
            member.pendingDates.removeAll()
            switch member.state {
            case .connected, .connecting: member.state = .disconnected(reason)
            default: break
            }
        }
        pairs[id]?.members[kind] = member
    }
}
