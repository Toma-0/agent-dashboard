import Foundation

/// 直接つなぐ組の持ち主（167番 3節、178番）。組ごとに Claude と Codex のつなぎを持つ。
/// - 知らせを読み続ける処理（Task）が、状態・発言・要求・使用率を組の様子に入れる。答え待ちで止めない
/// - つなぎ直すと世代が変わり、前の TargetKey・RequestKey は staleTarget・staleRequest
/// - 会話の ID が分かったら PairStore に保存し、openPair で再開する
/// - 履歴は、このアプリが開いている間に送ったもの・届いた発言だけ（再開前の会話は出ない。178番 D）
/// - 相方への取り次ぎ（190番）: 子が notify.sh で outbox/ に置いた文を見回りで拾い、相方が空いていれば送る
public actor DirectSource: ManagedPairSource, ScreenPairSource {
    /// つなぎを作る（試しでは、ふりに差し替える）。渡す値は子に渡す環境変数（AGENT_DASHBOARD_PAIR_ID）
    public struct Factory: Sendable {
        public var claude: @Sendable (_ environment: [String: String]) -> AgentConnection
        public var codex: @Sendable (_ environment: [String: String]) -> AgentConnection
        /// 開いたとき（作ったとき・開き直したとき）に、2人に ping・pong を送り合ってもらう（#16）。本物だけで入れる
        public var pingOnOpen = false
        /// pong を待つ長さ
        public var pingTimeout: Duration = .seconds(180)

        /// 本物の Claude・Codex。開発用に、アプリを起動するときの環境変数 AGENT_DASHBOARD_MOCK_CLAUDE・AGENT_DASHBOARD_MOCK_CODEX に
        /// scripts/mock-*.py の場所があれば、ふりに差し替える（利用枠を使わずに画面を試すため。保存した設定からは読まない）。
        /// ふりの Codex は、組のフォルダ名で場面を選ぶ（名前が pair のフォルダを使う）
        /// 本物の Claude にだけ、notify.sh・set-task.sh を許可なしで動かせる指定を足す（201番。くろが本物で確かめた形。
        /// dashboard-dump の --relay-real-probe にも同じ文字列がある。変えるときは2か所を合わせる）
        /// 台本を家の絶対パスで書いた形は ~/ の指定では通らず、許可を求められた（288番、本物で確かめた）ので、その形も足す
        /// 2人には起動時に、相方への送り方（partnerInstructions）を渡す。Claude は --append-system-prompt、Codex は developerInstructions
        public static var live: Factory {
            let env = ProcessInfo.processInfo.environment
            let mockClaude = env["AGENT_DASHBOARD_MOCK_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 }
            let mockCodex = env["AGENT_DASHBOARD_MOCK_CODEX"].flatMap { $0.isEmpty ? nil : $0 }
            var factory = Factory(
                claude: { ClaudeConnection(executable: mockClaude,
                                           extraArgs: mockClaude == nil ? ["--allowedTools", "Bash(bash ~/.claude/cmux/scripts/notify.sh:*)",
                                                                           "Bash(bash ~/.claude/cmux/scripts/set-task.sh:*)",
                                                                           "Bash(bash \(NSHomeDirectory())/.claude/cmux/scripts/notify.sh:*)",
                                                                           "Bash(bash \(NSHomeDirectory())/.claude/cmux/scripts/set-task.sh:*)",
                                                                           "--append-system-prompt", DirectSource.partnerInstructions(for: .claude)]
                                                                        : ["--scenario", "pair"],
                                           environment: $0) },
                codex: { CodexConnection(executable: mockCodex, developerInstructions: DirectSource.partnerInstructions(for: .codex),
                                         environment: $0) })
            // ふりは ping・pong の頼みを知らないので、本物のときだけ
            factory.pingOnOpen = mockClaude == nil && mockCodex == nil
            return factory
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
        /// 止めたが、まだ子が終わったと分かっていない前のつなぎ。開き直すたびに引き継ぎ、全部の終わりを待ってから起動する
        /// （続けて開き直すと、間の起動前のつなぎはすぐ終わり扱いになり、最初の子の終わりを待たなくなるため。273番 必須）
        var stopping: [AgentConnection] = []
    }

    private struct Runtime {
        var stored: StoredPair
        var members: [AgentKind: Member] = [.claude: Member(), .codex: Member()]
        var messages: [PairMessage] = []
        /// 人ごとの画面の末尾の行（届いた文・発言・使った道具。開き直しても残す。284番）
        var screens: [AgentKind: [ScreenRow]] = [:]
        /// 閉じている（開くまで・閉じたあと）。取り次ぎの見回りをしない
        var closed = true
        /// 取り次げない文を failed/ に移した、などの警告（本文は入れない）。開き直すと消える
        var relayWarning: String?
        /// 開いたあと、2人がつながったら ping・pong を始める（#16）
        var pingRequested = false
        /// 待っている pong の印。nil は待っていない
        var pingToken: String?
    }

    /// 画面の1行。entry は足したときのまとまりの番号（送れなかった文の行を、あとから消すため。302番 必須3）
    private struct ScreenRow {
        let entry: Int
        let text: String
    }

    /// 画面に足したまとまりの通し番号
    private var screenEntry = 0
    /// 送っている途中の文のまとまり。届いていないと分かれば消すので、行の上限の数に入れない（307番 必須1）
    private var pendingScreen = Set<Int>()

    public nonisolated let origin = PairOrigin.direct
    /// 子に渡す環境変数
    /// - AGENT_DASHBOARD_PAIR_ID: direct-<UUID>
    /// - AGENT_DASHBOARD_DIR: 組の作業用の場所（<workRoot>/direct-<UUID>）。set-task.sh は task.json に、notify.sh は outbox/ に書く
    /// - AGENT_DASHBOARD_AGENT: claude か codex（notify.sh の送り主）
    /// 場所は一時フォルダの中にする（Codex の workspaceWrite の隔離でも書けるように。~/.claude は書けない）
    /// 直接の組の2人に起動時に渡す決まり。cmux の組と同じ台本（notify.sh・set-task.sh）と同じ役の名前（claude・codex）で、
    /// 相方に作業を託し、返事を受け取れるようにする（cmux の外では cmux のコマンドが断られるため、使わないよう伝える）
    public static func partnerInstructions(for kind: AgentKind) -> String {
        let me = kind == .claude ? "Claude" : "Codex"
        let partner: AgentKind = kind == .claude ? .codex : .claude
        let partnerName = partner == .claude ? "Claude" : "Codex"
        return """
        あなたは Agent Dashboard の「直接の組」の \(me) です。相方の \(partnerName) も、同じフォルダで別に動いています。
        この組は cmux の外で動いているので、cmux のコマンド（cmux send・get-surface.sh など）は使えません。相方とのやりとりは、cmux の組と同じ次の台本でできます。
        - 相方に作業を託す・結果や質問を返すとき: `bash ~/.claude/cmux/scripts/notify.sh \(partner.rawValue) "<文>"` を実行する。アプリが相方の入力として届ける。
        - 相方から届く文は「[\(partnerName) から]」で始まる。
        - 相方に送ったあと、返事を同じ番の中で待ち続けない（sleep で待つなど）。自分の番を終えれば、相方の返事は新しい入力として届く。
        - やっている作業の一言: `bash ~/.claude/cmux/scripts/set-task.sh \(kind.rawValue) "<一言>" [済んだ数/全体]`
        - この2つの台本は、ほかの命令（`; echo` や `&&` など）をつなげずに、単独で実行する。つなげると許可を求める画面が出る。終了コードは道具の結果で分かる。
        - notify.sh・set-task.sh は隔離のままで動く。上の権限（require_escalated など、隔離の外で動かす求め）は求めない。
        - 「[状況]」で始まる文は、アプリからのお知らせ（例: 相方が待機中になった）。返事も notify.sh も要らない。必要なら作業の進め方に生かす。
        """
    }

    /// 1人が作業を終えて待機中になったときに、作業中のほかの人へ送る知らせ（ユーザーさんの頼み:
    /// 「同じワークスペースのうち一つでも待機中になったらそれを他の作業している子たちにも伝える」）
    public static func idleNotice(of kind: AgentKind) -> String {
        "[状況] 相方の \(kind == .claude ? "Claude" : "Codex") が待機中になりました（作業を終えて空いています）。返事は要りません。"
    }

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
    /// failed/ に移せなかった文（毎回警告し直さないため。アプリを閉じるまで覚える）
    private var relayIgnored: Set<String> = []
    /// 送っている途中の文（outbox/sending/ の中の場所）。開き直したときの片づけで動かさないため
    private var relayInFlight: Set<String> = []
    /// 取り次ぎの見回りの間隔
    static let relayInterval: Duration = .milliseconds(700)
    /// 取り次ぐ文の大きさの上限
    static let relayMaxBytes = 64 * 1024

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
            loadError = "保存したワークスペースの一覧（direct-pairs.json）を読めませんでした。ファイルはそのままにして、保存を止めています"
        }
        // 取り次ぎの見回り。強い参照は見回り1回のあいだだけ持つ（DirectSource が消えたら止まる）
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: DirectSource.relayInterval)
                guard let source = self else { return }
                await source.relaySweep()
            }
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
        guard PairStore.isValidId(id) else { throw PairHubError.failed("ワークスペースの ID が正しくありません") }
        let dir = workRoot.appendingPathComponent("direct-" + id)
        guard dir.deletingLastPathComponent().standardizedFileURL.path == workRoot.standardizedFileURL.path else {
            throw PairHubError.failed("ワークスペースの ID が正しくありません")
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

    public func warning() async -> String? {
        loadError ?? saveWarning ?? order.lazy.compactMap { self.pairs[$0]?.relayWarning }.first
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
        pairs[id]?.closed = false
        pairs[id]?.relayWarning = nil
        // 開くたびに1回だけ。前の開きの待ちは捨てる（#16）
        pairs[id]?.pingRequested = factory.pingOnOpen
        pairs[id]?.pingToken = nil
        relayRecoverSending(id)
        for kind in [AgentKind.claude, .codex] {
            let previous = runtime.members[kind]?.connection
            previous?.stop()
            let stopping = ((runtime.members[kind]?.stopping ?? []) + (previous.map { [$0] } ?? [])).filter { !$0.isStopped }
            let environment = [Self.pairIdEnvironment: "direct-" + id, Self.dirEnvironment: dir.path,
                               Self.agentEnvironment: kind.rawValue]
            let connection = kind == .claude ? factory.claude(environment) : factory.codex(environment)
            var member = Member()
            member.stopping = stopping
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
            // 起動は時間がかかる（Codex は会話の用意を待つ）ので、画面の外の処理で行う。
            // 前のつなぎの子が終わるのを待ってから起動する（会話を握ったままだと、続きから開けない。251番）
            Task.detached { [weak self] in
                do {
                    if !stopping.allSatisfy({ $0.waitUntilStopped() }) {
                        await self?.markFailed(id: id, kind: kind, generation: generation, reason: "前のつなぎが終わりません")
                        connection.stop()
                        return
                    }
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
        pairs[id]?.closed = true
        pairs[id]?.pingRequested = false
        pairs[id]?.pingToken = nil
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
        // 直接の組の要求は answer・decide で答える
        guard replyTo == nil else { throw PairHubError.notSupported }
        // 添付は画像のファイルの場所（195番）。種類・あるか・大きさを、送る前に確かめる
        let images = attachments.map { URL(fileURLWithPath: $0) }
        guard attachments.allSatisfy({ $0.hasPrefix("/") }), images.allSatisfy({ ImageFile.read($0) != nil }) else {
            throw PairHubError.failed(ConnectionError.unreadableImage.description)
        }
        let (id, connection) = try current(target)
        let date = Date()
        // 送る前に手元で running にする（running の知らせが届くまでのあいだに、取り次ぎが割り込まないように）
        let before = markRunning(id: id, kind: target.agent, generation: target.generation)
        // 画面の行は送る前に置く（すぐ返事が来ても、送った文が返事より上に出るように。302番 必須3）
        let entry = addScreen(id, target.agent, mark: "›", Self.withImages(text, count: attachments.count), pending: true)
        // 消さなかったら（送れた・届いたか分からない）、確かな行にする
        defer { settleScreen(id, target.agent, entry: entry) }
        do { try await Task.detached(priority: .userInitiated) { try connection.send(text, images: images) }.value } catch {
            // 書き始めたあとの失敗（writeUnconfirmed）は届いたかもしれないので、running のままにする（取り次ぎが割り込まないように。
            // 状態は子からの知らせで直る）。ほかの失敗は届いていないので元に戻す（201番 追記1）。
            // 画面の行も、届いていないと分かるときだけ消す
            if (error as? ConnectionError) != .writeUnconfirmed {
                restoreStatus(id: id, kind: target.agent, generation: target.generation, to: before)
                removeScreen(id, target.agent, entry: entry)
            }
            throw (error as? ConnectionError).map(Self.hubError) ?? error
        }
        // 送れてから履歴に入れる（182番 任意2）
        pairs[id]?.messages.append(PairMessage(source: target.agent, from: .user, to: .agent(target.agent), text: text, date: date,
                                               images: attachments.map { PairImage(path: $0, caption: nil) }))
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

    // MARK: - 取り次ぎ（190番）

    /// outbox/ の1件。text は送る本文（記録・エラーの文に入れない）
    struct RelayItem {
        let url: URL
        let to: AgentKind
        let from: AgentKind?
        let text: String
    }

    /// 見回り1回。開いている組ごとに、宛先ごとに古い1件だけを、相方が空いていれば送る
    func relaySweep() async {
        for id in order {
            guard let runtime = pairs[id], !runtime.closed else { continue }
            var sent: Set<AgentKind> = []
            for item in relayScan(id) {
                // 待っている pong は相方に届けず、アプリが受け取る（番を増やさない・送り合いが止まらなくならないように。#16）。
                // 宛先ごとの1件の決まりより先に見る（Claude 宛ての普通の伝言が待っていても、pong の受け取りが止まらないように。#49 の P2）
                if consumePong(id: id, item: item) { continue }
                guard !sent.contains(item.to) else { continue }
                // 1回の見回りで、1つの宛先には1つだけ（送れなくても、後ろの文は追い越さない）
                sent.insert(item.to)
                await relayDeliver(id: id, item: item)
            }
        }
    }

    /// outbox/ を古い順に読む。形が違うものは failed/ に移して警告する（何度も試さない）
    func relayScan(_ id: String) -> [RelayItem] {
        // 作業用の場所が無いとき（外した・消された・ID の形が違う）は黙って飛ばす
        guard let outbox = (try? workDir(id))?.appendingPathComponent("outbox") else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: keys) else { return [] }
        var found: [(item: RelayItem, second: Int, date: Date)] = []
        for url in urls where url.pathExtension == "json" && !relayIgnored.contains(url.path) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { relayReject(id, url, "普通のファイルではない"); continue }
            guard let size = values?.fileSize, size <= Self.relayMaxBytes else { relayReject(id, url, "大きすぎる"); continue }
            guard let data = try? Data(contentsOf: url),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                relayReject(id, url, "JSON の形が違う"); continue
            }
            guard let toName = dict["to"] as? String, let to = AgentKind(rawValue: toName), to == .claude || to == .codex else {
                relayReject(id, url, "宛先が claude・codex でない"); continue
            }
            guard let text = dict["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                relayReject(id, url, "本文が無い"); continue
            }
            // 送り主が空・不明のときは nil（「[相方から]」を付けて送る）
            let from = (dict["from"] as? String).flatMap(AgentKind.init(rawValue:)).flatMap { $0 == .claude || $0 == .codex ? $0 : nil }
            // 自分宛ては、書き間違いの見込みが高く、届けると同じ人の中で回り続けるおそれがあるので送らない
            guard from != to else { relayReject(id, url, "宛先が送り主と同じ"); continue }
            let second = Int(url.lastPathComponent.prefix { $0.isNumber }) ?? Int.max
            let date = values?.creationDate ?? values?.contentModificationDate ?? .distantFuture
            found.append((RelayItem(url: url, to: to, from: from, text: text), second, date))
        }
        return found.sorted {
            ($0.second, $0.date, $0.item.url.lastPathComponent) < ($1.second, $1.date, $1.item.url.lastPathComponent)
        }.map(\.item)
    }

    /// outbox/ の中の場所（failed・sending）を用意して返す。作れなくても場所は返す（移すときに失敗する）
    private func relaySubdir(_ id: String, _ name: String) -> URL? {
        guard let dir = (try? workDir(id))?.appendingPathComponent("outbox/" + name) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// failed/ に移す。移せたら true
    private func relayMoveToFailed(_ id: String, _ url: URL) -> Bool {
        guard let failed = relaySubdir(id, "failed") else { return false }
        return (try? FileManager.default.moveItem(at: url, to: failed.appendingPathComponent(url.lastPathComponent))) != nil
    }

    /// 開いたとき（アプリを起動して開いたときも）、sending/ に残っている文を片づける。
    /// 届いたか分からないので送り直さず、failed/ に移して警告する（201番 必須2）。送っている途中のものは動かさない
    private func relayRecoverSending(_ id: String) {
        guard let sending = (try? workDir(id))?.appendingPathComponent("outbox/sending"),
              let urls = try? FileManager.default.contentsOfDirectory(at: sending, includingPropertiesForKeys: nil) else { return }
        let pairName = pairs[id]?.stored.name ?? ""
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !relayInFlight.contains(url.path) {
            let name = url.lastPathComponent
            pairs[id]?.relayWarning = relayMoveToFailed(id, url)
                ? "ワークスペース「\(pairName)」: 送っている途中で止まった文（\(name)。届いたか分かりません）を、送り直さずに outbox/failed/ に移しました"
                : "ワークスペース「\(pairName)」: 送っている途中で止まった文（\(name)。届いたか分かりません）を outbox/failed/ に移せませんでした。送り直さずに outbox/sending/ に残しています"
        }
    }

    /// 形が違う文を failed/ に移し、警告する。移せなければ、アプリを閉じるまで見ない
    private func relayReject(_ id: String, _ url: URL, _ reason: String) {
        let name = url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        if relayMoveToFailed(id, url) {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次げない文（\(name)・\(reason)）を outbox/failed/ に移しました"
        } else {
            relayIgnored.insert(url.path)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次げない文（\(name)・\(reason)）を outbox/failed/ に移せませんでした。送らずに残しています"
        }
    }

    /// 相方が空いていれば送る。空いていなければ、ファイルを残して待つ（201番）
    /// - 順番は「outbox/sending/ に移す → 送って受け付けを待つ → 片づける」。移せたものだけ送る。sending/ は見回りで拾わないので、
    ///   片づけに失敗しても、同じ文をもう一度送ることはない
    /// - 受け付けた: sending/ から消し、履歴に入れる
    /// - 書けなかった（writeFailed・notRunning。届いていない）: outbox/ に戻し、次の見回りで試す
    /// - 断られた（rejected）・返事が無い（noReply。届いたか分からない）・ほかの失敗: 送り直さずに failed/ に移し、警告する
    private func relayDeliver(id: String, item: RelayItem) async {
        guard let member = pairs[id]?.members[item.to], let connection = member.connection, member.state == .connected,
              member.status != .running, member.status != .waiting, member.pending.isEmpty else { return }
        let generation = member.generation
        let name = item.url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        // 空きを確かめてから送るまで、await を挟まない（空いていない相方の文を sending/ に溜めないため）
        guard let sendingDir = relaySubdir(id, "sending") else { return }
        let sending = sendingDir.appendingPathComponent(name)
        do { try FileManager.default.moveItem(at: item.url, to: sending) } catch {
            // 移せなければ送らない。outbox に残し、次の見回りでまた試す
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）を outbox/sending/ に移せなかったので、送らずに outbox に残しています"
            return
        }
        relayInFlight.insert(sending.path)
        defer { relayInFlight.remove(sending.path) }
        let label: String
        switch item.from {
        case .claude?: label = "[Claude から]"
        case .codex?: label = "[Codex から]"
        default: label = "[相方から]"
        }
        let text = label + " " + item.text
        let date = Date()
        // 送る前に手元で running にする（送っているあいだに idle の知らせが来ても、そちらが後に入る）
        let before = markRunning(id: id, kind: item.to, generation: generation)
        // 画面の行は送る前に置く（302番 必須3）。届いていないと分かるとき（書けなかった・起動していない・断られた）だけ消す
        let entry = addScreen(id, item.to, mark: "›", text, pending: true)
        defer { settleScreen(id, item.to, entry: entry) }
        // 受け付けを待つ（Codex は最長 30 秒）。actor の外で待つ。エラーの文に本文は入れない
        let error = await Self.runConfirmed({ try connection.sendConfirmed(text) })
        // 送っているあいだに組を外したときは、何もしない（消した作業用の場所を作り直さないため）
        guard pairs[id] != nil else { return }
        if let error {
            switch error {
            case .writeFailed, .notRunning:
                // 届いていないので、手元の running と画面の行を元に戻す
                restoreStatus(id: id, kind: item.to, generation: generation, to: before)
                removeScreen(id, item.to, entry: entry)
                // 届いていない。outbox に戻して、次の見回りで試す。戻せなければ sending/ に残る（開いたときに failed/ へ）
                if (try? FileManager.default.moveItem(at: sending, to: item.url)) == nil {
                    pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送れなかった文（\(name)）を outbox に戻せませんでした。outbox/sending/ に残しています"
                }
            case .rejected:
                restoreStatus(id: id, kind: item.to, generation: generation, to: before)
                removeScreen(id, item.to, entry: entry)
                let moved = relayMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）を相手が受け付けませんでした。送り直さずに "
                    + (moved ? "outbox/failed/ に移しました" : "outbox/sending/ に残しています")
            default:
                // 届いたかもしれないので、running のままにする（作業中かもしれない相方に送らないため。状態は子からの知らせで直る）
                let moved = relayMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）に受け付けの返事がありませんでした（届いたか分かりません）。送り直さずに "
                    + (moved ? "outbox/failed/ に移しました" : "outbox/sending/ に残しています")
            }
            return
        }
        if (try? FileManager.default.removeItem(at: sending)) == nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送った文（\(name)）を outbox/sending/ から消せませんでした（もう一度は送りません）"
        }
        // 送っているあいだに開き直した・外したときは、状態と履歴を書かない
        guard pairs[id]?.members[item.to]?.generation == generation else { return }
        pairs[id]?.messages.append(PairMessage(source: item.to, from: item.from.map { .agent($0) } ?? .unknown,
                                               to: .agent(item.to), text: text, date: date))
    }

    // MARK: - 画面の末尾（284番）

    /// 人ごとに覚えておく画面の行の上限
    static let screenLimit = 400

    /// 画面の末尾を読む。覚えている行の末尾に、今の状態の1行（作業中・答え待ち・起動中・つながっていない）を足す。
    /// 画面はワークスペースと人ごとなので、宛先の世代・会話 ID は見ない（開き直す前の行も、古い宛先からも読める。302番 任意1）
    public func readScreen(_ target: TargetKey, lines: Int) async throws -> [String] {
        guard lines > 0 else { return [] }
        guard let id = Self.rawId(target.pairId), let runtime = pairs[id], let member = runtime.members[target.agent] else {
            throw PairHubError.notFound
        }
        var status: [String] = []
        switch member.state {
        case .connected:
            if !member.pending.isEmpty { status = ["? 答えを待っています（\(member.pending.count) 件）"] }
            else if member.status == .running { status = ["✻ 作業中…"] }
        case .connecting: status = ["… 起動中"]
        case .failed(let reason), .disconnected(let reason): status = ["✗ つながっていません（\(reason)）"]
        }
        let keep = max(0, lines - status.count)
        return (runtime.screens[target.agent] ?? []).suffix(keep).map(\.text) + status
    }

    /// 人ごとの画面の行に足す。1行目に印、2行目からは字下げ（端末の見た目に寄せる）。足したまとまりの番号を返す。
    /// pending は送っている途中の文（settleScreen か removeScreen で片づける）
    @discardableResult
    private func addScreen(_ id: String, _ kind: AgentKind, mark: String, _ text: String, pending: Bool = false) -> Int {
        screenEntry += 1
        let entry = screenEntry
        guard pairs[id] != nil else { return entry }
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { ScreenRow(entry: entry, text: ($0.offset == 0 ? mark + " " : "  ") + String($0.element)) }
        pairs[id]?.screens[kind, default: []].append(contentsOf: rows)
        if pending { pendingScreen.insert(entry) }
        trimScreen(id, kind)
        return entry
    }

    /// 送れなかった文の行を消す（ほかの行は残す）
    private func removeScreen(_ id: String, _ kind: AgentKind, entry: Int) {
        pendingScreen.remove(entry)
        pairs[id]?.screens[kind]?.removeAll { $0.entry == entry }
    }

    /// 送っている途中の文を、確かな行にする（消したあとに呼んでもよい）
    private func settleScreen(_ id: String, _ kind: AgentKind, entry: Int) {
        guard pendingScreen.remove(entry) != nil else { return }
        trimScreen(id, kind)
    }

    /// 確かな行が上限を超えた分だけ、古い確かな行から捨てる。送っている途中の行は数えず、捨てない
    /// （送れなかったときに、その行に押し出された行を失わないため。307番 必須1）
    private func trimScreen(_ id: String, _ kind: AgentKind) {
        guard let screen = pairs[id]?.screens[kind] else { return }
        var excess = screen.filter { !pendingScreen.contains($0.entry) }.count - Self.screenLimit
        guard excess > 0 else { return }
        var kept: [ScreenRow] = []
        kept.reserveCapacity(screen.count - excess)
        for row in screen {
            if excess > 0, !pendingScreen.contains(row.entry) { excess -= 1; continue }
            kept.append(row)
        }
        pairs[id]?.screens[kind] = kept
    }

    private static func withImages(_ text: String, count: Int) -> String {
        count == 0 ? text : text + "\n[画像 \(count) 枚]"
    }

    /// 手元で running にする。前の状態を返す
    private func markRunning(id: String, kind: AgentKind, generation: Int) -> AgentStatus? {
        guard let member = pairs[id]?.members[kind], member.generation == generation else { return nil }
        pairs[id]?.members[kind]?.status = .running
        return member.status
    }

    /// 送れなかったとき、手元で running にしたのを戻す（同じ世代で、まだ running のときだけ）
    private func restoreStatus(id: String, kind: AgentKind, generation: Int, to status: AgentStatus?) {
        guard let status, let member = pairs[id]?.members[kind], member.generation == generation, member.status == .running else { return }
        pairs[id]?.members[kind]?.status = status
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
            throw hubError(error)
        }
    }

    /// つなぎの失敗を入口の言葉に直す
    private static func hubError(_ error: ConnectionError) -> PairHubError {
        switch error {
        case .staleRequest: return .staleRequest
        case .wrongAnswerKind: return .invalidAnswer
        case .notRunning: return .staleTarget
        default: return .failed(error.description)
        }
    }

    /// 取り次ぎ用: 画面の外の処理で呼び、失敗を ConnectionError のまま返す（成功は nil）。ConnectionError でない失敗は noReply とみなす（送り直さない側）
    private static func runConfirmed(_ body: @escaping @Sendable () throws -> Void) async -> ConnectionError? {
        do { try await Task.detached(priority: .userInitiated, operation: body).value; return nil }
        catch let error as ConnectionError { return error }
        catch { return .noReply }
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
        startPingIfReady(id)
    }

    private func markFailed(id: String, kind: AgentKind, generation: Int, reason: String) {
        guard pairs[id]?.members[kind]?.generation == generation else { return }
        pairs[id]?.members[kind]?.state = .failed(reason)
        // 起動できなかった人がいれば、ping・pong はしない（状態の行で分かる）
        pairs[id]?.pingRequested = false
    }

    // MARK: - 開いたときの ping・pong（#16）

    /// Claude に頼む文。Claude が notify.sh で Codex に ping を送り、Codex が notify.sh で pong を返す（両方向の取り次ぎを本物の道で確かめる）。
    /// 頭に「[状況]」は付けない（[状況] には返事も notify.sh も要らないと伝えてあるため）
    static func pingRequest(token: String) -> String {
        """
        [Agent Dashboard: つながりの確かめ] 相方の Codex とのつながりを確かめます。次の1行だけをそのまま実行し、ほかの作業や返事はしないでください。
        bash ~/.claude/cmux/scripts/notify.sh codex 'ping \(token): これはつながりの確かめです。次の1行だけをそのまま実行し、ほかの作業や返事はしないでください。 bash ~/.claude/cmux/scripts/notify.sh claude "pong \(token)"'
        """
    }

    /// 2人ともつながったら始める（1回の開きにつき1回）
    private func startPingIfReady(_ id: String) {
        guard let runtime = pairs[id], runtime.pingRequested, !runtime.closed,
              runtime.members.values.allSatisfy({ $0.state == .connected }) else { return }
        pairs[id]?.pingRequested = false
        let token = String(UUID().uuidString.prefix(8)).lowercased()
        pairs[id]?.pingToken = token
        Task { await self.pingStart(id: id, token: token) }
    }

    private func pingStart(id: String, token: String) async {
        let deadline = ContinuousClock.now + factory.pingTimeout
        // Claude が空くまで待つ（ユーザーさんがすぐ送ったときなど）。取り次ぎと同じく、作業中・答え待ちには送らない
        while pairs[id]?.pingToken == token, let member = pairs[id]?.members[.claude],
              member.status == .running || member.status == .waiting || !member.pending.isEmpty {
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard pairs[id]?.pingToken == token, let member = pairs[id]?.members[.claude], let connection = member.connection,
              member.state == .connected, member.status != .running, member.status != .waiting, member.pending.isEmpty else {
            pingFinish(id: id, token: token, ok: false, reason: "Claude が空かなかったので、確かめられませんでした")
            return
        }
        let generation = member.generation
        let text = Self.pingRequest(token: token)
        let before = markRunning(id: id, kind: .claude, generation: generation)
        let entry = addScreen(id, .claude, mark: "›", "[つながりの確かめ] Codex への ping を頼みました（印 \(token)）", pending: true)
        let error = await Self.runConfirmed({ try connection.sendConfirmed(text) })
        guard pairs[id] != nil else { return }
        switch error {
        case .writeFailed?, .notRunning?, .rejected?:
            // 届いていない
            restoreStatus(id: id, kind: .claude, generation: generation, to: before)
            removeScreen(id, .claude, entry: entry)
            pingFinish(id: id, token: token, ok: false, reason: "Claude に頼めませんでした")
            return
        default:
            // 送れた・届いたか分からない（Claude の stream-json には受け付けの返事が無い）
            settleScreen(id, .claude, entry: entry)
        }
        try? await Task.sleep(until: deadline)
        let seconds = Int(factory.pingTimeout.components.seconds)
        pingFinish(id: id, token: token, ok: false, reason: "\(seconds) 秒たっても pong が届きませんでした")
    }

    /// つながりの確かめの返事の形（文の全体が「pong <16進の8文字>」。前後の空白は除く）なら、相方に届けずに outbox から消す。
    /// 今待っている印なら ✓ を出す。期限のあと・開き直したあと・アプリを開き直したあとの返事も、印を覚えていなくても形で見分けて届けない
    /// （#17 必須2・再確認の必須）。印を含む普通の伝言は、形が違うのでそのまま届ける（#17 必須1）
    private func consumePong(id: String, item: RelayItem) -> Bool {
        guard item.from == .codex, item.to == .claude, pairs[id] != nil else { return false }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPong(text) else { return false }
        try? FileManager.default.removeItem(at: item.url)
        if let token = pairs[id]?.pingToken, text == "pong \(token)" {
            pingFinish(id: id, token: token, ok: true, reason: "")
        }
        return true
    }

    /// 「pong 」のあとに、印（UUID の頭の8文字を小文字にしたもの）の形が続くか
    static func isPong(_ text: String) -> Bool {
        guard text.hasPrefix("pong ") else { return false }
        let token = text.dropFirst("pong ".count)
        return token.count == 8 && token.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// 結果を2人の画面の末尾に1行で出す（同じ印で2回は出さない）
    private func pingFinish(id: String, token: String, ok: Bool, reason: String) {
        guard pairs[id]?.pingToken == token else { return }
        pairs[id]?.pingToken = nil
        let line = ok ? "つながりの確かめ: Claude → Codex（ping）・Codex → Claude（pong）が届きました"
                      : "つながりの確かめ: \(reason)"
        for kind in [AgentKind.claude, .codex] { addScreen(id, kind, mark: ok ? "✓" : "✗", line) }
    }

    /// 知らせを組の様子に入れる。世代が違う（つなぎ直した前の）知らせは捨てる
    private func apply(id: String, kind: AgentKind, generation: Int, event: ConnectionEvent) {
        guard var member = pairs[id]?.members[kind], member.generation == generation else { return }
        var becameIdle = false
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
            becameIdle = member.status == .running && status == .idle
            member.status = status
        case .message(let message):
            pairs[id]?.messages.append(PairMessage(source: kind, from: .agent(kind), to: .user, text: message.text,
                                                   date: message.date ?? Date(),
                                                   images: message.images.map { PairImage(path: $0.path, caption: $0.prompt) }))
            addScreen(id, kind, mark: kind == .claude ? "⏺" : "•", Self.withImages(message.text, count: message.images.count))
        case .tool(let tool):
            // Claude は「Bash(命令)」、Codex は「Ran 命令」の形（それぞれの端末の見た目に寄せる）
            let line = kind == .claude ? tool.name + (tool.detail.map { "(\($0))" } ?? "")
                                       : tool.name + (tool.detail.map { " " + $0 } ?? "")
            addScreen(id, kind, mark: kind == .claude ? "⏺" : "•", line)
        case .request(let request):
            member.pending.append(request)
            member.pendingDates[request.id] = Date()
        case .requestResolved(let requestId, _):
            member.pending.removeAll { $0.id == requestId }
            member.pendingDates[requestId] = nil
        case .usage(let usage):
            if let percent = usage.contextPercent { member.contextPercent = percent }
            // 使用率は % で届く（Claude は ClaudeConnection で unifiedWindows の 0〜1 を 100 倍、Codex は usedPercent）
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
        if becameIdle { noticeIdle(id: id, kind: kind) }
    }

    /// 作業中 → 待機中に変わった1回につき、そのとき作業中のほかの人にだけ知らせる。
    /// 待機中の人には送らない（新しい番を始めてしまい、知らせが行き来するため）。届けられなければ捨てる（送り直さない）
    private func noticeIdle(id: String, kind: AgentKind) {
        guard let runtime = pairs[id], !runtime.closed else { return }
        let text = Self.idleNotice(of: kind)
        for (other, member) in runtime.members where other != kind && member.status == .running && member.pending.isEmpty {
            // 受け手の番は、予約するこの時点で控える。送るまでに番が変わったら捨てる（252番 必須1）
            guard let connection = member.connection, let turn = connection.noticeTurn() else { continue }
            Task.detached(priority: .utility) { try? connection.sendNotice(text, turn: turn) }
        }
    }
}
