import Foundation

/// Claude Code を画面なしで動かし、stream-json でやりとりする（161番 9節で試した形）。
/// - `--permission-prompt-tool stdio` で、「実行してよいか」と選択肢の質問がこちらに届く。
///   この指定は `--help` に単独の説明が無く、版が上がると変わるおそれがある（161番 4節）。
/// - 子プロセスの動かし方・書き込みの期限・止め方・順番の決まりは LineProcess（共通）。
///   この型の状態も LineProcess の queue の列の中でだけ触る。
public final class ClaudeConnection: AgentConnection, MemberAccessConnection, @unchecked Sendable {
    static let knownPaths = [
        NSHomeDirectory() + "/.local/bin/claude",
        "/opt/homebrew/bin/claude",
        "/usr/local/bin/claude",
    ]
    /// 許可してよい Bash の要求の、届いた中身の項目（試して確かめた形。すべて画面に出せる）
    static let allowableBashKeys: Set<String> = Set(["command", "description"]).union(bashExtraKeys.keys)
    /// Bash の中身で、画面の一言に出して許可できる項目と型（#121。待つ上限〔ミリ秒〕・裏で動かす）。型が合わなければ拒否だけ
    static let bashExtraKeys: [String: FileValue] = ["timeout": .int, "run_in_background": .bool]
    /// 許可してよい Skill の要求の、届いた中身の項目（#72。すべて画面に出せる）
    static let allowableSkillKeys: Set<String> = ["skill", "args"]

    /// 本物の claude の場所。cmux の中継は除く
    public static func findExecutable() -> String? {
        LineProcess.find("claude", knownPaths: knownPaths)
    }

    static let supportsDelegation: Bool = {
        guard let path = findExecutable(), let help = try? runProcess(path, ["--help"], timeout: 8),
              let start = help.range(of: "--permission-mode ") else { return false }
        return help[start.upperBound...].components(separatedBy: "\n  --")[0].contains("\"auto\"")
    }()

    public let events: AsyncStream<ConnectionEvent>
    public let generation: Int
    /// 標準エラーに出た量（中身は読まない）
    public var stderrBytes: Int { proc.queue.sync { proc.stderrCount } }

    private struct Pending {
        let kind: ConnectionRequest.Kind
        let input: [String: Any]
        let allowable: Bool
        /// 答えを送っている途中（二重に送らない）
        var responding = false
    }

    private let continuation: AsyncStream<ConnectionEvent>.Continuation
    private let executable: String?
    private let extraArgs: [String]
    private var access: MemberAccess?
    private let environment: [String: String]
    private let proc = LineProcess(label: "ClaudeConnection")

    // ここから下は proc.queue の列の中でだけ触る
    private var started = false
    /// 送ってから答えの終わり（result）までの間か（状況の知らせを、作業中の番にだけ足すため）
    private var turnActive = false
    /// 送るたびに増える番の通し番号（知らせを予約した番と、書く直前の番を照らし合わせる。248番 必須1）
    private var turnSeq = 0
    private var pending: [String: Pending] = [:]
    private var seenRequestIds: Set<String> = []

    /// extraArgs: 道具・設定の読み方・モデルなど、足したい指定。environment: 子に足す環境変数（秘密は入れない）
    public init(executable: String? = nil, extraArgs: [String] = [], environment: [String: String] = [:]) {
        self.executable = executable ?? Self.findExecutable()
        self.extraArgs = extraArgs
        self.environment = environment
        generation = ConnectionGeneration.next()
        (events, continuation) = AsyncStream.makeStream(of: ConnectionEvent.self)
        proc.onLine = { [weak self] line in self?.handle(line: line) }
        proc.onFinish = { [weak self] reason in self?.finish(reason: reason) }
    }

    public func start(folder: URL, resume sessionId: String?) throws {
        try start(folder: folder, resume: sessionId, access: nil)
    }

