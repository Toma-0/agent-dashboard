import Foundation

/// 全体の予定（仕様のページなど）から AI が作った計画。ストーリーを上から下へ順番に並べる。
/// AI が roadmap.sh で組の作業用の場所の roadmap.json に書き、DirectSource が様子（PairState.roadmap）に入れる。
/// - 計画は順番どおり。依存は、自分より上のストーリーの番号だけ
/// - 担当がほかの人のストーリーは、AI が Slack のリマインドの下書きを出す。送るのは持ち主が画面で OK したときだけ（RoadmapStore に控える）
public struct Roadmap: Equatable, Sendable {
    /// ほかの人へのリマインドの下書き（AI が相手とチャンネルを決めた。まだ送っていない）
    public struct Reminder: Equatable, Sendable {
        public let to: String
        public let channel: String
        public let text: String
        /// 下書きを書いた時刻。OK した下書きと同じかを見分ける
        public let at: Date

        public init(to: String, channel: String, text: String, at: Date) {
            self.to = to
            self.channel = channel
            self.text = text
            self.at = at
        }
    }

    public struct Step: Equatable, Sendable, Identifiable {
        public let number: Int
        public let title: String
        public let text: String
        /// 先に済ませるストーリーの番号（自分より上だけ）
        public let depends: [Int]
        /// nil は持ち主（このアプリを使っている人）
        public let owner: String?
        public let done: Bool
        public let reminder: Reminder?
        /// このストーリーのワークスペースの役の型の ID（例: 調べものは research、実装は development）。nil はプロジェクトの型
        public let preset: String?
        public var id: Int { number }

        public init(number: Int, title: String, text: String, depends: [Int], owner: String?, done: Bool, reminder: Reminder?,
                    preset: String? = nil) {
            self.preset = preset
            self.number = number
            self.title = title
            self.text = text
            self.depends = depends
            self.owner = owner
            self.done = done
            self.reminder = reminder
        }
    }

    public enum StepState: Equatable, Sendable {
        case done
        /// 持ち主の担当で、依存が済んでいる
        case ready
        /// 依存がまだ済んでいない
        case blocked
        /// ほかの人の担当で、依存が済んでいる
        case others
    }

    public let title: String
    public let source: String
    /// new した時刻。計画の見分けに使う（RoadmapStore の鍵）
    public let createdAt: Date
    public let steps: [Step]

