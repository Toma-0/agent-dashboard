import Foundation

/// watcher: 見張り専用のスクリプト（watch-*.sh や watchers/ の下のもの）が動いているペイン
public enum AgentKind: String, Sendable {
    case claude
    case codex
    case watcher
}

public enum AgentStatus: String, Sendable {
    /// 作業中
    case running
    /// 入力待ち（許可の確認・質問・お願いで止まっている）
    case waiting
    /// 待機中
    case idle
    /// 画面を読めなかった
    case unknown
}

/// 入力待ちの理由。送るときの扱いが違う
public enum WaitingReason: String, Sendable {
    /// 許可の確認や選択肢の画面が開いている（画面の下に「esc to cancel」）。送ると承認などとして扱われることがある
    case dialog
    /// 文章で質問・お願いをして止まっている。普通に返事を送ればよい
    case question
}

/// cmux のペイン1つ分（今の版の collector.Agent と同じ項目）
public struct Agent: Identifiable, Equatable, Sendable {
    public var id: String { surfaceRef }
    public let kind: AgentKind
    public let status: AgentStatus
    /// status が .waiting のときの理由。それ以外は nil
    public let waitingReason: WaitingReason?
    public let workspaceRef: String
    public let workspaceTitle: String
    /// ワークスペースの UUID（作業の一言・ペアの記号に使う）
    public let workspaceId: String?
    public let paneRef: String
    public let surfaceRef: String
    public let surfaceTitle: String
    public let tty: String
    /// 画面の末尾の行（空の行は除く）
    public let screenTail: [String]
    /// 使用率（%）。取れないときは nil。ctx は会話の記憶、fiveHour / sevenDay は利用上限
    public var ctx: Double?
    public var fiveHour: Double?
    public var sevenDay: Double?
    /// Claude の中で動いている見張り（画面下の「N monitor」）の数。watcher のときは使わない
    public var monitors: Int = 0
    /// 見張り専用のペインに見張られているとき、その見張りのワークスペース名
    public var watchedBy: String?
    /// やっている作業の一言（AI が書いたもの）。無いときは nil
    public var task: String?
    /// 作業の進み具合（AI が set-task.sh で書いたもの）。無いときは nil
    public var taskProgress: TaskProgress?
    /// 会話の記録のファイル。History.read に渡す。特定できないときは nil
    public var historyPath: String?
    /// 画面の末尾を、チャット・状態・入力・その他に分けたもの（ScreenSections.parse）
    public var sections: ScreenSections = .empty
    /// cmux のペインの UUID（notify.sh の記録の送り主・宛先と照らし合わせる）。取れないときは nil
    public var surfaceId: String? = nil
}

/// 作業の進み具合（済んだ数/全体）。set-task.sh が "<kind>_done"・"<kind>_total" に数で書く
public struct TaskProgress: Equatable, Sendable {
    public let done: Int
    public let total: Int

    /// 0 ≤ done ≤ total かつ total > 0 のときだけ作る
    public init?(done: Int, total: Int) {
        guard total > 0, done >= 0, done <= total else { return nil }
        self.done = done
        self.total = total
    }

    /// 作業の一言のファイル（{"claude": ..., "claude_done": 3, "claude_total": 7, ...}）から読む
    public static func read(_ dict: [String: Any]?, kind: AgentKind) -> TaskProgress? {
        read(dict, name: kind.rawValue)
    }

    /// 名前（種類 claude・codex、または直接のワークスペースの役 a・b）で読む
    public static func read(_ dict: [String: Any]?, name: String) -> TaskProgress? {
        guard let done = dict?["\(name)_done"] as? Int, let total = dict?["\(name)_total"] as? Int else { return nil }
        return TaskProgress(done: done, total: total)
    }

