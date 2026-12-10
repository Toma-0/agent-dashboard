import CryptoKit
import Foundation

/// 同じワークスペースにいる Claude と Codex の組。
/// id はワークスペースの UUID（無いときは ref）。名前が同じワークスペースでも別の組になる。
public struct Pair: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// 組のエージェント（見張りは入れない）。ふつうは Claude と Codex が1人ずつ
    public let members: [Agent]
    /// 見張り専用のペインに見張られているとき、その見張りのワークスペース名
    public var watchedBy: String? { members.compactMap(\.watchedBy).first }

    /// その種類のエージェント。いないとき・同じ種類が2人以上いるときは nil
    public func agent(_ kind: AgentKind) -> Agent? {
        let found = members.filter { $0.kind == kind }
        return found.count == 1 ? found[0] : nil
    }

    /// 同じ種類が2人以上いて、どちらに送るか決められないとき true
    public func isAmbiguous(_ kind: AgentKind) -> Bool {
        members.filter { $0.kind == kind }.count > 1
    }
}

/// 組の会話の1つ
public struct PairMessage: Equatable, Sendable {
    public enum Participant: Equatable, Sendable {
        case user
        case agent(AgentKind)
        /// 記録からは誰か分からない（人が打った文と、相方からの知らせが同じ形で残るため）
        case unknown
    }

    /// どのエージェントの記録から読んだか
    public let source: AgentKind
    public let from: Participant
    public let to: Participant
    public let text: String
    public let date: Date?
    /// 画像（195番。直接の組だけ。cmux の履歴は空）
    public var images: [PairImage] = []
    /// AI が deliver.sh で渡した成果物のファイル（役の作り替えの段階4の2。直接の組だけ）
    public var files: [PairFile] = []
    /// 直接の組の役の名前 a・b（#27。同じ種類が2人いても見分けるため）。cmux の履歴と、送り主が分からないときは nil
    public var fromRole: String? = nil
    public var toRole: String? = nil

    /// この人（宛先）にかかわる会話か。役の名前があれば役で、無ければ種類で見る（#27）
    public func involves(_ target: TargetKey) -> Bool {
        if let role = target.role, fromRole != nil || toRole != nil { return fromRole == role || toRole == role }
        return source == target.agent || from == .agent(target.agent) || to == .agent(target.agent)
    }
}

/// 会話の中の画像
public struct PairImage: Equatable, Sendable {
    public let path: String
    /// 生成のときの指示文など。無ければ nil
    public let caption: String?

    public init(path: String, caption: String?) {
        self.path = path
        self.caption = caption
    }
}

/// AI が deliver.sh で渡した成果物のファイル（ワークスペースのフォルダの中にあると確かめたもの）
public struct PairFile: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        /// HTML のモック（アプリの中で、JavaScript なし・外への読み込みなしで見せる）
        case html
        /// SwiftUI のコード（一覧に出し、Finder や Xcode で開く）
        case swift
    }

    /// 確かめたときの場所（リンクをたどった先）
    public let path: String
    public let kind: Kind
    /// AI が添えたひとこと。無ければ nil
    public let note: String?

    public init(path: String, kind: Kind, note: String?) {
        self.path = path
        self.kind = kind
        self.note = note
    }
}

/// 答えを待っている質問
public struct InputRequest: Identifiable, Equatable, Sendable {
    public struct Question: Equatable, Sendable {
        public let header: String?
        public let text: String
        /// 選択肢。空のときは文章で答える質問
        public let options: [String]
        public let multiSelect: Bool
    }

    public enum Origin: Equatable, Sendable {
        /// Claude の記録にある、選択肢の質問（AskUserQuestion）
        case claudeRecord
        /// 画面から読んだ、選択肢の画面
        case screenDialog
        /// 最後の発言が質問やお願いで終わっている（推測）
        case textQuestion
    }