    func start(folder: URL, resume sessionId: String?, access: MemberAccess?) throws {
        try proc.queue.sync {
            guard !started else { throw ConnectionError.alreadyStarted }
            started = true
            self.access = access
        }
        guard let executable else {
            proc.finishWithoutProcess("見つからない")
            throw ConnectionError.notFound
        }
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--permission-prompts", "host", "--permission-prompt-tool", "stdio"]
        if let sessionId { args += ["--resume", sessionId] }
        args += extraArgs
        switch access {
        case .ask: args += ["--permission-mode", "default"]
        case .delegated: args += ["--permission-mode", "auto"]
        case .full: args += ["--permission-mode", "bypassPermissions"]
        case nil: break
        }
        do { try proc.start(executable: executable, arguments: args, folder: folder, environment: environment) } catch {
            proc.finishWithoutProcess("起動できなかった")
            throw error
        }
    }

    public func send(_ text: String) throws {
        try proc.queue.sync {
            guard proc.accepting else { throw ConnectionError.notRunning }
            // 書く前に流す（相手がすぐ答えても、running が idle の後に来ないように）
            continuation.yield(.status(.running))
            turnActive = true
            turnSeq += 1
        }
        try proc.write(["type": "user", "message": ["role": "user", "content": text], "parent_tool_use_id": NSNull()])
    }

    /// 作業中の番に知らせを足す。番の途中に書いた user の行は、その番の中で読まれ、答えの終わりは1回のままだった
    /// （2026-12-09、2.1.339・haiku で本物を確かめた）。答えの終わりと行き違うと、新しい番になることがある
    /// 答え待ちの要求（質問・許可）があるときは書かない。書く直前にも、同じ番で・要求が無いままかを確かめ、変わっていたら捨てる（248番 必須1）
    public func sendNotice(_ text: String, turn: String) throws {
        let ok: () -> Bool = { [self] in proc.accepting && turnActive && pending.isEmpty && String(turnSeq) == turn }
        guard proc.queue.sync(execute: ok) else { throw ConnectionError.notRunning }
        try proc.write(["type": "user", "message": ["role": "user", "content": text], "parent_tool_use_id": NSNull()],
                       valid: ok)
    }

    public func noticeTurn() -> String? {
        proc.queue.sync { proc.accepting && turnActive && pending.isEmpty ? String(turnSeq) : nil }
    }

    /// 文と画像を送る。content を「文の塊・画像の塊（base64）」の並びにする（195番。本物の haiku で png を確かめた）
    public func send(_ text: String, images: [URL]) throws {
        guard !images.isEmpty else { return try send(text) }
        var content: [[String: Any]] = [["type": "text", "text": text]]
        for url in images {
            guard let type = ImageFile.mediaType(url), let data = ImageFile.read(url) else { throw ConnectionError.unreadableImage }
            content.append(["type": "image", "source": ["type": "base64", "media_type": type, "data": data.base64EncodedString()]])
        }
        try proc.queue.sync {
            guard proc.accepting else { throw ConnectionError.notRunning }
            continuation.yield(.status(.running))
            turnActive = true
            turnSeq += 1
        }
        try proc.write(["type": "user", "message": ["role": "user", "content": content], "parent_tool_use_id": NSNull()])
    }

    public func answer(requestId: String, generation: Int, answers: [String: [String]]) throws {
        let entry = try reserve(requestId: requestId, generation: generation, allow: true) {
            // 1つだけ選ぶ質問の答えは1つ
            guard case .question(let questions) = $0 else { return false }
            return questions.allSatisfy { q in q.multiSelect || answers[q.text].map { $0.count == 1 } ?? true }
        }
        // 複数選べる質問は選んだ名前の配列、ほかは名前1つで渡す。
        // 選択肢にない答え（自分で書いた答え）は、複数選べる質問でも文1つで渡す（Agent SDK の「Support free-text input」）
        var multiSelect: Set<String> = []
        var options: [String: [String]] = [:]
        if case .question(let questions) = entry.kind {
            multiSelect = Set(questions.filter(\.multiSelect).map(\.text))
            options = Dictionary(questions.map { ($0.text, $0.options) }, uniquingKeysWith: { a, _ in a })
        }
        var updated = entry.input
        updated["answers"] = Dictionary(uniqueKeysWithValues: answers.map { text, values -> (String, Any) in
            let freeText = values.count == 1 && !(options[text] ?? []).contains(values[0])
            return (text, multiSelect.contains(text) && !freeText ? values : values[0])
        })
        try respond(requestId: requestId, ["behavior": "allow", "updatedInput": updated])
    }