    /// 作業の一言だけを取り出す（空は除く）
    public static func tasks(_ dict: [String: Any]?) -> [String: String] {
        (dict ?? [:]).compactMapValues { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
    }
}

public enum Collector {
    // 状態の推測に使う画面の文字（今の版の collector.py と同じ。実画面で確かめたもの）
    static let waitingFooter = "esc to cancel"
    static let waitingFooterLines = 4
    static let runningMarkers = ["esc to interrupt"]
    static let statusLines = 12
    static let promptMarks = ["❯", "›"]
    static let skipMarks = ["─", "✻", "✽", "✶", "✳", "✢", "·", "*"]
    static let questionEnds = ["？", "?"]
    static let requestEnds = ["ほしいのです。", "ほしいです。", "ください。", "お願いします。"]
    static let watcherCommand = try! NSRegularExpression(pattern: #"(^|/)watch[\w-]*\.(sh|py)\b|/watchers/"#)
    static let monitorCount = try! NSRegularExpression(pattern: #"\b(\d+) monitors?\b"#)
    static let surfaceUUID = try! NSRegularExpression(
        pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#)

    /// Claude の使用率: ~/.claude/statusline.py が CMUX_SURFACE_ID ごとに書き出す
    static let claudeUsageDir = home(".claude/cmux/usage")
    /// やっている作業の一言: set-task.sh がワークスペースごとに書く
    public static let taskDir = home(".claude/cmux/task")
    static let codexSessionsDir = home(".codex/sessions")

    /// cmux のペインを集める。数百ミリ秒〜数秒かかるので、画面の外の処理で呼ぶこと。
    /// onlyWorkspace を渡すと、その組（ワークスペースの UUID、無いときは ref）のペインだけを読む（送る直前の確かめ用）。
    /// そのときは、ほかのワークスペースの見張りを読まないので、watchedBy は入らない。
    public static func collect(tailLines: Int = 12, onlyWorkspace: String? = nil) throws -> [Agent] {
        let treeText = try Cmux.run(["tree", "--all", "--json", "--id-format", "both"])
        guard let tree = (try? JSONSerialization.jsonObject(with: Data(treeText.utf8))) as? [String: Any] else {
            return []
        }
        var codexLimits: [String: Double]?
        var agents: [Agent] = []
        var surfaceIds: [String: String] = [:]  // ペインの UUID（大文字）→ ワークスペースの ref
        var watcherTargets: [(String, Set<String>)] = []
        for window in tree["windows"] as? [[String: Any]] ?? [] {
            for ws in window["workspaces"] as? [[String: Any]] ?? [] {
                guard let wsRef = ws["ref"] as? String else { continue }
                let wsTitle = ws["title"] as? String ?? ""
                let wsId = ws["id"] as? String
                if let onlyWorkspace, (wsId ?? wsRef) != onlyWorkspace { continue }
                let taskDict = readTaskDict(workspaceId: wsId)
                let tasks = TaskProgress.tasks(taskDict)
                for pane in ws["panes"] as? [[String: Any]] ?? [] {
                    guard let paneRef = pane["ref"] as? String else { continue }
                    for surface in pane["surfaces"] as? [[String: Any]] ?? [] {
                        guard surface["type"] as? String == "terminal", let tty = surface["tty"] as? String,
                              !tty.isEmpty, let surfaceRef = surface["ref"] as? String,
                              let kind = detectKind(tty: tty) else { continue }
                        let raw = readScreen(surfaceRef: surfaceRef, lines: tailLines)
                        let tail = raw.map { tailLinesOf($0, lines: tailLines) }
                        if let sid = surface["id"] as? String { surfaceIds[sid.uppercased()] = wsRef }
                        let (status, reason) = kind == .watcher ? (AgentStatus.running, nil) : detectStatus(tail)
                        var agent = Agent(
                            kind: kind,
                            status: status, waitingReason: reason,
                            workspaceRef: wsRef, workspaceTitle: wsTitle, workspaceId: wsId,
                            paneRef: paneRef, surfaceRef: surfaceRef,
                            surfaceTitle: surface["title"] as? String ?? "", tty: tty, screenTail: tail ?? [])
                        if let raw { agent.sections = ScreenSections.parse(kind: kind, rawLines: raw) }
                        agent.surfaceId = surface["id"] as? String
                        switch kind {
                        case .watcher:
                            // 見張りは動き続けるもの。画面の文字からは状態を推測しない
                            watcherTargets.append((wsTitle.isEmpty ? wsRef : wsTitle, watcherTargetIds(tty: tty)))
                        case .claude:
                            let usage = readClaudeUsage(surfaceId: surface["id"] as? String)
                            agent.ctx = usage.ctx
                            agent.fiveHour = usage.fiveHour
                            agent.sevenDay = usage.sevenDay
                            agent.historyPath = usage.historyPath
                            agent.monitors = countMonitors(tail)
                            agent.task = tasks["claude"]
                            agent.taskProgress = TaskProgress.read(taskDict, kind: .claude)
                        case .codex:
                            if codexLimits == nil { codexLimits = codexAccountLimits() }
                            let path = codexRollout(tty: tty)
                            agent.ctx = path.flatMap(lastTokenCount).flatMap(codexContextPercent)
                            agent.fiveHour = codexLimits?["five_hour"]
                            agent.sevenDay = codexLimits?["seven_day"]
                            agent.historyPath = path
                            agent.task = tasks["codex"]
                            agent.taskProgress = TaskProgress.read(taskDict, kind: .codex)
                        }
                        agents.append(agent)
                    }
                }
            }
        }
        // 見張りに見張られているワークスペースの Claude / Codex に、見張りのワークスペース名を付ける
        var watched: [String: String] = [:]
        for (title, ids) in watcherTargets {
            for sid in ids { if let ws = surfaceIds[sid], watched[ws] == nil { watched[ws] = title } }
        }
        return agents.map { agent in
            var agent = agent
            if agent.kind != .watcher { agent.watchedBy = watched[agent.workspaceRef] }
            return agent
        }
    }

    // MARK: - 種類と状態

    /// tty 上で動いているプロセスから claude / codex / 見張りを見分ける
    static func detectKind(tty: String) -> AgentKind? {
        guard let names = try? runProcess("/bin/ps", ["-t", tty, "-o", "comm="]) else { return nil }
        for line in names.split(separator: "\n") {
            let name = URL(fileURLWithPath: line.trimmingCharacters(in: .whitespaces)).lastPathComponent
            if name == "claude" { return .claude }
            if name == "codex" { return .codex }
        }
        guard let commands = try? runProcess("/bin/ps", ["-t", tty, "-o", "command="]) else { return nil }
        return commands.split(separator: "\n").contains { matches(watcherCommand, String($0)) } ? .watcher : nil
    }

    static func watcherTargetIds(tty: String) -> Set<String> {
        guard let commands = try? runProcess("/bin/ps", ["-t", tty, "-o", "command="]) else { return [] }
        var ids = Set<String>()
        for line in commands.split(separator: "\n").map(String.init) where matches(watcherCommand, line) {
            let range = NSRange(line.startIndex..., in: line)
            for m in surfaceUUID.matches(in: line, range: range) {
                if let r = Range(m.range, in: line) { ids.insert(line[r].uppercased()) }
            }
        }
        return ids
    }

    public static func readTail(surfaceRef: String, lines: Int) -> [String]? {
        readScreen(surfaceRef: surfaceRef, lines: lines).map { tailLinesOf($0, lines: lines) }
    }

    /// 画面の末尾を、空の行も残したまま読む（行末の空白だけ除く）。ScreenSections.parse に渡す
    public static func readScreen(surfaceRef: String, lines: Int) -> [String]? {
        guard let out = try? Cmux.run(["read-screen", "--surface", surfaceRef, "--lines", String(lines * 2)]) else {
            return nil
        }
        return out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }
    }

    static func tailLinesOf(_ raw: [String], lines: Int) -> [String] {
        Array(raw.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(lines))
    }

    static func detectStatus(_ tail: [String]?) -> (AgentStatus, WaitingReason?) {
        guard let tail else { return (.unknown, nil) }
        let footer = tail.suffix(waitingFooterLines).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        if footer.contains(waitingFooter) { return (.waiting, .dialog) }
        let recent = Array(tail.suffix(statusLines))
        let text = recent.joined(separator: "\n")
        if runningMarkers.contains(where: text.contains) { return (.running, nil) }
        if endsWithQuestionOrRequest(recent) { return (.waiting, .question) }
        return (.idle, nil)
    }

    /// 入力欄のすぐ上にある最後の文章が、質問（？ / ?）かお願いで終わっているか
    static func endsWithQuestionOrRequest(_ lines: [String]) -> Bool {
        guard let prompt = lines.lastIndex(where: { line in
            let s = line.drop { $0 == " " || $0 == "\t" }
            return promptMarks.contains { s.hasPrefix($0) }
        }) else { return false }
        // 折り返しで文末が2行にまたがることがあるので、最後の2行をつなげて見る
        var last: [String] = []
        for line in lines[..<prompt].reversed() {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            if skipMarks.contains(where: stripped.hasPrefix) {
                if !last.isEmpty { break }
                continue
            }
            last.insert(stripped, at: 0)
            if last.count == 2 { break }
        }
        let text = last.joined()
        return questionEnds.contains(where: text.hasSuffix) || requestEnds.contains(where: text.hasSuffix)
    }

    static func countMonitors(_ tail: [String]?) -> Int {
        for line in (tail ?? []).suffix(3).reversed() {
            let range = NSRange(line.startIndex..., in: line)
            if let m = monitorCount.firstMatch(in: line, range: range), let r = Range(m.range(at: 1), in: line) {
                return Int(line[r]) ?? 0
            }
        }
        return 0
    }

    // MARK: - 使用率と作業の一言

    static func readClaudeUsage(surfaceId: String?) -> (ctx: Double?, fiveHour: Double?, sevenDay: Double?, historyPath: String?) {
        guard let surfaceId, let dict = readJSON(claudeUsageDir.appendingPathComponent("\(surfaceId).json")) else {
            return (nil, nil, nil, nil)
        }
        let path = (dict["transcript_path"] as? String).flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        return (number(dict["ctx"]), number(dict["five_hour"]), number(dict["seven_day"]), path)
    }

    static func readTaskDict(workspaceId: String?) -> [String: Any]? {
        guard let workspaceId else { return nil }
        return readJSON(taskDir.appendingPathComponent("\(workspaceId).json"))
    }

    // MARK: - Codex の記録

    static func codexRollout(tty: String) -> String? {
        guard let out = try? runProcess("/bin/ps", ["-t", tty, "-o", "pid=,comm="]) else { return nil }
        var paths = Set<String>()
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, URL(fileURLWithPath: String(parts.last!)).lastPathComponent == "codex" else { continue }
            guard let files = try? runProcess("/usr/sbin/lsof", ["-a", "-p", String(parts[0]), "-Fn"]) else { continue }
            for f in files.split(separator: "\n") where f.hasPrefix("n") && f.hasSuffix(".jsonl") && f.contains("/.codex/sessions/") {
                paths.insert(String(f.dropFirst()))
            }
        }
        return paths.count == 1 ? paths.first : nil
    }

    static func lastTokenCount(_ path: String) -> [String: Any]? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > 256 * 1024 ? size - 256 * 1024 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
        where line.contains("\"token_count\"") {
            guard let dict = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let payload = dict["payload"] as? [String: Any], payload["type"] as? String == "token_count"
            else { continue }
            return payload
        }
        return nil
    }