    /// 質問の ID。記録の質問は記録の ID、それ以外は質問の文から作る（同じ文なら同じ ID）
    public let id: String
    public let pairId: String
    public let agent: AgentKind
    public let origin: Origin
    public let questions: [Question]
    public let date: Date?
    /// 質問している端末（Agent.id と同じ surfaceRef）。同じ種類が複数いるとき、どの端末の質問かを見分ける
    public var surfaceRef: String? = nil

    /// 選んで答える質問か（そうでなければ文章で答える）
    public var isChoice: Bool { questions.contains { !$0.options.isEmpty } }
}

public enum Pairs {
    /// エージェントを組にまとめる。並びは最初に出てきた順（cmux の並び）
    public static func group(_ agents: [Agent]) -> [Pair] {
        var order: [String] = []
        var names: [String: String] = [:]
        var members: [String: [Agent]] = [:]
        for agent in agents where agent.kind != .watcher {
            let id = agent.workspaceId ?? agent.workspaceRef
            if members[id] == nil {
                order.append(id)
                names[id] = agent.workspaceTitle
            }
            members[id, default: []].append(agent)
        }
        return order.map { Pair(id: $0, name: names[$0] ?? "", members: members[$0] ?? []) }
    }

    // MARK: - 会話

    /// 組の2人の記録を、時刻の順に並べる。本文はログに書かないこと。
    /// 片方の記録だけが途中から読まれているときは、その読み始めより前を落とす（片方の発言だけが並ぶのを防ぐ）。
    public static func messages(for pair: Pair, maxBytes: Int = 512 * 1024) -> [PairMessage] {
        var sides: [[PairMessage]] = []
        var cutoff: Date?
        var notices = NotifyLog(pairId: pair.id)
        for agent in pair.members {
            guard let path = agent.historyPath else { continue }
            let (items, more) = History.read(kind: agent.kind, path: path, maxBytes: maxBytes)
            var side: [PairMessage] = []
            var last: Date?
            for item in items {
                let date = parseDate(item.timestamp) ?? last  // 時刻が無いものは、ひとつ前の発言の時刻に置く
                last = date
                if item.role == .assistant {
                    side.append(PairMessage(source: agent.kind, from: .agent(agent.kind), to: .user, text: item.text, date: date))
                } else {
                    let sender = notices.sender(of: item.text, at: date, to: agent, in: pair)
                    side.append(PairMessage(source: agent.kind, from: sender.map { .agent($0) } ?? .unknown,
                                            to: .agent(agent.kind), text: item.text, date: date))
                }
            }
            if more, let oldest = side.compactMap(\.date).min() {
                cutoff = max(cutoff ?? oldest, oldest)
            }
            sides.append(side)
        }
        var merged: [(message: PairMessage, side: Int, index: Int)] = []
        for (sideIndex, side) in sides.enumerated() {
            for (index, message) in side.enumerated() {
                if let cutoff, let date = message.date, date < cutoff { continue }
                merged.append((message, sideIndex, index))
            }
        }
        merged.sort { a, b in
            let da = a.message.date ?? .distantPast
            let db = b.message.date ?? .distantPast
            if da != db { return da < db }
            return (a.side, a.index) < (b.side, b.index)
        }
        return merged.map(\.message)
    }

    /// notify.sh の記録（~/.claude/cmux/instances/<ワークスペース>/messages/notify.jsonl）。
    /// 1行は「時刻・送ったペイン・受け取ったペイン・本文の SHA-256」。本文は入っていない。
    struct NotifyLog {
        struct Entry {
            let date: Date
            let from: String
            let to: String
            let sha256: String
        }

        /// 記録してから、受け取った側の記録に残るまでの許す幅（作業中だと、終わるまで入力が待たされるため長めにとる）
        static let window: TimeInterval = 60 * 60
        /// 時計のずれ（記録は秒まで）
        static let skew: TimeInterval = 5

        var entries: [Entry]
        var used = Set<Int>()

