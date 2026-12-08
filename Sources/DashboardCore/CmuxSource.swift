import Foundation

/// cmux の組の持ち主。今の Collector・Pairs・Actions を包む（中身は変えない）。
/// 送る・キー・答えは、PairActions に相手を選び直させず、ここで集め直して6項目が合うペインを選び、そのペインに送る（179番 必須1）。
/// 集め直し・送り先は差し替えられる（試しで本物の cmux に送らないため）。どれも時間がかかるので、画面の外の処理で動かす。
public final class CmuxSource: TerminalPairSource, @unchecked Sendable {
    public struct Operations: Sendable {
        public var collect: @Sendable (_ tailLines: Int, _ onlyWorkspace: String?) throws -> [Agent]
        public var sendMessage: @Sendable (_ agent: Agent, _ text: String, _ force: Bool) throws -> Void
        public var sendKey: @Sendable (_ agent: Agent, _ key: String, _ force: Bool) throws -> Void
        public var readScreen: @Sendable (_ surfaceRef: String, _ lines: Int) -> [String]?
        public var request: @Sendable (_ pairId: String, _ agent: Agent) -> InputRequest?
        public var messages: @Sendable (_ pair: Pair) -> [PairMessage]
        /// Esc のあと、画面が閉じるのを待つ時間
        public var settle: @Sendable () -> Void

        public static let live = Operations(
            collect: { try Collector.collect(tailLines: $0, onlyWorkspace: $1) },
            sendMessage: { try Actions.sendMessage(to: $0, text: $1, force: $2) },
            sendKey: { try Actions.sendKey(to: $0, key: $1, force: $2) },
            readScreen: { Collector.readScreen(surfaceRef: $0, lines: $1) },
            request: { Pairs.request(pairId: $0, agent: $1) },
            messages: { Pairs.messages(for: $0) },
            settle: { Thread.sleep(forTimeInterval: 1.0) })

        public init(collect: @escaping @Sendable (Int, String?) throws -> [Agent],
                    sendMessage: @escaping @Sendable (Agent, String, Bool) throws -> Void,
                    sendKey: @escaping @Sendable (Agent, String, Bool) throws -> Void,
                    readScreen: @escaping @Sendable (String, Int) -> [String]?,
                    request: @escaping @Sendable (String, Agent) -> InputRequest?,
                    messages: @escaping @Sendable (Pair) -> [PairMessage],
                    settle: @escaping @Sendable () -> Void) {
            self.collect = collect
            self.sendMessage = sendMessage
            self.sendKey = sendKey
            self.readScreen = readScreen
            self.request = request
            self.messages = messages
            self.settle = settle
        }
    }

    public let origin = PairOrigin.cmux
    private let ops: Operations
    private let tailLines: Int
    private let lock = NSLock()
    /// 最後に集めた組（履歴を読むため）。lock の中でだけ触る
    private var lastPairs: [String: Pair] = [:]

    public init(operations: Operations = .live, tailLines: Int = 12) {
        ops = operations
        self.tailLines = tailLines
    }

    // MARK: - 様子