    /// roadmap.json の形を読む。形が違えば nil。ストーリーは番号が 1 から順に並んでいるものだけ受ける
    public static func parse(_ dict: [String: Any]?) -> Roadmap? {
        guard let dict, let title = dict["title"] as? String, !title.isEmpty,
              let created = dict["created_at"] as? Double, let rawSteps = dict["steps"] as? [[String: Any]] else { return nil }
        var steps: [Step] = []
        for (index, raw) in rawSteps.enumerated() {
            guard let number = raw["number"] as? Int, number == index + 1, let stepTitle = raw["title"] as? String else { return nil }
            let depends = (raw["depends"] as? [Int] ?? []).filter { $0 >= 1 && $0 < number }
            let owner = (raw["owner"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var reminder: Reminder?
            if owner != nil, let r = raw["reminder"] as? [String: Any], let to = r["to"] as? String,
               let channel = r["channel"] as? String, let text = r["text"] as? String, !text.isEmpty, let at = r["at"] as? Double {
                reminder = Reminder(to: to, channel: channel, text: text, at: Date(timeIntervalSince1970: at))
            }
            steps.append(Step(number: number, title: stepTitle, text: raw["text"] as? String ?? "", depends: depends,
                              owner: owner, done: raw["done"] as? Bool == true, reminder: reminder,
                              preset: (raw["preset"] as? String).flatMap { $0.isEmpty ? nil : $0 }))
        }
        return Roadmap(title: title, source: dict["source"] as? String ?? "",
                       createdAt: Date(timeIntervalSince1970: created), steps: steps)
    }

    public func state(of step: Step) -> StepState {
        if step.done { return .done }
        let waiting = step.depends.contains { number in steps.first { $0.number == number }?.done != true }
        if waiting { return .blocked }
        return step.owner == nil ? .ready : .others
    }

    public var doneCount: Int { steps.filter(\.done).count }
}

/// 計画について持ち主が画面で決めたこと（ワークスペースを作った・リマインドを OK した）の控え。
/// リポジトリの外（~/Library/Application Support/AgentDashboard/roadmaps.json）に置く。秘密は入れない
public struct RoadmapStore: Sendable {
    public struct Record: Codable, Equatable, Sendable {
        /// ストーリーの番号（文字）→ 作ったワークスペースの ID（頭つき）
        public var workspaces: [String: String] = [:]
        /// ストーリーの番号（文字）→ OK したリマインドの下書きの時刻（Reminder.at の 1970 からの秒）
        public var approvedReminders: [String: Double] = [:]
        /// ストーリーの番号（文字）→ OK したが、届いたか分からなかった下書きの時刻（送り直さない）。前の控えには無い
        public var uncertainReminders: [String: Double]? = nil
        /// PJM の計画から作ったワークスペースで、まだストーリーを頼んでいない（送れていない・入力欄にも入れていない）もの。
        /// ストーリーの番号（文字）→ ワークスペースの ID。アプリを開き直したら頼み直す。前の控えには無い
        public var pendingInstructions: [String: String]? = nil
        /// pendingInstructions のうち、送ると決めて送り始めた（届いたか分からない）もの。ストーリーの番号（文字）→ ワークスペースの ID。
        /// 残っていたら送り直さない（アプリが送っている途中で止まった・控えから消せなかった）。前の控えには無い
        public var sendingInstructions: [String: String]? = nil

        public init() {}

        public func workspace(for step: Int) -> String? { workspaces[String(step)] }

        public func approved(_ step: Roadmap.Step) -> Bool {
            guard let reminder = step.reminder, let at = approvedReminders[String(step.number)] else { return false }
            return at == reminder.at.timeIntervalSince1970
        }

        /// OK した下書きを送るよう頼んだが、届いたか分からなかった
        public func uncertain(_ step: Roadmap.Step) -> Bool {
            guard approved(step), let reminder = step.reminder, let at = uncertainReminders?[String(step.number)] else { return false }
            return at == reminder.at.timeIntervalSince1970
        }
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/roadmaps.json")
    }

    public let url: URL

    public init(url: URL = RoadmapStore.defaultURL) {
        self.url = url
    }

    /// 計画の鍵: ワークスペースの ID（頭つき）と、計画を始めた時刻
    public static func key(pairId: String, roadmap: Roadmap) -> String {
        "\(pairId)|\(Int(roadmap.createdAt.timeIntervalSince1970 * 1000))"
    }

    /// 読む。ファイルが無ければ空。形が違えば投げる（ファイルはそのまま）
    public func load() throws -> [String: Record] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: url))
    }

    public struct Unwritable: Error {}

    /// 1つの計画の控えを、鍵（roadmaps.json.lock に flock）をかけて読み、変えて書く（読んでから置き換えるまでを1つにする。
    /// ほかの計画・ほかの下書きの控えを上書きで消さない）。change は false を返すと書かない
    @discardableResult
    public func update(_ key: String, _ change: (inout Record) -> Bool) throws -> Record? {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw Unwritable() }
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Unwritable() }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Unwritable() }
        defer { flock(fd, LOCK_UN) }
        var records = try load()
        var record = records[key] ?? Record()
        guard change(&record) else { return nil }
        records[key] = record
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do { try encoder.encode(records).write(to: url, options: .atomic) } catch { throw Unwritable() }
        return record
    }

    /// PJM が自分で作るワークスペースの、作っている途中の印（Record.workspaces に「starting:<書いた時刻の秒>」で入れる。二度作らない）
    public static let startingMarker = "starting"

    public static func isStarting(_ value: String?) -> Bool { value?.hasPrefix(startingMarker) == true }

    /// 印を書いた時刻。読めなければ nil
    public static func startedAt(_ value: String?) -> Date? {
        guard let value, isStarting(value), let seconds = Double(value.dropFirst(startingMarker.count + 1)) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// ストーリーのワークスペースを作る前に印を書く。もうワークスペース（か印）があれば書かずに nil
    public func claim(_ key: String, step: Int, at now: Date = Date()) throws -> Record? {
        try update(key) { record in
            guard record.workspaces[String(step)] == nil else { return false }
            record.workspaces[String(step)] = "\(Self.startingMarker):\(Int(now.timeIntervalSince1970))"
            return true
        }
    }

    /// 作れなかったとき・途中で止まった印を消す（印のままのときだけ）
    @discardableResult
    public func unclaim(_ key: String, step: Int) throws -> Record? {
        try update(key) { record in
            guard Self.isStarting(record.workspaces[String(step)]) else { return false }
            record.workspaces[String(step)] = nil
            return true
        }
    }

    /// リマインドの下書きを送る前に、「OK した・届いたか分からない」を控えに書く。もう OK した下書きなら書かずに nil（二度送らない）
    public func reserve(_ key: String, step: Int, at: Double) throws -> Record? {
        try update(key) { record in
            guard record.approvedReminders[String(step)] != at else { return false }
            record.approvedReminders[String(step)] = at
            record.uncertainReminders = (record.uncertainReminders ?? [:]).merging([String(step): at]) { $1 }
            return true
        }
    }

    /// ストーリーを頼む文を送る前に、「送り始めた（届いたか分からない）」を控えに書く。
    /// まだ頼んでいない（pendingInstructions がそのワークスペース）で、送り始めた印が無いときだけ書く。書けなければ nil（送らない）
    public func reserveInstruction(_ key: String, step: Int, workspace: String) throws -> Record? {
        try update(key) { record in
            let number = String(step)
            guard record.pendingInstructions?[number] == workspace, record.sendingInstructions?[number] == nil else { return false }
            record.sendingInstructions = (record.sendingInstructions ?? [:]).merging([number: workspace]) { $1 }
            return true
        }
    }

    /// 送れていないと分かったとき（つながっていない・断られた）、送り始めた印だけ外す（まだ頼んでいないのまま。あとで送り直せる）
    @discardableResult
    public func releaseInstruction(_ key: String, step: Int) throws -> Record? {
        try update(key) { record in
            guard record.sendingInstructions?[String(step)] != nil else { return false }
            record.sendingInstructions?[String(step)] = nil
            return true
        }
    }

    /// 頼み終えた（送れた・届いたか分からない・入力欄に入れた・ワークスペースが無くなった）。まだ頼んでいないと送り始めたの両方を消す
    @discardableResult
    public func finishInstruction(_ key: String, step: Int) throws -> Record? {
        try update(key) { record in
            let number = String(step)
            guard record.pendingInstructions?[number] != nil || record.sendingInstructions?[number] != nil else { return false }
            record.pendingInstructions?[number] = nil
            record.sendingInstructions?[number] = nil
            return true
        }
    }

    // MARK: - AI に届ける文

    /// ほかの人の担当のストーリーで、リマインドの下書きを頼む文。Slack にはまだ送らせない
    public static func draftRequestText(_ step: Roadmap.Step, role: String) -> String {
        """
        [計画から] ストーリー #\(step.number)「\(step.title)」の担当は「\(step.owner ?? "")」さんです。
        Slack の道具で、メンションする相手と送るチャンネルを調べて決め、リマインドの文を作ってください。
        できたら `bash ~/.claude/agent-dashboard/scripts/roadmap.sh \(role) remind \(step.number) "<相手>" "<チャンネル>" "<文>"` で下書きにしてください。
        Slack にはまだ送らないでください（持ち主がアプリの画面で OK したら、アプリから頼みます）。
        Slack の道具が使えなければ、何もせずに「Slack の道具がありません」とだけ返してください。
        """
    }

    /// 持ち主が OK したリマインドを送ってもらう文。OK した下書きの中身をそのまま渡す
    public static func sendText(_ step: Roadmap.Step, _ reminder: Roadmap.Reminder) -> String {
        """
        [計画から] 持ち主が、ストーリー #\(step.number)「\(step.title)」のリマインドを Slack に送ってよいと決めました。
        Slack の道具で、チャンネル「\(reminder.channel)」に、相手「\(reminder.to)」へのメンションをつけて、次の文を変えずに送ってください。
        送れたか送れなかったかを、ひとことで返してください。Slack の道具が使えなければ、送らずに「Slack の道具がありません」と返してください。
        ---
        \(reminder.text)
        """
    }

    /// 持ち主の担当のストーリーで、作ったワークスペースの入力欄に入れる文（送るのは持ち主）
    public static func workspaceDraft(_ roadmap: Roadmap, _ step: Roadmap.Step) -> String {
        var lines = ["計画「\(roadmap.title)」のストーリー #\(step.number)「\(step.title)」を進めてください。"]
        if !roadmap.source.isEmpty { lines.append("出どころ: \(roadmap.source)") }
        if !step.text.isEmpty { lines.append(contentsOf: ["", step.text]) }
        return lines.joined(separator: "\n")
    }
}