        init(pairId: String) {
            let safe = String(pairId.unicodeScalars.map { scalar -> Character in
                CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-").contains(scalar)
                    ? Character(scalar) : "_"
            })
            let url = Collector.home(".claude/cmux/instances/\(safe)/messages/notify.jsonl")
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            entries = text.split(separator: "\n").compactMap { line in
                guard let dict = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let date = Pairs.parseDate(dict["ts"] as? String),
                      let to = dict["to_surface"] as? String, let sha = dict["sha256"] as? String else { return nil }
                return Entry(date: date, from: (dict["from_surface"] as? String ?? "").uppercased(),
                             to: to.uppercased(), sha256: sha)
            }
        }

        /// 受け取った側の「ユーザー側の発言」が、組の相方から notify.sh で送られたものなら、その種類を返す。
        /// 記録の1行は1つの発言にだけ使う（同じ文を人が貼り直したときに、両方を相方からにしない）。
        mutating func sender(of text: String, at date: Date?, to agent: Agent, in pair: Pair) -> AgentKind? {
            guard let date, let surface = agent.surfaceId?.uppercased(), !entries.isEmpty else { return nil }
            let sha = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            guard let index = entries.indices.first(where: { i in
                let entry = entries[i]
                return !used.contains(i) && entry.to == surface && entry.sha256 == sha
                    && entry.date <= date.addingTimeInterval(Self.skew)
                    && date.timeIntervalSince(entry.date) <= Self.window
            }) else { return nil }
            used.insert(index)
            let from = entries[index].from
            return pair.members.first { $0.surfaceId?.uppercased() == from }?.kind
        }
    }

    static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    // MARK: - 答えを待っている質問

    /// 組の中で、入力待ちのエージェントの質問を集める
    public static func requests(for pair: Pair) -> [InputRequest] {
        pair.members.compactMap { agent in
            guard agent.status == .waiting else { return nil }
            return request(pairId: pair.id, agent: agent)
        }
    }

    static func request(pairId: String, agent: Agent) -> InputRequest? {
        if agent.kind == .claude, let path = agent.historyPath, let pending = pendingClaudeQuestion(path: path) {
            return InputRequest(id: "claude-record:" + pending.id, pairId: pairId, agent: agent.kind,
                                origin: .claudeRecord, questions: pending.questions, date: pending.date,
                                surfaceRef: agent.surfaceRef)
        }
        if agent.sections.isDialog {
            let question = screenDialogQuestion(agent.sections.input)
            return InputRequest(id: screenId(agent.kind, question), pairId: pairId, agent: agent.kind,
                                origin: .screenDialog, questions: [question], date: nil, surfaceRef: agent.surfaceRef)
        }
        if agent.waitingReason == .question {
            let lastAssistant = agent.historyPath.flatMap { path in
                History.read(kind: agent.kind, path: path, maxBytes: 128 * 1024).items.last { $0.role == .assistant }
            }
            let text = lastAssistant?.text ?? agent.sections.chat.joined(separator: "\n")
            let question = InputRequest.Question(header: nil, text: text, options: [], multiSelect: false)
            return InputRequest(id: screenId(agent.kind, question), pairId: pairId, agent: agent.kind,
                                origin: .textQuestion, questions: [question], date: parseDate(lastAssistant?.timestamp),
                                surfaceRef: agent.surfaceRef)
        }
        return nil
    }

    /// Claude の記録の末尾で、答え（tool_result）がまだ無い AskUserQuestion。
    /// 確かめたこと: Esc などで閉じたときも、答えの行は残る（中身が空の形で）。
    static func pendingClaudeQuestion(path: String, maxBytes: Int = 256 * 1024)
        -> (id: String, questions: [InputRequest.Question], date: Date?)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        var asked: [(id: String, questions: [InputRequest.Question], date: Date?)] = []
        var answered = Set<String>()
        for line in lines {
            guard let dict = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let blocks = (dict["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in blocks {
                if block["type"] as? String == "tool_use", block["name"] as? String == "AskUserQuestion",
                   let id = block["id"] as? String {
                    let input = block["input"] as? [String: Any]
                    let questions = (input?["questions"] as? [[String: Any]] ?? []).map { q in
                        InputRequest.Question(
                            header: q["header"] as? String,
                            text: q["question"] as? String ?? "",
                            options: (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String },
                            multiSelect: q["multiSelect"] as? Bool ?? false)
                    }
                    asked.append((id, questions, parseDate(dict["timestamp"] as? String)))
                }
                if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String {
                    answered.insert(id)
                }
            }
        }
        return asked.last { !answered.contains($0.id) }
    }

