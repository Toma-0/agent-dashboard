import Foundation

/// Codex を画面なしで動かし、`codex app-server --listen stdio://`（JSON-RPC。1行1つ）でやりとりする（160番で試した形）。
/// - 選択肢の質問（item/tool/requestUserInput）は実験の機能なので、initialize で experimentalApi を有効にする
/// - 子プロセスの動かし方・書き込みの期限・止め方・順番の決まりは LineProcess（共通）。
///   この型の状態も LineProcess の queue の列の中でだけ触る。
/// - 知らない種類の要求（ログインの更新など）は、つなぎを止めずに「できません」と返して続ける。数は unknownRequests に残す
/// - 会話を始めたら、返ってきた作業場所・隔離の範囲・承認の方針を照らし合わせ、頼んだより弱ければ送らずに止める（175番 必須3）
public final class CodexConnection: AgentConnection, MemberAccessConnection, @unchecked Sendable {
    static let knownPaths = [
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex",
        NSHomeDirectory() + "/.local/bin/codex",
    ]
    /// こちらからの呼び出しの返事を待つ時間。過ぎたらつなぎを止める（利用上限の取得だけは止めない）
    static let callTimeout: TimeInterval = 30
    /// 承認の方針の強さ（小さいほど強い）。これ以外の形（細かく分けた指定など）は判定できないので止める
    static let approvalRank = ["untrusted": 0, "on-request": 1, "never": 2]
    /// 頼んだ隔離の範囲ごとに、返ってきてよい種類（160番・175番で本物が返した形）
    static let allowedSandboxTypes = ["read-only": ["readOnly"], "workspace-write": ["readOnly", "workspaceWrite"]]

    /// 本物の codex の場所。cmux の中継は除く
    public static func findExecutable() -> String? {
        LineProcess.find("codex", knownPaths: knownPaths)
    }