    public func decide(requestId: String, generation: Int, allow: Bool) throws {
        let entry = try reserve(requestId: requestId, generation: generation, allow: allow) {
            switch $0 {
            case .permission: return true
            case .unsupported: return !allow
            case .question: return false
            }
        }
        if allow {
            try respond(requestId: requestId, ["behavior": "allow", "updatedInput": entry.input])
        } else {
            try respond(requestId: requestId, ["behavior": "deny", "message": "ユーザーが拒否しました"])
        }
    }

    public func deny(requestId: String, generation: Int, reason: String) throws {
        _ = try reserve(requestId: requestId, generation: generation, allow: false) {
            switch $0 {
            case .permission, .unsupported: return true
            case .question: return false
            }
        }
        try respond(requestId: requestId, ["behavior": "deny", "message": reason])
    }

    /// 作業を止める（SDK の作りから読んだ形。まだ試していない）
    public func interrupt() throws {
        try proc.queue.sync { guard proc.accepting else { throw ConnectionError.notRunning } }
        try proc.write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    public func stop() { proc.stop() }
    public func waitUntilStopped() -> Bool { proc.waitUntilGone(timeout: LineProcess.goneTimeout) }
    public var isStopped: Bool { proc.waitUntilGone(timeout: 0) }

    // MARK: - 答える

    /// 待っている要求を「答えている途中」にする。世代ちがい・無い・途中・種類ちがい・許可できない形は断る
    private func reserve(requestId: String, generation: Int, allow: Bool,
                         matches: (ConnectionRequest.Kind) -> Bool) throws -> Pending {
        try proc.queue.sync {
            guard proc.accepting, generation == self.generation, var entry = pending[requestId], !entry.responding else {
                throw ConnectionError.staleRequest
            }
            guard matches(entry.kind) else { throw ConnectionError.wrongAnswerKind }
            if allow, case .permission = entry.kind, !entry.allowable { throw ConnectionError.notAllowable }
            entry.responding = true
            pending[requestId] = entry
            continuation.yield(.status(.running))
            return entry
        }
    }

    /// 答えを書く。書き始める直前に、要求がまだ答え途中で残っているかを確かめる（取り消し・止めたあとは書かない）
    private func respond(requestId: String, _ response: [String: Any]) throws {
        try proc.write(["type": "control_response",
                        "response": ["subtype": "success", "request_id": requestId, "response": response]],
                       skipError: .staleRequest,
                       valid: { [unowned self] in pending[requestId]?.responding == true })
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
        continuation.yield(.ended(reason: reason))
        continuation.finish()
    }

    private func handle(line: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        switch json["type"] as? String {
        case "system":
            if json["subtype"] as? String == "init", let sessionId = json["session_id"] as? String {
                if let access {
                    let mode = json["permissionMode"] as? String
                    let expected: [String]
                    switch access {
                    case .ask: expected = ["manual", "default"]
                    case .delegated: expected = ["auto"]
                    case .full: expected = ["bypassPermissions"]
                    }
                    guard let mode, expected.contains(mode) else {
                        proc.fail("指定した承認方法の適用を確認できませんでした")
                        return
                    }
                }
                continuation.yield(.started(sessionId: sessionId, version: json["claude_code_version"] as? String,
                                            tools: json["tools"] as? [String] ?? []))
            }
        case "assistant":
            let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let date = Pairs.parseDate(json["timestamp"] as? String)
            // 届いた順に出す。道具（画面の末尾に出す。284番）の前後の文は、つなげずに別の発言にする（302番 必須2）。
            // 質問の道具は要求として出るので、道具としては出さない
            var text = ""
            func flush() {
                if !text.isEmpty { continuation.yield(.message(ConnectionMessage(role: .assistant, text: text, date: date))) }
                text = ""
            }
            for block in content {
                switch block["type"] as? String {
                case "text": text += block["text"] as? String ?? ""
                case "tool_use":
                    guard let name = block["name"] as? String, name != "AskUserQuestion" else { continue }
                    flush()
                    continuation.yield(.tool(.claude(name: name, input: block["input"] as? [String: Any] ?? [:])))
                default: break
                }
            }
            flush()
        case "control_request":
            handleRequest(json)
        case "control_cancel_request":
            if let id = json["request_id"] as? String, pending.removeValue(forKey: id) != nil {
                continuation.yield(.requestResolved(id: id, how: .cancelled))
            }
        case "rate_limit_event":
            let info = json["rate_limit_info"] as? [String: Any] ?? [:]
            // 5時間・7日の使用率は unifiedWindows に窓ごと 0〜1 で入っている（2026-12、Claude Code 2.1.339 で本物を確かめた）。
            // 画面は % なので 100 倍する。無いときは前の形（utilization を直接）を読む
            if let windows = info["unifiedWindows"] as? [String: Any], !windows.isEmpty {
                for name in windows.keys.sorted() {
                    guard let window = windows[name] as? [String: Any] else { continue }
                    continuation.yield(.usage(ConnectionUsage(window: name, status: window["status"] as? String,
                                                              utilization: (window["utilization"] as? Double).map { $0 * 100 },
                                                              contextPercent: nil)))
                }
            } else {
                continuation.yield(.usage(ConnectionUsage(window: info["rateLimitType"] as? String,
                                                          status: info["status"] as? String,
                                                          utilization: info["utilization"] as? Double,
                                                          contextPercent: nil)))
            }
        case "result":
            turnActive = false
            continuation.yield(.turnFinished(isError: json["is_error"] as? Bool ?? false))
            continuation.yield(.status(pending.isEmpty ? .idle : .waiting))
        default:
            break
        }
    }

    private func handleRequest(_ json: [String: Any]) {
        let request = json["request"] as? [String: Any] ?? [:]
        // 要求 ID・種類が無い・同じ ID が2回・知らない種類は、黙って捨てずに、つなぎの失敗にする
        guard let id = json["request_id"] as? String else { return proc.fail("要求 ID の無い要求が届いた") }
        guard !seenRequestIds.contains(id) else { return proc.fail("同じ要求 ID が2回届いた") }
        seenRequestIds.insert(id)
        guard request["subtype"] as? String == "can_use_tool" else { return proc.fail("知らない種類の要求が届いた") }
        guard let tool = request["tool_name"] as? String else { return proc.fail("道具の名前の無い要求が届いた") }
        let input = request["input"] as? [String: Any] ?? [:]

        let kind: ConnectionRequest.Kind
        let allowable: Bool
        if tool == "AskUserQuestion" {
            if let questions = Self.questions(input), !questions.isEmpty {
                kind = .question(questions)
            } else {
                kind = .unsupported("AskUserQuestion")
            }
            allowable = false
        } else if tool == "Skill" {
            // Skill は使う技能の名前（skill）を画面に出る command に、引数（args）を一言に入れる（#72。名前が見えないまま許可を押せないように）
            // 許可できるのは、中身が skill（空でない文字）と args（文字。無くてもよい）だけのとき。ほかは拒否だけ
            let skill = input["skill"] as? String
            kind = .permission(tool: tool, command: skill, cwd: nil, detail: input["args"] as? String)
            allowable = Set(input.keys).isSubset(of: Self.allowableSkillKeys)
                && input["skill"].map { FileValue.path.matches($0) } ?? false
                && input["args"].map { $0 is String } ?? true
        } else if tool.hasPrefix("mcp__") {
            // MCP の道具（mcp__サーバー__道具）は、渡す中身を項目ごとの1行にまとめて、画面に出る command に入れる。
            // 短い1行の値（ID・場所など）はそのまま、長い文・改行を含む文・入れ子は大きさだけを出す
            // （送る本文を画面に出さない。AGENTS.md 10。Write が中身を出さず文字数だけ出すのと同じ）。
            // 許可して返すのは届いた中身そのまま。JSON にできない中身・見た目を変える見えない文字（向きの指定など）を含む中身は拒否だけ
            let shown = Self.mcpInputSummary(input)
            kind = .permission(tool: tool, command: shown, cwd: nil, detail: shown == nil ? nil : Self.mcpDetail)
            allowable = shown != nil
        } else {
            // Read・Write・Edit は対象の場所（file_path）を、画面に出る command に入れる（288番・#45。場所が見えないまま許可を押せないように）
            let fileTool = Self.fileToolKeys[tool]
            let command = input[fileTool == nil ? "command" : "file_path"] as? String
            kind = .permission(tool: tool, command: command, cwd: nil,
                               detail: fileTool != nil ? Self.fileToolDetail(tool, input)
                                   : tool == "Bash" ? Self.bashDetail(input) : input["description"] as? String)
            // 試して確かめた形だけ許可できる。ほかは拒否だけ
            // - Bash で、中身が命令・説明と、画面に出せる項目（待つ上限・裏で動かす。#121）だけ。足した項目は決まった型
            // - Read・Write・Edit で、中身がその道具の決まった項目だけ、欠かせない項目がそろい、どの項目も決まった型（#45）
            //   画面に出した場所・一言と、許可して返す中身がずれないように、空の場所や型の合わない項目は拒否だけ
            if let fileTool {
                allowable = Set(input.keys).isSubset(of: fileTool.keys)
                    && fileTool.allSatisfy { key, spec in input[key].map { spec.type.matches($0) } ?? !spec.required }
            } else {
                allowable = command != nil && tool == "Bash" && Set(input.keys).isSubset(of: Self.allowableBashKeys)
                    && Self.bashExtraKeys.allSatisfy { key, type in input[key].map { type.matches($0) } ?? true }
            }
        }
        pending[id] = Pending(kind: kind, input: input, allowable: allowable)
        continuation.yield(.request(ConnectionRequest(id: id, generation: generation, kind: kind, allowable: allowable,
                                                      change: Self.fileToolChange(tool, input))))
        continuation.yield(.status(.waiting))
    }

    /// MCP の道具の確認で、画面に出す一言
    static let mcpDetail = "この中身をそのまま渡します（長い文・入れ子は大きさだけ出します）"
    /// MCP の道具の値で、そのまま画面に出す文の長さの上限（文字）。これより長い文は大きさだけ出す
    static let mcpShownLimit = 120

    /// MCP の道具に渡す中身を、画面に出す文にする。項目の名前の順に「名前: 値」を1行ずつ。中身が空なら「（中身なし）」。
    /// JSON にできないとき・名前か値のどこかに見えない書式の文字（Unicode の Cf。向きの指定・幅のない文字など）があるとき・
    /// 項目の名前に改行があるとき（画面の行を偽れる）は nil（拒否だけにする）
    static func mcpInputSummary(_ input: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(input), !input.keys.contains(where: { $0.contains(where: \.isNewline) }),
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              !String(decoding: data, as: UTF8.self).unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
        else { return nil }
        if input.isEmpty { return "（中身なし）" }
        return input.keys.sorted().map { "\($0): \(mcpValueSummary(input[$0]!))" }.joined(separator: "\n")
    }

    /// 値の見せ方。短い1行の文・数・真偽値・null はそのまま、ほかは大きさだけ
    static func mcpValueSummary(_ value: Any) -> String {
        switch value {
        case let text as String:
            if text.count <= mcpShownLimit, !text.contains(where: \.isNewline) { return text }
            return "（\(text.count) 文字の文）"
        case let n as NSNumber:
            return boolValue(n).map { $0 ? "true" : "false" } ?? n.stringValue
        case is NSNull:
            return "null"
        case let list as [Any]:
            return "（\(list.count) 個の一覧）"
        case let object as [String: Any]:
            return "（\(object.count) 項目のまとまり）"
        default:
            return "（形の分からない値）"
        }
    }

    /// ファイルの道具の項目の型（#45）
    enum FileValue {
        case path, text, int, bool, pages
        /// path・pages は空・空白だけを断る。text は空でもよい（空の中身で上書き・空の文字への置き換えは意味がある）
        func matches(_ value: Any) -> Bool {
            switch self {
            case .path, .pages: return (value as? String).map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            case .text: return value is String
            case .int: return ClaudeConnection.intValue(value) != nil
            case .bool: return ClaudeConnection.boolValue(value) != nil
            }
        }
    }

    /// 許可できるファイルの道具の項目（#45）。ここにない項目・欠かせない項目の欠け・型の合わない項目があれば拒否だけ
    static let fileToolKeys: [String: [String: (type: FileValue, required: Bool)]] = [
        "Read": ["file_path": (.path, true), "offset": (.int, false), "limit": (.int, false), "pages": (.pages, false)],
        "Write": ["file_path": (.path, true), "content": (.text, true)],
        "Edit": ["file_path": (.path, true), "old_string": (.text, true), "new_string": (.text, true), "replace_all": (.bool, false)],
    ]

    /// JSON の数を整数として読む。true・false（JSON の真偽値）や小数は整数にしない
    static func intValue(_ value: Any) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return value as? Int
    }