    /// 選択肢の画面: 選択肢の行より上を質問の文、選択肢の行を選択肢にする
    static func screenDialogQuestion(_ input: [String]) -> InputRequest.Question {
        var text: [String] = []
        var options: [String] = []
        for line in input {
            if let range = line.range(of: #"^\s*[❯›]?\s*\d+\.\s*"#, options: .regularExpression) {
                options.append(String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces))
            } else if options.isEmpty {
                text.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        return InputRequest.Question(header: nil, text: text.joined(separator: "\n"), options: options, multiSelect: false)
    }

    /// 記録に ID が無い質問の ID。同じ種類・同じ文・同じ選択肢なら同じ ID になる
    static func screenId(_ kind: AgentKind, _ question: InputRequest.Question) -> String {
        let source = ([question.text] + question.options).joined(separator: "\n")
        let digest = SHA256.hash(data: Data(source.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(kind.rawValue)-screen:" + digest
    }
}

// MARK: - 送る（境目）

/// 組の ID・エージェントの種類・質問の ID で送る。
/// 送る直前に、その組のペインだけを集め直して、宛先と質問が今もそのままかを確かめる。今は cmux で送り、あとでここだけを差し替える。
/// 時間がかかるので、画面の外の処理から呼ぶこと。
public enum PairActions {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case pairNotFound
        case agentNotFound
        case agentAmbiguous
        case requestNoLongerPending
        case requestNeedsChoice
        case requestNotAnswerableHere
        case answerShapeMismatch
        case questionStillOpen

        public var description: String {
            switch self {
            case .requestNotAnswerableHere: return "この質問は、選んだ答えを文で送る形では答えられません"
            case .answerShapeMismatch: return "答えの数が質問の数と合いません"
            case .questionStillOpen: return "質問の画面が閉じなかったので、答えを送りませんでした"
            case .pairNotFound: return "ワークスペースが見つかりません"
            case .agentNotFound: return "宛先のエージェントが見つかりません"
            case .agentAmbiguous: return "同じ種類のエージェントが2人以上いて、宛先を決められません"
            case .requestNoLongerPending: return "その質問はもう答えを待っていません"
            case .requestNeedsChoice: return "その質問は選択肢で答えるものです"
            }
        }
    }

    /// 文章を送る。replyTo を渡したときは、その質問が今も待っていて、文章で答えるものであることを確かめる。
    /// 強制送信（force）は使わない（文章の質問は、ふつうの送信で答える）。
    /// pane（端末の surfaceRef）を渡したときは、その端末だけに送る（同じ種類が複数いても送れる）。nil なら種類で1人に決める
    public static func send(text: String, pairId: String, agent kind: AgentKind, replyTo requestId: String?,
                            pane: String? = nil) throws {
        let (agent, request) = try resolve(pairId: pairId, kind: kind, requestId: requestId, pane: pane)
        if let request, request.isChoice { throw Failure.requestNeedsChoice }
        try Actions.sendMessage(to: agent, text: text, force: false)
    }

    /// キーを送る（選択肢の画面の操作など）。選択肢の画面が開いているときだけ force を使う（今の決まりと同じ）。
    public static func sendKey(_ key: String, pairId: String, agent kind: AgentKind, replyTo requestId: String?,
                               pane: String? = nil) throws {
        let (agent, _) = try resolve(pairId: pairId, kind: kind, requestId: requestId, pane: pane)
        try Actions.sendKey(to: agent, key: key, force: agent.sections.isDialog)
    }

    /// Claude の記録の選択肢の質問（AskUserQuestion）に答える。
    /// 画面の中でカーソルを動かさず、Esc で質問を閉じてから、選んだ答えを文にしてふつうに送る。
    /// answers は質問ごとの答え（選んだ選択肢の名前、または自分で書いた文。複数選べる質問は複数）。
    /// Esc のあとに質問が閉じたことを確かめられないときは、文を送らずに止める。
    public static func answer(_ answers: [[String]], pairId: String, agent kind: AgentKind, replyTo requestId: String,
                              pane: String? = nil) throws {
        let (agent, found) = try resolve(pairId: pairId, kind: kind, requestId: requestId, pane: pane)
        guard let request = found, request.origin == .claudeRecord else { throw Failure.requestNotAnswerableHere }
        let cleaned = answers.map { $0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
        guard cleaned.count == request.questions.count, !cleaned.contains(where: \.isEmpty) else {
            throw Failure.answerShapeMismatch
        }
        try Actions.sendKey(to: agent, key: "escape", force: true)
        Thread.sleep(forTimeInterval: 1.0)
        // Esc のあとの読み直しも、答えた端末に固める（同じ種類の別の端末に送らない）
        guard let pair = Pairs.group(try Collector.collect(onlyWorkspace: pairId)).first(where: { $0.id == pairId }),
              let after = try? member(pair, kind, pane: pane), sameTerminal(agent, after), !after.sections.isDialog,
              Pairs.pendingClaudeQuestion(path: after.historyPath ?? "")?.id != requestId.replacingOccurrences(of: "claude-record:", with: "")
        else {
            throw Failure.questionStillOpen
        }
        try Actions.sendMessage(to: after, text: answerText(request, cleaned), force: false)
    }

    /// 答えの文。例:
    /// 質問への答え
    /// 見た目: 今のアプリのまま
    /// 147番: 頼んで
    static func answerText(_ request: InputRequest, _ answers: [[String]]) -> String {
        let lines = zip(request.questions, answers).map { question, answer in
            let title = question.header.flatMap { $0.isEmpty ? nil : $0 } ?? question.text
            return "\(title): \(answer.joined(separator: "、"))"
        }
        return (["質問への答え"] + lines).joined(separator: "\n")
    }

    /// 返信先の質問を読む回数と、その間（質問が一瞬見えなくなることがあるため。257番）
    static let requestReads = 3
    static let requestReadPause: TimeInterval = 0.5
    /// 選択肢の画面の ID が合わないときに、そのペインだけ読み直す行数。
    /// 窓の質問は画面の見本の行数（12以上）で読まれ、確認の画面が長いと、見出しが入るか切れるかで ID が変わる（257番）。
    /// 見出しは選択肢の40行上まで探す（ScreenSections.parseCodex）ので、それが入る広さにする
    static let wideReadLines = 48

    static func resolve(pairId: String, kind: AgentKind, requestId: String?, pane: String? = nil) throws -> (Agent, InputRequest?) {
        try resolve(pairId: pairId, kind: kind, requestId: requestId, pane: pane,
                    collect: { try Collector.collect(onlyWorkspace: pairId) },
                    readScreen: { Collector.readScreen(surfaceRef: $0, lines: $1) },
                    pause: { Thread.sleep(forTimeInterval: requestReadPause) })
    }

    /// 集め直し・画面の読み・待ちを差し替えられる形（試しで本物の cmux を使わないため）。
    /// 返信先の質問が見えないときだけ、間をあけて読み直す。どの回でも同じ ID が見えなければ断る。
    /// 別の ID の質問が見えたら、読み直さずにすぐ断る（別の質問に答えないため）。
    static func resolve(pairId: String, kind: AgentKind, requestId: String?, pane: String? = nil,
                        collect: () throws -> [Agent], readScreen: (String, Int) -> [String]?,
                        pause: () -> Void) throws -> (Agent, InputRequest?) {
        var pinned: Agent?
        for attempt in 0..<requestReads {
            if attempt > 0 { pause() }
            guard let pair = Pairs.group(try collect()).first(where: { $0.id == pairId }) else {
                throw Failure.pairNotFound
            }
            let agent = try member(pair, kind, pane: pane)
            // 読み直しのあいだは、1回目に見つけた端末に固める。別の端末に入れ替わっていたら答えない（258番 Codex 指摘1）
            if let pinned, !sameTerminal(pinned, agent) { throw Failure.agentNotFound }
            pinned = pinned ?? agent
            guard let requestId else { return (agent, nil) }
            let request = waitingRequest(pairId: pair.id, agent: agent)
            // 消えたあと（2回目から）に見えた選択肢の画面は、12行の読みだけでは通さず、広い読みで同じ ID のときだけ通す。
            // 12行の読みは長い画面で見出しが切れ、選択肢だけの ID になって、別のコマンドの確認と見分けられないため（258番 Codex 指摘）
            if let request, request.id == requestId, attempt == 0 || !agent.sections.isDialog { return (agent, request) }
            if agent.sections.isDialog {
                // 選択肢の画面: 12行の読みは長い画面で見出しが切れて ID が変わるので、別の質問かどうかは広い読みで決める。
                // 広く読めない・質問が見えないときは、見えないものとして読み直す
                guard let raw = readScreen(agent.surfaceRef, wideReadLines),
                      let wide = waitingRequest(pairId: pair.id, agent: widened(agent, raw: raw)) else { continue }
                // 消えたあとは、選択肢だけの ID（見出しが広い読みでも入らない長い画面）は裏付けにならないので通さない（258番 Codex 再確認）
                if wide.id == requestId, attempt == 0 || !optionsOnly(wide) { return (agent, wide) }
                throw Failure.requestNoLongerPending
            }
            if request != nil { throw Failure.requestNoLongerPending }
        }
        throw Failure.requestNoLongerPending
    }

    /// 相手の端末を決める。pane があれば、その surfaceRef で種類も同じ端末（無ければ agentNotFound）。
    /// 無ければ種類で1人に決める（同じ種類が2人以上なら agentAmbiguous）
    static func member(_ pair: Pair, _ kind: AgentKind, pane: String?) throws -> Agent {
        if let pane {
            guard let found = pair.members.first(where: { $0.kind == kind && $0.surfaceRef == pane }) else {
                throw Failure.agentNotFound
            }
            return found
        }
        if pair.isAmbiguous(kind) { throw Failure.agentAmbiguous }
        guard let agent = pair.agent(kind) else { throw Failure.agentNotFound }
        return agent
    }

    /// 画面の確認の質問で、質問の文が空白だけ（選択肢だけから ID が作られた）か
    static func optionsOnly(_ request: InputRequest) -> Bool {
        request.origin == .screenDialog
            && request.questions.allSatisfy { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 同じ端末か（surfaceRef・pane・tty・端末の UUID がすべて同じ）
    static func sameTerminal(_ a: Agent, _ b: Agent) -> Bool {
        a.surfaceRef == b.surfaceRef && a.paneRef == b.paneRef && a.tty == b.tty && a.surfaceId == b.surfaceId
    }

    static func waitingRequest(pairId: String, agent: Agent) -> InputRequest? {
        agent.status == .waiting ? Pairs.request(pairId: pairId, agent: agent) : nil
    }

    /// 広く読んだ画面で作り直した、比べるためだけの写し（送り先には使わない）
    static func widened(_ agent: Agent, raw: [String]) -> Agent {
        let tail = Collector.tailLinesOf(raw, lines: wideReadLines)
        let (status, reason) = Collector.detectStatus(tail)
        var wide = Agent(kind: agent.kind, status: status, waitingReason: reason, workspaceRef: agent.workspaceRef,
                         workspaceTitle: agent.workspaceTitle, workspaceId: agent.workspaceId, paneRef: agent.paneRef,
                         surfaceRef: agent.surfaceRef, surfaceTitle: agent.surfaceTitle, tty: agent.tty, screenTail: tail)
        wide.sections = ScreenSections.parse(kind: agent.kind, rawLines: raw)
        wide.surfaceId = agent.surfaceId
        wide.historyPath = agent.historyPath
        return wide
    }
}