    public func snapshot() async throws -> [PairState] {
        let ops = self.ops, tailLines = self.tailLines
        let (pairs, states): ([Pair], [PairState]) = try await Task.detached(priority: .utility) {
            let pairs = Pairs.group(try ops.collect(tailLines, nil))
            return (pairs, pairs.map { Self.state($0, ops: ops) })
        }.value
        lock.withLock { lastPairs = Dictionary(pairs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
        return states
    }

    static func state(_ pair: Pair, ops: Operations) -> PairState {
        let pairId = PairOrigin.cmux.prefix + pair.id
        let members = pair.members.map { agent -> MemberState in
            let target = target(pairId: pairId, agent: agent)
            var pending: [PendingRequest] = []
            if agent.status == .waiting, let request = ops.request(pair.id, agent) {
                pending = [Self.pending(request, target: target)]
            }
            return MemberState(target: target, status: agent.status, connection: .connected,
                               contextPercent: agent.ctx, fiveHour: agent.fiveHour, sevenDay: agent.sevenDay,
                               task: agent.task, progress: agent.taskProgress, pending: pending, cmuxAgent: agent)
        }
        return PairState(id: pairId, name: pair.name, origin: .cmux, folder: nil, members: members,
                         capabilities: .terminal, watchedBy: pair.watchedBy)
    }

    static func target(pairId: String, agent: Agent) -> TargetKey {
        TargetKey(pairId: pairId, agent: agent.kind, generation: 0, conversation: agent.surfaceRef, pane: CmuxPane(agent))
    }

    /// 今の InputRequest を PendingRequest に移しかえる。質問の ID は並び順の番号
    static func pending(_ request: InputRequest, target: TargetKey) -> PendingRequest {
        let items = request.questions.enumerated().map { index, q in
            PendingRequest.QuestionItem(id: String(index), header: q.header, text: q.text, options: q.options,
                                        multiSelect: q.multiSelect,
                                        // 記録の質問は自分で書いた文でも答えられる。文の質問は文で答える。選択肢の画面は選ぶだけ
                                        allowsOther: request.origin != .screenDialog, isSecret: false)
        }
        return PendingRequest(key: RequestKey(target: target, requestId: request.id), kind: .question(items),
                              date: request.date, cmuxOrigin: request.origin)
    }

    public func history(pairId: String) async -> [PairMessage] {
        guard let raw = Self.rawId(pairId) else { return [] }
        let ops = self.ops, tailLines = self.tailLines
        let cached = lock.withLock { lastPairs[raw] }
        return await Task.detached(priority: .utility) { () -> [PairMessage] in
            let pair = cached ?? (try? Pairs.group(ops.collect(tailLines, raw)).first { $0.id == raw })
            return pair.map(ops.messages) ?? []
        }.value
    }

    // MARK: - 送る

    public func send(_ text: String, attachments: [String], to target: TargetKey, replyTo: RequestKey?,
                     check: SendCheck?) async throws {
        // cmux では、添付は今のとおり本文の中のパスとして送る（画面が本文に入れる）
        guard attachments.isEmpty else { throw PairHubError.notSupported }
        try await offMain { [self] in
            let agent = try resolve(target)
            let force = try verify(agent, check)
            if let replyTo {
                let request = try pendingRequest(agent, replyTo)
                // 選択肢の質問は、文では答えない（今の PairActions.send と同じ）
                if request.isChoice { throw PairHubError.failed(PairActions.Failure.requestNeedsChoice.description) }
            }
            try ops.sendMessage(agent, text, force)
        }
    }

    public func sendKey(_ key: String, to target: TargetKey, replyTo: RequestKey?, check: SendCheck?) async throws {
        try await offMain { [self] in
            let agent = try resolve(target)
            let force = try verify(agent, check)
            if let replyTo { _ = try pendingRequest(agent, replyTo) }
            try ops.sendKey(agent, key, force)
        }
    }

    /// Claude の記録の選択肢の質問に答える。Esc で閉じてから、同じペインが閉じて質問が片づいたことを確かめて、答えの文を送る。
    /// 別のペインに置き換わっていたら、文を送らない（179番 必須1）
    public func answer(_ key: RequestKey, answers: [String: [String]]) async throws {
        try await offMain { [self] in
            let agent = try resolve(key.target)
            let request = try pendingRequest(agent, key)
            guard request.origin == .claudeRecord else {
                throw PairHubError.failed(PairActions.Failure.requestNotAnswerableHere.description)
            }
            let cleaned = request.questions.indices.map { index in
                (answers[String(index)] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            guard Set(answers.keys) == Set(request.questions.indices.map(String.init)), !cleaned.contains(where: \.isEmpty) else {
                throw PairHubError.invalidAnswer
            }
            try ops.sendKey(agent, "escape", true)
            ops.settle()
            let after = try resolve(key.target)
            let stillOpen = after.sections.isDialog
                || (after.status == .waiting && ops.request(Self.rawId(key.target.pairId) ?? "", after)?.id == request.id)
            guard !stillOpen else { throw PairHubError.failed(PairActions.Failure.questionStillOpen.description) }
            // 同じペインで別の入力待ちに移っていたら、前の答えを入れない（182番 必須2）
            guard after.status != .waiting else { throw PairHubError.changedQuestion }
            // 画面を読めず、閉じたか確かめられないときも送らない（184番 必須1）
            guard after.status != .unknown else { throw PairHubError.failed(PairActions.Failure.questionStillOpen.description) }
            try ops.sendMessage(after, PairActions.answerText(request, cleaned), false)
        }
    }

    /// cmux の組には、許可の要求（PendingRequest.permission）は無い（選択肢の画面はキーで答える）
    public func decide(_ key: RequestKey, allow: Bool) async throws {
        throw PairHubError.notSupported
    }

    /// 今の cmux の作りに、作業を止める操作は無い
    public func interrupt(_ target: TargetKey) async throws {
        throw PairHubError.notSupported
    }

    public func readScreen(_ target: TargetKey, lines: Int) async throws -> [String] {
        guard Self.rawId(target.pairId) != nil, let pane = target.pane else { throw PairHubError.notSupported }
        let ops = self.ops
        return try await Task.detached(priority: .userInitiated) {
            guard let lines = ops.readScreen(pane.surfaceRef, lines) else { throw PairHubError.failed("画面を読めませんでした") }
            return lines
        }.value
    }

    // MARK: - 照らし合わせ

    static func rawId(_ pairId: String) -> String? {
        pairId.hasPrefix(PairOrigin.cmux.prefix) ? String(pairId.dropFirst(PairOrigin.cmux.prefix.count)) : nil
    }

    /// その組だけ集め直し、6項目（種類と CmuxPane の5つ）が合うペインを1つ選ぶ。無ければ staleTarget
    private func resolve(_ target: TargetKey) throws -> Agent {
        guard let raw = Self.rawId(target.pairId), let pane = target.pane else { throw PairHubError.staleTarget }
        let agents = try ops.collect(tailLines, raw)
        let found = agents.filter { $0.kind == target.agent && $0.kind != .watcher && pane.matches($0) }
        guard found.count == 1,
              Pairs.group(agents).contains(where: { $0.id == raw && $0.members.contains(found[0]) }) else {
            throw PairHubError.staleTarget
        }
        return found[0]
    }

    /// 確認を開いた時点と比べる（今の画面の changedStatus・changedQuestion と同じ）。送るときの force を返す
    private func verify(_ agent: Agent, _ check: SendCheck?) throws -> Bool {
        let currentForce = agent.status == .waiting && agent.waitingReason == .dialog
        guard let check else {
            // 確認の様子を渡されないときは、選択肢の画面へは送らない
            if currentForce { throw PairHubError.changedStatus }
            return false
        }
        guard agent.status == check.status, agent.waitingReason == check.waitingReason else { throw PairHubError.changedStatus }
        if currentForce {
            guard let tail = check.screenTail, tail == agent.screenTail else { throw PairHubError.changedQuestion }
        }
        return currentForce
    }

    /// 返信先の質問が、そのペインで今も待っているか
    private func pendingRequest(_ agent: Agent, _ key: RequestKey) throws -> InputRequest {
        guard agent.status == .waiting, let raw = Self.rawId(key.target.pairId),
              let request = ops.request(raw, agent), request.id == key.requestId else {
            throw PairHubError.staleRequest
        }
        return request
    }

    private func offMain(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }
}

extension Agent {
    /// 試し用（dashboard-dump の --hub-mock-probe）。本物の cmux を使わずに、組の照らし合わせを確かめるためだけに使う
    public static func forTesting(kind: AgentKind, status: AgentStatus, waitingReason: WaitingReason?, workspaceRef: String,
                                  workspaceId: String?, paneRef: String, surfaceRef: String, tty: String,
                                  screenTail: [String] = [], sections: ScreenSections = .empty, historyPath: String? = nil) -> Agent {
        var agent = Agent(kind: kind, status: status, waitingReason: waitingReason, workspaceRef: workspaceRef,
                          workspaceTitle: "test", workspaceId: workspaceId, paneRef: paneRef, surfaceRef: surfaceRef,
                          surfaceTitle: "test", tty: tty, screenTail: screenTail)
        agent.sections = sections
        agent.historyPath = historyPath
        return agent
    }
}