    /// JSON の真偽値だけを読む。1・0 などの数は真偽値にしない
    static func boolValue(_ value: Any) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// 画面に出す、何をするかの一言（#45）
    /// Write・Edit の書く中身（AI の判断に渡すだけ。画面には出さない）。ほかの道具は nil
    static func fileToolChange(_ tool: String, _ input: [String: Any]) -> String? {
        switch tool {
        case "Write":
            return input["content"] as? String
        case "Edit":
            guard let old = input["old_string"] as? String, let new = input["new_string"] as? String else { return nil }
            return "[置き換える前]\n" + old + "\n[置き換えた後]\n" + new
        default:
            return nil
        }
    }

    static func fileToolDetail(_ tool: String, _ input: [String: Any]) -> String? {
        switch tool {
        case "Write":
            guard let content = input["content"] as? String else { return nil }
            return "\(content.count) 文字を書きます（同じ名前のファイルがあれば上書きします）"
        case "Edit":
            guard let old = input["old_string"] as? String, let new = input["new_string"] as? String else { return nil }
            let all = input["replace_all"].flatMap(boolValue) == true ? "（すべての箇所）" : ""
            return "\(old.count) 文字を \(new.count) 文字に置き換えます\(all)"
        case "Read":
            var parts: [String] = []
            if let offset = input["offset"].flatMap(intValue) { parts.append("\(offset) 行目から") }
            if let limit = input["limit"].flatMap(intValue) { parts.append("\(limit) 行") }
            if let pages = input["pages"] as? String, FileValue.pages.matches(pages) { parts.append("\(pages) ページ") }
            return parts.isEmpty ? nil : parts.joined(separator: " ") + "を読みます"
        default:
            return nil
        }
    }

    /// Bash の画面に出す一言（#121）。説明のうしろに、待つ上限・裏で動かすことを足す。どれも無ければ nil
    static func bashDetail(_ input: [String: Any]) -> String? {
        var parts: [String] = []
        if let description = input["description"] as? String { parts.append(description) }
        if let timeout = input["timeout"].flatMap(intValue) { parts.append("（待つ上限: \(timeout) ミリ秒）") }
        if input["run_in_background"].flatMap(boolValue) == true { parts.append("（裏で動かします）") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func questions(_ input: [String: Any]) -> [InputRequest.Question]? {
        guard let raw = input["questions"] as? [[String: Any]] else { return nil }
        var result: [InputRequest.Question] = []
        for q in raw {
            guard let text = q["question"] as? String else { return nil }
            let options = (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
            result.append(InputRequest.Question(header: q["header"] as? String, text: text, options: options,
                                                multiSelect: q["multiSelect"] as? Bool ?? false, allowsOther: true))
        }
        return result
    }
}
