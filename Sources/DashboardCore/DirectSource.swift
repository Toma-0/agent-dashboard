import Foundation

/// 直接つなぐ組の持ち主（167番 3節、178番）。組ごとに Claude と Codex のつなぎを持つ。
/// - 知らせを読み続ける処理（Task）が、状態・発言・要求・使用率を組の様子に入れる。答え待ちで止めない
/// - つなぎ直すと世代が変わり、前の TargetKey・RequestKey は staleTarget・staleRequest
/// - 会話の ID が分かったら PairStore に保存し、openPair で再開する
/// - 履歴は、このアプリが開いている間に送ったもの・届いた発言だけ（再開前の会話は出ない。178番 D）
/// - 相方への取り次ぎは、まだ作らない（やり方が決まっていない。178番 D）
public actor DirectSource: ManagedPairSource {
    /// つなぎを作る（試しでは、ふりに差し替える）。渡す値は子に渡す環境変数（AGENT_DASHBOARD_PAIR_ID）
    public struct Factory: Sendable {
        public var claude: @Sendable (_ environment: [String: String]) -> AgentConnection
        public var codex: @Sendable (_ environment: [String: String]) -> AgentConnection

        /// 本物の Claude・Codex。開発用に、アプリを起動するときの環境変数 AGENT_DASHBOARD_MOCK_CLAUDE・AGENT_DASHBOARD_MOCK_CODEX に
        /// scripts/mock-*.py の場所があれば、ふりに差し替える（利用枠を使わずに画面を試すため。保存した設定からは読まない）。
        /// ふりの Codex は、組のフォルダ名で場面を選ぶ（名前が pair のフォルダを使う）
        public static var live: Factory {
            let env = ProcessInfo.processInfo.environment
            let mockClaude = env["AGENT_DASHBOARD_MOCK_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 }
            let mockCodex = env["AGENT_DASHBOARD_MOCK_CODEX"].flatMap { $0.isEmpty ? nil : $0 }
            return Factory(
                claude: { ClaudeConnection(executable: mockClaude, extraArgs: mockClaude == nil ? [] : ["--scenario", "pair"],
                                           environment: $0) },
                codex: { CodexConnection(executable: mockCodex, environment: $0) })
        }

        public init(claude: @escaping @Sendable ([String: String]) -> AgentConnection,
                    codex: @escaping @Sendable ([String: String]) -> AgentConnection) {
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
    /// 子に渡す環境変数
    /// - AGENT_DASHBOARD_PAIR_ID: direct-<UUID>
    /// - AGENT_DASHBOARD_DIR: 組の作業用の場所（<workRoot>/direct-<UUID>）。set-task.sh は task.json に、notify.sh は outbox/ に書く
    /// - AGENT_DASHBOARD_AGENT: claude か codex（notify.sh の送り主）
    /// 場所は一時フォルダの中にする（Codex の workspaceWrite の隔離でも書けるように。~/.claude は書けない）
    public static let pairIdEnvironment = "AGENT_DASHBOARD_PAIR_ID"
    public static let dirEnvironment = "AGENT_DASHBOARD_DIR"
    public static let agentEnvironment = "AGENT_DASHBOARD_AGENT"
    public static var defaultWorkRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("agent-dashboard")
    }
    private let store: PairStore
    private let workRoot: URL
    private let factory: Factory
    private var pairs: [String: Runtime] = [:]
    private var order: [String] = []
    /// 保存した一覧を読めなかった（このあいだは保存しない。ファイルはそのまま）
    private var loadError: String?
    /// 会話の ID などを保存できなかった
    private var saveWarning: String?

    public init(store: PairStore = PairStore(), factory: Factory = .live, workRoot: URL = DirectSource.defaultWorkRoot) {
        self.store = store
        self.factory = factory
        self.workRoot = workRoot
        do {
            for stored in try store.load() {
                pairs[stored.id] = Runtime(stored: stored)
                order.append(stored.id)
            }
        } catch {
            loadError = "保存した組の一覧（direct-pairs.json）を読めませんでした。ファイルはそのままにして、保存を止めています"
        }
    }

    // MARK: - 様子

    public func snapshot() async throws -> [PairState] {
        order.compactMap { id in pairs[id].map { state(id, $0) } }
    }

    private func state(_ id: String, _ runtime: Runtime) -> PairState {
        let pairId = PairOrigin.direct.prefix + id
        let taskDict = (try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("task.json")) }
        let tasks = TaskProgress.tasks(taskDict)
        let members = [AgentKind.claude, .codex].map { kind -> MemberState in
            let m = runtime.members[kind] ?? Member()
            let target = TargetKey(pairId: pairId, agent: kind, generation: m.generation, conversation: m.conversation, pane: nil)
            let pending = m.pending.map { Self.pending($0, target: target, date: m.pendingDates[$0.id]) }
            return MemberState(target: target, status: m.status, connection: m.state, contextPercent: m.contextPercent,
                               fiveHour: m.fiveHour, sevenDay: m.sevenDay, task: tasks[kind.rawValue], progress: TaskProgress.read(taskDict, kind: kind), pending: pending,
                               cmuxAgent: nil)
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

    /// 組の作業用の場所。ID が UUID の形で、場所が作業用の親の直下にあるときだけ返す（189番 必須2）
    func workDir(_ id: String) throws -> URL {
        guard PairStore.isValidId(id) else { throw PairHubError.failed("組の ID が正しくありません") }
        let dir = workRoot.appendingPathComponent("direct-" + id)
        guard dir.deletingLastPathComponent().standardizedFileURL.path == workRoot.standardizedFileURL.path else {
            throw PairHubError.failed("組の ID が正しくありません")
        }
        return dir
    }

    /// 作業用の場所（outbox/ つき、0700）を用意する。作れない・フォルダでないときは投げる
    private func prepareWorkDir(_ id: String) throws -> URL {
        let dir = try workDir(id)
        let outbox = dir.appendingPathComponent("outbox")
        var isDir: ObjCBool = false
        do {
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw PairHubError.failed("作業用の場所を作れませんでした")
        }
        guard FileManager.default.fileExists(atPath: outbox.path, isDirectory: &isDir), isDir.boolValue else {
            throw PairHubError.failed("作業用の場所を作れませんでした")
        }
        return dir
    }

    public func warning() async -> String? { loadError ?? saveWarning }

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
        let stored = StoredPair(id: id, name: name, folder: folder.path)
        // 作業用の場所を用意できてから登録する（194番 必須1。失敗しても組を残さない）
        let dir = try prepareWorkDir(id)
        // 保存できてから一覧に入れる（182番 必須1）
        do { try persist(storedList() + [stored]) } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        pairs[id] = Runtime(stored: stored)
        order.append(id)
        try await openPair(PairOrigin.direct.prefix + id)
        return PairOrigin.direct.prefix + id
    }

    /// つなぎ直す（開いていれば止めてから）。保存した会話の ID があれば再開する
    public func openPair(_ pairId: String) async throws {
        guard let id = Self.rawId(pairId), let runtime = pairs[id] else { throw PairHubError.notFound }
        let folder = URL(fileURLWithPath: runtime.stored.folder)
        // 作業用の場所は、今のつなぎを止める前に用意する。作れなければ起動しない（189番 必須3）
        let dir = try prepareWorkDir(id)
        for kind in [AgentKind.claude, .codex] {
            runtime.members[kind]?.connection?.stop()
            let environment = [Self.pairIdEnvironment: "direct-" + id, Self.dirEnvironment: dir.path,
                               Self.agentEnvironment: kind.rawValue]
            let connection = kind == .claude ? factory.claude(environment) : factory.codex(environment)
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
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        try persist(storedList().filter { $0.id != id })
        try await closePair(pairId)
        pairs[id] = nil
        order.removeAll { $0 == id }
        if let dir = try? workDir(id) { try? FileManager.default.removeItem(at: dir) }
    }

    public func renamePair(_ pairId: String, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PairHubError.failed("名前が空です") }
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        try persist(storedList().map { $0.id == id ? { var s = $0; s.name = trimmed; return s }($0) : $0 })
        pairs[id]?.stored.name = trimmed
    }

    // MARK: - 送る・答える

    public func send(_ text: String, attachments: [String], to target: TargetKey, replyTo: RequestKey?,
                     check: SendCheck?) async throws {
        // 画像は、Claude 側をまだ試していないので受けない。直接の組の要求は answer・decide で答える
        guard attachments.isEmpty, replyTo == nil else { throw PairHubError.notSupported }
        let (id, connection) = try current(target)
        let date = Date()
        try await Self.run { try connection.send(text) }
        // 送れてから履歴に入れる（182番 任意2）
        pairs[id]?.messages.append(PairMessage(source: target.agent, from: .user, to: .agent(target.agent), text: text, date: date))
    }

    public func answer(_ key: RequestKey, answers: [String: [String]]) async throws {
        let (id, connection) = try current(key.target)
        guard let request = pairs[id]?.members[key.target.agent]?.pending.first(where: { $0.id == key.requestId }) else {
            throw PairHubError.staleRequest
        }
        guard case .question(let questions) = request.kind else { throw PairHubError.invalidAnswer }
        // 番号 → 質問の文に戻す。正しく戻せない形は答えない（182番 必須3）
        // - 同じ文の質問が2つあると、文を鍵にした答えが上書きされる
        // - 複数選べる質問は、Claude への渡し方をまだ確かめていない
        guard Set(questions.map(\.text)).count == questions.count else {
            throw PairHubError.failed("同じ文の質問が2つあるので、ここからは答えられません")
        }
        guard !questions.contains(where: \.multiSelect) else {
            throw PairHubError.failed("複数選べる質問には、まだ答えられません")
        }
        guard Set(answers.keys) == Set(questions.indices.map(String.init)) else { throw PairHubError.invalidAnswer }
        var byText: [String: String] = [:]
        for (index, q) in questions.enumerated() {
            let chosen = answers[String(index)] ?? []
            // 出した選択肢のどれか1つだけ
            guard chosen.count == 1, q.options.contains(chosen[0]) else { throw PairHubError.invalidAnswer }
            byText[q.text] = chosen[0]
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

    private func storedList() -> [StoredPair] {
        order.compactMap { pairs[$0]?.stored }
    }

    /// 保存する。読めなかった一覧があるあいだは保存しない（上書きしない）
    private func persist(_ list: [StoredPair]) throws {
        if let loadError { throw PairHubError.failed(loadError) }
        do { try store.save(list) } catch { throw PairHubError.failed("保存できませんでした") }
        saveWarning = nil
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
            do { try persist(storedList()) } catch {
                saveWarning = "会話の ID を保存できませんでした（アプリを閉じたあと、今回の会話を再開できないかもしれません）"
            }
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