    /// Codex 自身の表示と同じ算式かは未確認。近い値として出す
    static func codexContextPercent(_ payload: [String: Any]) -> Double? {
        guard let info = payload["info"] as? [String: Any], let window = number(info["model_context_window"]), window > 0,
              let used = number((info["last_token_usage"] as? [String: Any])?["total_tokens"]) else { return nil }
        return used * 100 / window
    }

    /// アカウント全体の利用上限: いちばん新しい会話の記録の、最後の token_count から読む
    static func codexAccountLimits() -> [String: Double] {
        guard let enumerator = FileManager.default.enumerator(
            at: codexSessionsDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [:] }
        var newest: (URL, Date)?
        for case let url as URL in enumerator where url.lastPathComponent.hasPrefix("rollout-") && url.pathExtension == "jsonl" {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if newest == nil || date > newest!.1 { newest = (url, date) }
        }
        guard let url = newest?.0, let limits = lastTokenCount(url.path)?["rate_limits"] as? [String: Any] else { return [:] }
        var result: [String: Double] = [:]
        for key in ["primary", "secondary"] {
            guard let item = limits[key] as? [String: Any], let minutes = number(item["window_minutes"]) else { continue }
            let name = minutes == 300 ? "five_hour" : minutes == 10080 ? "seven_day" : nil
            if let name, let used = number(item["used_percent"]) { result[name] = used }
        }
        return result
    }

    // MARK: - 小さな道具

    static func home(_ path: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(path)
    }

    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