    static let supportsDelegation: Bool = {
        guard let path = findExecutable() else { return false }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            _ = try runProcess(path, ["app-server", "generate-json-schema", "--experimental", "--out", dir.path], timeout: 12)
            for file in ["ThreadStartParams.json", "ThreadResumeParams.json"] {
                let data = try Data(contentsOf: dir.appendingPathComponent("v2").appendingPathComponent(file))
                guard let schema = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let fields = schema["properties"] as? [String: Any], fields["approvalsReviewer"] != nil,
                      let defs = schema["definitions"] as? [String: Any],
                      let reviewer = defs["ApprovalsReviewer"] as? [String: Any],
                      (reviewer["enum"] as? [String])?.contains("auto_review") == true else { return false }
            }
            return true
        } catch { return false }
    }()

    public let events: AsyncStream<ConnectionEvent>
    public let generation: Int
    /// 標準エラーに出た量（中身は読まない）
    public var stderrBytes: Int { proc.queue.sync { proc.stderrCount } }
    /// 「できません」と返した知らない要求の数
    public var unknownRequests: Int { proc.queue.sync { unknownCount } }

    private struct QuestionSpec {
        let id: String
        let text: String
        let options: [String]
    }

    /// 自分で書いた答えを Codex に渡すときの頭（Codex の画面が、選択肢でない答えをこの形で返す）
    static let userNotePrefix = "user_note: "

    private struct Pending {
        /// 届いた要求 ID（数か文字列）。答えるときにそのまま返す
        let rawId: Any
        let kind: ConnectionRequest.Kind
        let allowable: Bool
        /// 選択肢の質問のとき、質問ごとの ID・文・選択肢
        let questions: [QuestionSpec]
        /// 答えを送っている途中（二重に送らない）
        var responding = false
        /// 相手が片づけた（serverRequest/resolved）。まだ書き始めていない答えは送らない
        var peerResolved = false
    }

    private let continuation: AsyncStream<ConnectionEvent>.Continuation
    private let executable: String?
    private var sandbox: String
    private var approvalPolicy: String
    private var access: MemberAccess?
    private let model: String?
    private let developerInstructions: String?
    private let environment: [String: String]
    private let extraArgs: [String]
    private let proc = LineProcess(label: "CodexConnection")

    // ここから下は proc.queue の列の中でだけ触る
    private var started = false
    private var nextCallId = 0
    private var calls: [Int: (done: (Result<[String: Any], ConnectionError>) -> Void,
                              rejected: (([String: Any]) -> Void)?)] = [:]
    private var pending: [String: Pending] = [:]
    private var seenRequestIds: Set<String> = []
    private var unknownCount = 0
    private var threadId: String?
    private var threadModel: String?
    private var availableModels: [String] = []
    private var replacementModel: String?
    private var pingTurn: (id: String, token: String)?

    /// 照らし合わせて確かめた作業場所（実体のパス）
    private var threadCwd: String?
    private var currentTurnId: String?
    /// 今の会話が作業中（activeFlags の無い active）と確かめられたか。許可待ち・待機中・異常・知らない状態では外し、
    /// 知らせを足さない（252番 必須1・254番 必須）
    private var turnRunning = false
    /// プランの利用枠を使い切ったか（最後に届いた利用上限から。isPlanLimitReached）。使い切ったあとの画像の生成はクレジットを使うので止める
    private var planLimitReached = false
    /// 利用上限が一度でも届いたか。届く前（返事待ち・失敗）は、枠が残っているか分からないので、画像の生成を止める（#95 の P1）
    private var planLimitKnown = false
    /// 生成中の画像の番（始まりを通した画像だけ）。途中で枠を使い切ったと分かったら、この番を止める（#95 の P1）
    private var imageTurn: String?
    /// 始まったファイル変更の項目（今の会話のもの。項目 ID → 番の ID・変更の一覧）。ファイル変更の確認には中身が入っていないので、
    /// 同じ項目 ID の始まりの知らせ（確認より先に届く）から、変える場所と差分を出す（#121）。項目の終わり・番の終わりで捨てる
    private var startedFileChanges: [String: (turnId: String?, changes: Any?)] = [:]

    /// sandbox: "read-only" / "workspace-write"。approvalPolicy: "untrusted" / "on-request" / "never"（160番）
    /// developerInstructions: 会話を始める・続きから開くときに渡す指示文（直接の組の相方への送り方など）
    /// extraArgs: `app-server --listen stdio://` のあとに足す指定（設定の上書き・機能の切り替えなど）
    public init(executable: String? = nil, sandbox: String = "workspace-write", approvalPolicy: String = "on-request",
                model: String? = nil, developerInstructions: String? = nil, environment: [String: String] = [:],
                extraArgs: [String] = []) {
        self.executable = executable ?? Self.findExecutable()
        self.environment = environment
        self.extraArgs = extraArgs
        self.sandbox = sandbox
        self.approvalPolicy = approvalPolicy
        self.model = model
        self.developerInstructions = developerInstructions
        generation = ConnectionGeneration.next()
        (events, continuation) = AsyncStream.makeStream(of: ConnectionEvent.self)
        proc.onLine = { [weak self] line in self?.handle(line: line) }
        proc.onFinish = { [weak self] reason in self?.finish(reason: reason) }
    }

    /// 起動して、会話を始める（resume があればその threadId の会話を再開する）。会話の用意と照らし合わせが済むまで待つ
    public func start(folder: URL, resume threadId: String?) throws {
        try start(folder: folder, resume: threadId, access: nil)
    }

    func start(folder: URL, resume threadId: String?, access: MemberAccess?) throws {
        try proc.queue.sync {
            guard !started else { throw ConnectionError.alreadyStarted }
            started = true
            self.access = access
            if access == .full {
                sandbox = "danger-full-access"
                approvalPolicy = "never"
            }
        }
        guard let executable else {
            proc.finishWithoutProcess("見つからない")
            throw ConnectionError.notFound
        }
        do { try proc.start(executable: executable, arguments: ["app-server", "--listen", "stdio://"] + extraArgs, folder: folder,
                            environment: environment) } catch {
            proc.finishWithoutProcess("起動できなかった")
            throw error
        }
        do {
            let hello = try call("initialize", ["clientInfo": ["name": "agent_dashboard", "title": "Agent Dashboard", "version": "0.1"],
                                                "capabilities": ["experimentalApi": true]])
            try proc.write(["method": "initialized"])
            var params: [String: Any] = ["cwd": folder.path, "sandbox": sandbox, "approvalPolicy": approvalPolicy]
            params["approvalsReviewer"] = access == .delegated ? "auto_review" : "user"
            if let model { params["model"] = model }
            if let developerInstructions { params["developerInstructions"] = developerInstructions }
            var resumed: [String: Any]?
            if let threadId {
                var resumeParams = params
                resumeParams["threadId"] = threadId
                // 初回の発言前に閉じた会話は、ID があっても再開する履歴が無いことがある。
                var missingHistory = false
                do {
                    resumed = try call("thread/resume", resumeParams) { error in
                        missingHistory = error["code"] as? Int == -32600
                            && error["message"] as? String == "no rollout found for thread id \(threadId)"
                    }
                } catch ConnectionError.writeFailed where missingHistory {
                    resumed = nil
                }
            }
            let opened: [String: Any]
            if let resumed {
                opened = resumed
            } else {
                params["ephemeral"] = false
                opened = try call("thread/start", params)
            }
            let id = (opened["thread"] as? [String: Any])?["id"] as? String
            let problem: String?
            if id?.isEmpty != false {
                problem = "会話の ID が返らなかった"
            } else if resumed != nil, id != threadId {
                problem = "再開した会話の ID がちがう"
            } else {
                problem = protectionProblem(opened, folder: folder)
            }
            if let problem {
                proc.queue.sync { proc.fail(problem) }
                throw ConnectionError.launchFailed
            }
            proc.queue.sync {
                self.threadId = id
                threadModel = opened["model"] as? String
                threadCwd = Self.realPath(folder.path)
                continuation.yield(.started(sessionId: id!, version: hello["userAgent"] as? String, tools: []))
            }
            // 利用上限は、返事を待たずに頼む。返事が無くても、つなぎは止めない（175番 必須4）
            _ = try? request("account/rateLimits/read", [:], failOnTimeout: false) { [weak self] result in
                if case .success(let r) = result { self?.yieldRateLimits(r["rateLimits"] as? [String: Any]) }
            }
            // 選べるモデルも、返事を待たずに頼む。返事が無い・読めないときは出さない（画面は「決まりのまま」だけになる。#135）
            _ = try? request("model/list", [:], failOnTimeout: false) { [weak self] result in
                guard let self, case .success(let r) = result, let names = Self.modelNames(r) else { return }
                let choices = r["data"] as? [[String: Any]] ?? []
                let preferred = choices.first { $0["isDefault"] as? Bool == true }?["model"] as? String
                availableModels = names.filter { $0 == preferred } + names.filter { $0 != preferred }
                continuation.yield(.models(names))
            }
        } catch {
            proc.stop()
            throw error
        }
    }

    public func send(_ text: String) throws {
        try send(text, planMode: false)
    }

    /// 文と画像を送る。画像は localImage（ファイルの場所）で渡す（195番。本物で png を確かめた）
    public func send(_ text: String, images: [URL]) throws {
        try send(text, planMode: false, images: images)
    }

    /// turn/start の返事まで待つ（200番 必須1）。エラーの返事は rejected、返事が無いまま切れた・期限切れは noReply
    public func sendConfirmed(_ text: String) throws {
        final class Box: @unchecked Sendable { var result: Result<[String: Any], ConnectionError>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        do {
            try startTurn(text, planMode: false, images: []) { result in box.result = result; done.signal() }
        } catch ConnectionError.writeUnconfirmed { throw ConnectionError.noReply }
        done.wait()
        // 受け付けは返事に始まった回の ID があるときだけ、断りはエラーの返事のときだけ。ほかは分からない（203番 必須2）
        switch try proc.queue.sync(execute: { box.result! }) {
        case .success(let r):
            guard let id = (r["turn"] as? [String: Any])?["id"] as? String, !id.isEmpty else { throw ConnectionError.noReply }
        case .failure(.writeFailed): throw ConnectionError.rejected
        case .failure: throw ConnectionError.noReply
        }
    }

    /// planMode: 計画モードで送る（160番で、選択肢の質問はこのモードで確かめた）
    public func send(_ text: String, planMode: Bool, images: [URL] = []) throws {
        try startTurn(text, planMode: planMode, images: images, then: nil)
    }

    /// turn/start を送る。then は返事・失敗のあとに queue の列で呼ぶ
    /// （エラーの返事は writeFailed、結果もエラーも無い返事は noReply、返事が無いまま切れた・期限切れは notRunning）
    private func startTurn(_ text: String, planMode: Bool, images: [URL],
                           then: ((Result<[String: Any], ConnectionError>) -> Void)?) throws {
        var input: [[String: Any]] = [["type": "text", "text": text]]
        for url in images {
            guard ImageFile.read(url) != nil else { throw ConnectionError.unreadableImage }
            input.append(["type": "localImage", "path": url.path])
        }
        let (threadId, model, replacement): (String, String?, String?) = try proc.queue.sync {
            guard proc.accepting, let id = self.threadId else { throw ConnectionError.notRunning }
            // 書く前に流す（相手がすぐ答えても、running が idle の後に来ないように）
            continuation.yield(.status(.running))
            return (id, replacementModel ?? threadModel, replacementModel)
        }
        var params: [String: Any] = ["threadId": threadId, "input": input]
        if let replacement { params["model"] = replacement }
        let ping = then == nil ? nil : Self.checkToken(text)
        let effort = DirectSource.effort(environment: environment)
        if let effort { params["effort"] = effort }
        if planMode, let model {
            params["collaborationMode"] = ["mode": "plan", "settings": ["model": model, "reasoning_effort": (effort as Any?) ?? NSNull(),
                                                                         "developer_instructions": NSNull()]]
        }
        // turn/start の返事は待たない（答えは知らせで届く）。断られた・期限までに返事が無いときは、答えの終わり（エラー）として知らせる。
        // 受け付けたか分からない返事（noReply）では、終わりも待機も出さない。相手が知らせる状態に任せる（209番 必須）
        _ = try request("turn/start", params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let r):
                currentTurnId = (r["turn"] as? [String: Any])?["id"] as? String
                pingTurn = nil
                if let ping, let id = currentTurnId, !id.isEmpty { pingTurn = (id, ping) }
            case .failure(.noReply): break
            case .failure:
                continuation.yield(.turnFinished(isError: true))
                continuation.yield(.status(pending.isEmpty ? .idle : .waiting))
            }
            then?(result)
        }
    }

    /// 選択肢の質問に答える。answers は「質問の文 → 選んだ選択肢」。全問に、その質問の選択肢から1つずつ答える（175番 必須5）。
    /// 選択肢にない文1つは、自由入力として返す。
    public func answer(requestId: String, generation: Int, answers: [String: [String]]) throws {
        let entry = try reserve(requestId: requestId, generation: generation, allow: true, matches: {
            if case .question = $0 { return true } else { return false }
        }, check: { entry in
            guard Set(answers.keys) == Set(entry.questions.map(\.text)) else { throw ConnectionError.wrongAnswerKind }
            for q in entry.questions {
                guard let a = answers[q.text], a.count == 1,
                      !a[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw ConnectionError.wrongAnswerKind }
            }
        })
        var byId: [String: Any] = [:]
        for q in entry.questions {
            let a = answers[q.text]!
            byId[q.id] = ["answers": q.options.contains(a[0]) ? a : [Self.userNotePrefix + a[0]]]
        }
        try respond(requestId: requestId, rawId: entry.rawId, ["result": ["answers": byId]])
    }

    public func decide(requestId: String, generation: Int, allow: Bool) throws {
        let entry = try reserve(requestId: requestId, generation: generation, allow: allow) {
            switch $0 {
            case .permission: return true
            case .unsupported: return !allow
            case .question: return false
            }
        }
        switch entry.kind {
        case .permission:
            try respond(requestId: requestId, rawId: entry.rawId, ["result": ["decision": allow ? "accept" : "decline"]])
        default:
            try respond(requestId: requestId, rawId: entry.rawId,
                        ["error": ["code": -32000, "message": "ユーザーが拒否しました"]])
        }
    }

    /// 指定した番がまだ今の番のときだけ止める（遅れて動いても、あとの別の番を止めない。#95 の P2）。列の外から呼ぶ
    private func interrupt(turn: String) throws {
        let threadId: String = try proc.queue.sync {
            guard proc.accepting, let id = self.threadId, self.currentTurnId == turn else { throw ConnectionError.notRunning }
            return id
        }
        _ = try request("turn/interrupt", ["threadId": threadId, "turnId": turn]) { _ in }
    }

    /// 画像の生成を止めて知らせる（列の中から呼ぶ）。止める呼び出しは列の中で返事を待つので、列の外から送る
    private func stopImage(turn: String?, text: String) {
        continuation.yield(.message(ConnectionMessage(role: .assistant, text: text, date: nil)))
        guard let turn else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in try? self?.interrupt(turn: turn) }
    }

    /// 作業を止める（turn/interrupt。仕様で確かめた形。まだ試していない）
    public func interrupt() throws {
        let (threadId, turnId): (String, String) = try proc.queue.sync {
            guard proc.accepting, let id = self.threadId, let turn = self.currentTurnId else { throw ConnectionError.notRunning }
            return (id, turn)
        }
        _ = try request("turn/interrupt", ["threadId": threadId, "turnId": turnId]) { _ in }
    }

    /// 作業中の番に知らせを足す（turn/steer。expectedTurnId が今の番と違えば Codex が断るので、終わった番には入らない）。
    /// 番が増えないことは本物で確かめた（2026-12-09、0.174.0）。答えは待たず、断られても何もしない
    /// 予約したときの番（turn）と、今の番・待っていないこと・答え待ちの要求が無いことを、書く直前にも確かめる（252番 必須1）
    public func sendNotice(_ text: String, turn: String) throws {
        let ok: () -> Bool = { [self] in
            proc.accepting && threadId != nil && currentTurnId == turn && turnRunning && pending.isEmpty
        }
        let thread: String = try proc.queue.sync {
            guard ok(), let id = self.threadId else { throw ConnectionError.notRunning }
            return id
        }
        _ = try request("turn/steer", ["threadId": thread, "expectedTurnId": turn, "input": [["type": "text", "text": text]]],
                        failOnTimeout: false, valid: ok) { _ in }
    }

    public func noticeTurn() -> String? {
        proc.queue.sync { proc.accepting && threadId != nil && turnRunning && pending.isEmpty ? currentTurnId : nil }
    }

    public func stop() { proc.stop() }
    public func waitUntilStopped() -> Bool { proc.waitUntilGone(timeout: LineProcess.goneTimeout) }
    public var isStopped: Bool { proc.waitUntilGone(timeout: 0) }

    // MARK: - 会話を始めたときの照らし合わせ

    private static func realPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// 返ってきた作業場所・隔離の範囲・承認の方針・承認の判断役が、頼んだ通りかそれより強いか。ちがう・判定できないときは理由を返す
    private func protectionProblem(_ opened: [String: Any], folder: URL) -> String? {
        guard let want = Self.realPath(folder.path), let cwd = opened["cwd"] as? String, Self.realPath(cwd) == want else {
            return "作業場所がちがう・確かめられない"
        }
        if access == .full {
            guard let box = opened["sandbox"] as? [String: Any], box["type"] as? String == "dangerFullAccess",
                  opened["approvalPolicy"] as? String == "never", opened["approvalsReviewer"] as? String == "user" else {
                return "フルアクセスの適用を確認できませんでした"
            }
            return nil
        }
        guard let allowedTypes = Self.allowedSandboxTypes[sandbox],
              let box = opened["sandbox"] as? [String: Any], let type = box["type"] as? String, allowedTypes.contains(type),
              box["networkAccess"] as? Bool == false else {
            return "隔離の範囲が頼んだより弱い・確かめられない"
        }
        if type == "workspaceWrite" {
            guard let roots = box["writableRoots"] as? [String],
                  roots.allSatisfy({ root in Self.realPath(root).map { $0 == want || $0.hasPrefix(want + "/") } ?? false }) else {
                return "書き込める場所が作業場所の外にある・確かめられない"
            }
        }
        guard let wantRank = Self.approvalRank[approvalPolicy], let got = opened["approvalPolicy"] as? String,
              let gotRank = Self.approvalRank[got], gotRank <= wantRank else {
            return "承認の方針が頼んだより弱い・確かめられない"
        }
        let reviewer = opened["approvalsReviewer"] as? String
        if access == .delegated {
            guard reviewer == "auto_review", got == "on-request" else { return "代わりに承認の適用を確認できませんでした" }
        } else if reviewer != "user" {
            return "承認の判断がユーザーに来ない設定になっている"
        }
        return nil
    }

    // MARK: - こちらからの呼び出し（JSON-RPC）

    /// 呼び出しを送る。返事は done に（queue の列の中で）渡す。期限までに返事が無ければ done に失敗を渡し、
    /// failOnTimeout ならつなぎも止める
    private func request(_ method: String, _ params: [String: Any], failOnTimeout: Bool = true,
                         valid: @escaping () -> Bool = { true },
                         rejected: (([String: Any]) -> Void)? = nil,
                         done: @escaping (Result<[String: Any], ConnectionError>) -> Void) throws -> Int {
        let id: Int = proc.queue.sync {
            nextCallId += 1
            calls[nextCallId] = (done, rejected)
            return nextCallId
        }
        do { try proc.write(["id": id, "method": method, "params": params], valid: valid) } catch {
            proc.queue.sync { _ = calls.removeValue(forKey: id) }
            throw error
        }
        proc.queue.asyncAfter(deadline: .now() + Self.callTimeout) { [weak self] in
            // 返事が先に来ていれば、もう表に無い
            guard let self, let call = self.calls.removeValue(forKey: id) else { return }
            call.done(.failure(.notRunning))
            if failOnTimeout { self.proc.fail("\(method) の返事が来なかった") }
        }
        return id
    }

    /// 呼び出しを送って返事を待つ（queue の列の外から呼ぶ）。期限は request の側で見る
    private func call(_ method: String, _ params: [String: Any],
                      rejected: (([String: Any]) -> Void)? = nil) throws -> [String: Any] {
        final class Box: @unchecked Sendable { var result: Result<[String: Any], ConnectionError>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        _ = try request(method, params, rejected: rejected) { result in box.result = result; done.signal() }
        done.wait()
        return try proc.queue.sync { try box.result!.get() }
    }

    // MARK: - 答える

    /// 待っている要求を「答えている途中」にする。世代ちがい・無い・途中・種類ちがい・許可できない形・答えの中身が合わないときは断り、
    /// 要求はそのまま残す（選び直せる）
    private func reserve(requestId: String, generation: Int, allow: Bool,
                         matches: (ConnectionRequest.Kind) -> Bool,
                         check: (Pending) throws -> Void = { _ in }) throws -> Pending {
        try proc.queue.sync {
            guard proc.accepting, generation == self.generation, var entry = pending[requestId],
                  !entry.responding, !entry.peerResolved else {
                throw ConnectionError.staleRequest
            }
            guard matches(entry.kind) else { throw ConnectionError.wrongAnswerKind }
            if allow, case .permission = entry.kind, !entry.allowable { throw ConnectionError.notAllowable }
            try check(entry)
            entry.responding = true
            pending[requestId] = entry
            continuation.yield(.status(.running))
            return entry
        }
    }

    /// 答えを書く。書き始める直前に、要求がまだ答え途中で残っていて、相手が片づけていないかを確かめる。
    /// 相手が先に片づけて書かなかったときは cancelled（175番 必須1）。書いたあとに片づいた知らせが来たときは answered
    private func respond(requestId: String, rawId: Any, _ body: [String: Any]) throws {
        var message = body
        message["id"] = rawId
        do {
            try proc.write(message, skipError: .staleRequest, valid: { [unowned self] in
                guard let e = pending[requestId] else { return false }
                return e.responding && !e.peerResolved
            })
        } catch {
            proc.queue.sync {
                if pending[requestId]?.peerResolved == true {
                    pending[requestId] = nil
                    continuation.yield(.requestResolved(id: requestId, how: .cancelled))
                }
            }
            throw error
        }
        proc.queue.sync {
            if pending.removeValue(forKey: requestId) != nil {
                continuation.yield(.requestResolved(id: requestId, how: .answered))
            }
        }
    }

    // MARK: - proc.queue の列の中

    private func finish(reason: String) {
        for id in pending.keys { continuation.yield(.requestResolved(id: id, how: .disconnected)) }
        pending.removeAll()
        let waiting = calls.values
        calls.removeAll()
        for call in waiting { call.done(.failure(.notRunning)) }
        continuation.yield(.ended(reason: reason))
        continuation.finish()
    }

    private func handle(line: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        let method = json["method"] as? String
        if let method, let rawId = json["id"] {
            handleServerRequest(method: method, rawId: rawId, params: json["params"] as? [String: Any] ?? [:])
        } else if let method {
            handleNotification(method, json["params"] as? [String: Any] ?? [:])
        } else if let id = json["id"] as? Int, let (done, rejected) = calls.removeValue(forKey: id) {
            // 成功か断りの一方だけを裏付ける返事だけを採る。両方ある・中身の分からないエラーは noReply（206番 必須）
            let result = json["result"].flatMap { $0 is NSNull ? nil : $0 }
            let error = (json["error"] as? [String: Any]).flatMap { $0["code"] is Int || $0["message"] is String ? $0 : nil }
            let errorPresent = json["error"].map { !($0 is NSNull) } ?? false
            if result != nil, errorPresent { done(.failure(.noReply)) }
            else if let result = result as? [String: Any] { done(.success(result)) }
            else if json["result"] != nil, !errorPresent { done(.success([:])) }
            else if let error {
                rejected?(error)
                done(.failure(.writeFailed))
            }
            else { done(.failure(.noReply)) }
        }
    }

    private func handleNotification(_ method: String, _ params: [String: Any]) {
        switch method {
        case "thread/status/changed":
            // 今の会話の状態だけ反映する（別の会話の idle で、今の会話が待機中になったとみなさない。248番 必須2）
            guard isCurrentThread(params) else { break }
            let status = params["status"] as? [String: Any] ?? [:]
            let flags = status["activeFlags"] as? [String] ?? []
            turnRunning = status["type"] as? String == "active" && flags.isEmpty
            switch status["type"] as? String {
            case "active":
                continuation.yield(.status(flags.isEmpty ? .running : .waiting))
            case "idle":
                continuation.yield(.status(.idle))
            case "systemError": continuation.yield(.status(.unknown))
            default: break
            }
        case "turn/started":
            guard isCurrentThread(params) else { break }
            currentTurnId = (params["turn"] as? [String: Any])?["id"] as? String
        case "item/started":
            if isCurrentThread(params), let ping = pingTurn, params["turnId"] as? String == ping.id,
               (params["item"] as? [String: Any])?["type"] as? String != "userMessage" {
                pingTurn = nil
            }
            // 利用枠を使い切ったあとの画像の生成は、クレジットを使う（ふつうの3〜5倍の速さで枠を使う）。ユーザーさんの決まり「枠の中で止める」に
            // 従い、その画像の番を止めて知らせる。枠が分からないあいだ（利用上限がまだ届いていない）も止める（#95 の P1）。
            // 止めるのは通知にある番（無ければ今の番）。前の番から遅れて届いた通知では、今の番を止めない（#95 の P2）
            if isCurrentThread(params), (params["item"] as? [String: Any])?["type"] as? String == "imageGeneration" {
                let turn = params["turnId"] as? String ?? currentTurnId
                if planLimitReached || !planLimitKnown {
                    stopImage(turn: turn == currentTurnId ? turn : nil,
                              text: planLimitReached ? Self.imageQuotaStopText : Self.imageQuotaUnknownText)
                    break
                }
                // 前の番から遅れて届いた始まりでは、今の番の見張りを変えない（#95 の P2）
                if turn == currentTurnId { imageTurn = turn }
            }
            // ファイル変更の中身を覚えておく（同じ項目 ID の確認で、変える場所・差分を出すため。#121）
            if isCurrentThread(params), let item = params["item"] as? [String: Any], item["type"] as? String == "fileChange",
               let itemId = item["id"] as? String {
                startedFileChanges[itemId] = (params["turnId"] as? String, item["changes"])
            }
            // 道具を使い始めた（画面の末尾に出す。今の会話のものだけ。284番）
            guard isCurrentThread(params), let tool = Self.tool(params["item"] as? [String: Any] ?? [:]) else { break }
            continuation.yield(.tool(tool))
        case "item/completed":
            let item = params["item"] as? [String: Any] ?? [:]
            if item["type"] as? String == "fileChange", isCurrentThread(params), let itemId = item["id"] as? String {
                startedFileChanges[itemId] = nil
            }
            // 発言も今の会話のものだけ出す（別の会話の発言が画面と履歴に入らないように。302番 必須1）
            if item["type"] as? String == "agentMessage", isCurrentThread(params), let text = item["text"] as? String, !text.isEmpty {
                let date = (params["completedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
                continuation.yield(.message(ConnectionMessage(role: .assistant, text: text, date: date)))
            } else if item["type"] as? String == "imageGeneration", isCurrentThread(params) {
                // 見張っている番の画像が終わったときだけ外す（前の番の終わりで、今の番の見張りを外さない。#95 の P2）
                if let turn = params["turnId"] as? String ?? currentTurnId, turn == imageTurn { imageTurn = nil }
                // 画像の生成（195番。本物では savedPath に png が保存され、result に同じ中身の base64 が入っていた）。
                // 相方に渡すこともあるので、今の会話のものだけ出す。時刻は通知の引数にある（200番 必須1・2）
                let date = (params["completedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
                if item["failure"] is [String: Any] {
                    continuation.yield(.message(ConnectionMessage(role: .assistant, text: "画像を生成できませんでした", date: date)))
                } else if let path = item["savedPath"] as? String, FileManager.default.fileExists(atPath: path) {
                    continuation.yield(.message(ConnectionMessage(
                        role: .assistant, text: "画像を生成しました", date: date,
                        images: [ConnectionImage(path: path, prompt: item["revisedPrompt"] as? String)])))
                } else if item["status"] as? String == "completed" {
                    continuation.yield(.message(ConnectionMessage(role: .assistant, text: "画像を生成しました（保存先が分かりません）",
                                                                  date: date)))
                }
            }
        case "turn/completed":
            // 今の会話の番の終わりだけ。別の番の終わりで、今の番の ID を消さない（248番 必須2）
            guard isCurrentThread(params) else { break }
            let turn = params["turn"] as? [String: Any] ?? [:]
            if let id = turn["id"] as? String, id == currentTurnId {
                if turn["status"] as? String == "failed", let failure = turn["error"] as? [String: Any],
                   let reason = (failure["message"] as? String)?.lowercased(),
                   reason.contains("model"), reason.contains("not supported"), reason.contains("account") {
                    let token = pingTurn?.id == id ? pingTurn?.token : nil
                    let next = replacementModel == nil ? availableModels.first { $0 != threadModel && $0 != model } : nil
                    if let next { replacementModel = next }
                    continuation.yield(.unsupportedModel(replacement: next, ping: token))
                }
                pingTurn = nil
                currentTurnId = nil
            }
            if let ended = turn["id"] as? String { startedFileChanges = startedFileChanges.filter { $0.value.turnId != ended } }
            if imageTurn == nil || turn["id"] as? String == imageTurn { imageTurn = nil }
            continuation.yield(.turnFinished(isError: turn["status"] as? String == "failed"))
        case "serverRequest/resolved":
            // 答え途中なら印だけ付ける（まだ書き始めていなければ書かない。片づけは答えた側で）。それ以外は相手が取り消した
            // 今の会話の知らせだけ反映する（176番 必須1）
            if isCurrentThread(params), let id = params["requestId"].map(Self.key), var entry = pending[id] {
                if entry.responding {
                    entry.peerResolved = true
                    pending[id] = entry
                } else {
                    pending[id] = nil
                    continuation.yield(.requestResolved(id: id, how: .cancelled))
                }
            }
        case "thread/tokenUsage/updated":
            let usage = params["tokenUsage"] as? [String: Any] ?? [:]
            let used = (usage["last"] as? [String: Any])?["totalTokens"] as? Double
            if let used, let window = usage["modelContextWindow"] as? Double, window > 0 {
                continuation.yield(.usage(ConnectionUsage(window: nil, status: nil, utilization: nil,
                                                          contextPercent: used / window * 100)))
            }
        case "account/rateLimits/updated":
            yieldRateLimits(params["rateLimits"] as? [String: Any])
        default:
            break
        }
    }

    /// 画像の生成を止めたときに、画面に出す文
    public static let imageQuotaStopText = "プランの利用枠を使い切っているので、画像の生成を止めました（クレジットを使わないため）。枠が戻ってから頼み直してください"
    /// 利用上限がまだ届いていない（枠が残っているか分からない）ときに、画像の生成を止めた文
    public static let imageQuotaUnknownText = "プランの利用枠が残っているか確かめられないので、画像の生成を止めました（クレジットを使わないため）。少し待ってから頼み直してください"

    /// プランの利用枠を使い切ったか: 上限に達した種類（rateLimitReachedType）があるか、どれかの窓の usedPercent が 100 以上
    public static func isPlanLimitReached(_ snapshot: [String: Any]) -> Bool {
        if let reached = snapshot["rateLimitReachedType"], !(reached is NSNull) { return true }
        return ["primary", "secondary"].contains { key in
            ((snapshot[key] as? [String: Any])?["usedPercent"] as? Double).map { $0 >= 100 } ?? false
        }
    }

    /// 受け付けが確かな組の疎通確認だけに使う。送信本文は保持しない。
    private static func checkToken(_ text: String) -> String? {
        guard text.contains("これはつながりの確かめです。"),
              let match = text.range(of: #"ping [0-9a-f]{8}: "#, options: .regularExpression) else { return nil }
        let token = String(text[match].dropFirst(5).prefix(8))
        return text.contains("notify.sh a \"pong \(token)\"") ? token : nil
    }

    /// model/list の返事から、選べるモデルの名前を出す（#135）。data の各項目の model（無ければ id）。隠すもの（hidden）は除く。
    /// 名前は英数字と . _ - : / だけ（画面と起動の指定にそのまま使うため）。data が無ければ nil
    static func modelNames(_ result: [String: Any]) -> [String]? {
        guard let data = result["data"] as? [[String: Any]] else { return nil }
        var names: [String] = []
        for item in data where item["hidden"] as? Bool != true {
            guard let name = (item["model"] as? String) ?? (item["id"] as? String), DirectSource.isModelName(name),
                  !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }

    /// 利用上限。5h・7d は返ってくる順ではなく、窓の長さ（分）で見分ける（160番）
    private func yieldRateLimits(_ snapshot: [String: Any]?) {
        if let snapshot {
            planLimitKnown = true
            planLimitReached = Self.isPlanLimitReached(snapshot)
            // 画像の途中で使い切ったと分かったら、その画像の番を止める（#95 の P1）
            if planLimitReached, let turn = imageTurn {
                imageTurn = nil
                stopImage(turn: turn == currentTurnId ? turn : nil, text: Self.imageQuotaStopText)
            }
        }
        for key in ["primary", "secondary"] {
            guard let w = snapshot?[key] as? [String: Any], let used = w["usedPercent"] as? Double else { continue }
            let minutes = w["windowDurationMins"] as? Int
            let name = minutes == 300 ? "five_hour" : minutes == 10080 ? "seven_day" : minutes.map { "\($0)m" }
            continuation.yield(.usage(ConnectionUsage(window: name, status: nil, utilization: used, contextPercent: nil)))
        }
    }

    /// 確かめた今の会話の知らせ・要求か。会話が決まる前・ID が無い・型ちがい・別の会話は false（176番 必須1）
    /// 道具の項目から、画面に出す名前と一言を作る。道具でない項目（発言・考えなど）は nil
    static func tool(_ item: [String: Any]) -> ConnectionTool? {
        switch item["type"] as? String {
        case "commandExecution":
            var tool = ConnectionTool(name: "Ran", detail: item["command"] as? String)
            for action in item["commandActions"] as? [[String: Any]] ?? [] where action["type"] as? String == "read" {
                guard let path = action["path"] as? String else { continue }
                if path.hasPrefix("/") { tool.filePaths.append(path) }
                else if let cwd = item["cwd"] as? String, cwd.hasPrefix("/") {
                    tool.filePaths.append(URL(fileURLWithPath: cwd).appendingPathComponent(path).path)
                }
            }
            return tool
        case "fileChange":
            let paths = (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
            var tool = ConnectionTool(name: "Edited", detail: paths.isEmpty ? nil : paths.joined(separator: ", "))
            tool.filePaths = paths
            return tool
        case "webSearch": return ConnectionTool(name: "Searched", detail: item["query"] as? String)
        case "mcpToolCall":
            let name = [item["server"] as? String, item["tool"] as? String].compactMap { $0 }.joined(separator: ".")
            return ConnectionTool(name: name.isEmpty ? "Tool" : name, detail: nil)
        case "dynamicToolCall": return ConnectionTool(name: (item["tool"] as? String) ?? "Tool", detail: nil)
        case "imageView": return ConnectionTool(name: "Viewed", detail: item["path"] as? String)
        default: return nil
        }
    }

    private func isCurrentThread(_ params: [String: Any]) -> Bool {
        guard let threadId, let got = params["threadId"] as? String else { return false }
        return got == threadId
    }

    private static func key(_ rawId: Any) -> String {
        if let n = rawId as? Int { return "n:\(n)" }
        return "s:\(rawId)"
    }

    private func handleServerRequest(method: String, rawId: Any, params: [String: Any]) {
        let id = Self.key(rawId)
        guard !seenRequestIds.contains(id) else { return proc.fail("同じ要求 ID が2回届いた") }
        seenRequestIds.insert(id)

        // 確認・質問は、今の会話のものだけ受け付ける。ほかは画面に出さず、答えもしない（176番 必須1）
        let threadBound = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput"]
        if threadBound.contains(method), !isCurrentThread(params) { return }

        let kind: ConnectionRequest.Kind
        var allowable = false
        var questions: [QuestionSpec] = []
        var change: String?
        switch method {
        case "item/commandExecution/requestApproval":
            let command = params["command"] as? String
            kind = .permission(tool: "command", command: command, cwd: params["cwd"] as? String, detail: params["reason"] as? String)
            // 許可できるのは、次をすべて満たすものだけ（175番 必須2）。ほかは拒否だけ
            // - 命令が空でない文字列。種類が command（無い・型ちがいは不可）
            // - 実行場所が、今ある場所として読める（無い・型ちがい・たどれない場所は不可）。
            //   作業場所の外（別の worktree など）でもよい。その場所は画面に出し、PermissionTriage が必ず持ち主に回す
            //   （AI・自動では許可しない）。外の命令が拒否しか押せず、commit・push が止まっていたため
            // - 追加の権限・ネットワークの許可が付いていない
            // - 返せる判断が無い、または一覧で accept を含む（一覧でない形は不可）
            let decisionsOK: Bool
            if Self.isNull(params["availableDecisions"]) {
                decisionsOK = true
            } else if let list = params["availableDecisions"] as? [Any] {
                decisionsOK = list.contains { $0 as? String == "accept" }
            } else {
                decisionsOK = false
            }
            let cwdOK = (params["cwd"] as? String).flatMap(Self.realPath) != nil
            allowable = command.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                && params["kind"] as? String == "command"
                && cwdOK
                && Self.isNull(params["additionalPermissions"])
                && Self.isNull(params["networkApprovalContext"])
                && decisionsOK
        case "item/fileChange/requestApproval":
            // 変更の中身は要求に入っていない。同じ項目 ID の始まりの知らせ（本物の 0.174.0 では確認より先に届く）に
            // 変える場所と差分があるときだけ、場所を画面に出して許可できる（#121）。差分は画面に出さず、AI の説明にだけ渡す（Write と同じ）
            // 許可できるのは、次をすべて満たすものだけ。ほかは拒否だけ
            // - 要求の項目が決まったものだけ（知らない項目があれば、意味の分からない求めとみなす）
            // - 書ける場所を広げる求め（grantRoot）が付いていない
            // - 同じ項目 ID・同じ番の始まりが届いていて、変更の一覧が fileChangeSummary で読める
            let started = (params["itemId"] as? String).flatMap { startedFileChanges[$0] }
            let summary = started.flatMap { s in
                (s.turnId != nil && s.turnId == (params["turnId"] as? String)) ? Self.fileChangeSummary(s.changes) : nil
            }
            let reason = params["reason"] as? String
            let detailLines = [summary?.detail, reason].compactMap { $0 }
            kind = .permission(tool: "fileChange", command: summary?.command, cwd: nil,
                               detail: detailLines.isEmpty ? nil : detailLines.joined(separator: "\n"))
            allowable = summary != nil
                && Set(params.keys).isSubset(of: Self.fileChangeApprovalKeys)
                && Self.isNull(params["grantRoot"])
            change = summary?.change
        case "item/tool/requestUserInput":
            // 全問に、重ならない ID・文と、1つ以上の選択肢があり、秘密の入力でないときだけ質問として出す（175番 必須5）
            let raw = params["questions"] as? [[String: Any]] ?? []
            var usable = !raw.isEmpty
            for q in raw {
                let rawOptions = q["options"] as? [[String: Any]] ?? []
                let options = rawOptions.compactMap { $0["label"] as? String }
                guard let qid = q["id"] as? String, let text = q["question"] as? String,
                      q["isSecret"] as? Bool == false, !options.isEmpty, options.count == rawOptions.count,
                      !questions.contains(where: { $0.id == qid || $0.text == text }) else { usable = false; break }
                questions.append(QuestionSpec(id: qid, text: text, options: options))
            }
            if usable {
                kind = .question(questions.enumerated().map { i, q in
                    InputRequest.Question(header: raw[i]["header"] as? String, text: q.text, options: q.options, multiSelect: false,
                                          allowsOther: true)
                })
            } else {
                kind = .unsupported("requestUserInput")
                questions = []
            }
        default:
            // 知らない種類（ログインの更新など）: つなぎは止めず、「できません」と返す
            unknownCount += 1
            let reply: [String: Any] = ["id": rawId, "error": ["code": -32601, "message": "Agent Dashboard はこの要求に対応していません"]]
            DispatchQueue.global().async { [weak self] in try? self?.proc.write(reply) }
            return
        }
        pending[id] = Pending(rawId: rawId, kind: kind, allowable: allowable, questions: questions)
        continuation.yield(.request(ConnectionRequest(id: id, generation: generation, kind: kind, allowable: allowable,
                                                      change: change)))
        continuation.yield(.status(.waiting))
    }

    /// ファイル変更の確認で、届いてよい項目（本物の 0.174.0 の FileChangeRequestApprovalParams）
    static let fileChangeApprovalKeys: Set<String> = ["threadId", "turnId", "itemId", "startedAtMs", "reason", "grantRoot"]

    /// ファイル変更の一覧から、画面に出す場所（1行に1つ）・一言と、AI の説明に渡す差分を作る（#121）。
    /// 読めない形は nil（拒否だけ）: 一覧でない・空・1つでも次に当たらない変更がある
    /// - 項目が path・kind・diff だけ。path は空でない文字。diff は文字
    /// - kind は add・delete・update のどれか。update の移し先（move_path）は無いか空でない文字。ほかの種類に移し先は付かない
    /// - 場所に、改行などの制御文字・見た目を変える見えない文字（Unicode の Cf。向きの指定など）が無い
    static func fileChangeSummary(_ value: Any?) -> (command: String, detail: String, change: String)? {
        guard let list = value as? [Any], !list.isEmpty else { return nil }
        var lines: [String] = []
        var diffs: [String] = []
        var counts: [String: Int] = [:]
        for entry in list {
            guard let c = entry as? [String: Any], Set(c.keys).isSubset(of: ["path", "kind", "diff"]),
                  let path = c["path"] as? String, isShowablePath(path), let diff = c["diff"] as? String,
                  let kind = c["kind"] as? [String: Any], let type = kind["type"] as? String else { return nil }
            let label: String
            switch type {
            case "add", "delete":
                guard Set(kind.keys) == ["type"] else { return nil }
                label = type == "add" ? "追加" : "削除"
                lines.append("\(label): \(path)")
            case "update":
                guard Set(kind.keys).isSubset(of: ["type", "move_path"]) else { return nil }
                label = "更新"
                if isNull(kind["move_path"]) {
                    lines.append("\(label): \(path)")
                } else if let to = kind["move_path"] as? String, isShowablePath(to) {
                    lines.append("\(label): \(path) → \(to)")
                } else {
                    return nil
                }
            default:
                return nil
            }
            counts[label, default: 0] += 1
            diffs.append("[\(lines.last!)]\n" + diff)
        }
        let parts = ["追加", "更新", "削除"].compactMap { k in counts[k].map { "\(k) \($0)" } }
        return (lines.joined(separator: "\n"),
                "\(list.count) 個のファイルを書き換えます（\(parts.joined(separator: "・"))）",
                diffs.joined(separator: "\n"))
    }

    /// 画面に1行で出せる場所か: 空でなく、制御文字（改行など）・見えない書式の文字（Unicode の Cf）を含まない
    static func isShowablePath(_ path: String) -> Bool {
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !path.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }

    private static func isNull(_ value: Any?) -> Bool { value == nil || value is NSNull }
}
