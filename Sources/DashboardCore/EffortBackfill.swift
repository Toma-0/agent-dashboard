import Foundation

/// 工数の記録を始める前の分を、Claude・Codex の会話の記録（jsonl）の時刻から推し量る（EffortLog の過去の分）。
/// - 読むのは各行の "timestamp" の値だけ。会話の中身は読まない・残さない
/// - 時刻が gap 以内で続いているあいだを「作業していた」とみなす（推し量りなので、正確ではない。画面では「推定」と出す）
/// - ワークスペースの全員の時刻をまとめてから数える（同時に動いていた分を2回数えない）
/// - タグはワークスペースの名前（仮のタグ）。間違っていれば持ち主が付け替える
/// - ファイルを読むので、画面の外（Task.detached など）で呼ぶ
public enum EffortBackfill {
    /// 続いているとみなす、時刻のあいだの上限
    public static let gap: TimeInterval = 5 * 60

    /// Claude の会話の記録: <設定フォルダ>/projects/<フォルダごとの名前>/<session_id>.jsonl
    public static func claudeLog(configFolder: URL, session: String) -> URL? {
        guard isSafeId(session) else { return nil }
        let projects = configFolder.appendingPathComponent("projects")
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        for folder in folders {
            let file = folder.appendingPathComponent(session + ".jsonl")
            if FileManager.default.isReadableFile(atPath: file.path) { return file }
        }
        return nil
    }

    /// Codex の会話の記録: <CODEX_HOME>/sessions/年/月/日/rollout-<時刻>-<threadId>.jsonl（archived_sessions の中も見る）
    public static func codexLog(home: URL, thread: String) -> URL? {
        guard isSafeId(thread) else { return nil }
        let suffix = "-" + thread + ".jsonl"
        for name in ["sessions", "archived_sessions"] {
            let root = home.appendingPathComponent(name)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in walker where file.lastPathComponent.hasPrefix("rollout-") && file.lastPathComponent.hasSuffix(suffix) {
                return file
            }
        }
        return nil
    }

    /// 会話の ID が、場所に使ってよい形（英数字と - だけ）か
    static func isSafeId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    /// jsonl の各行の、はじめの "timestamp" の値（ISO 8601）を読む。読めない行は飛ばす
    public static func timestamps(in data: Data) -> [Date] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        let key = "\"timestamp\":"
        var dates: [Date] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let keyRange = line.range(of: key) else { continue }
            var rest = line[keyRange.upperBound...].drop { $0 == " " }
            guard rest.first == "\"" else { continue }
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "\"") else { continue }
            if let date = parseDate(String(rest[..<close])) { dates.append(date) }
        }
        return dates
    }

    static func parseDate(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    /// 時刻の並びから、区切り（推定）を作る。before より前の時刻だけ使う。
    /// あいだが gap 以内の時刻のあいだを足し、日（Mac の暦）が変わる・あいだが EffortLog.mergeGap を超えると、新しい区切りにする
    public static func segments(pair: String, pairName: String, dates: [Date], before: Date,
                                calendar: Calendar = .current) -> [EffortLog.Segment] {
        let sorted = dates.filter { $0 < before }.sorted()
        let tag = EffortLog.normalizedTag(pairName) ?? "名前の無いワークスペース"
        var result: [EffortLog.Segment] = []
        var current: EffortLog.Segment?
        func close() {
            if let segment = current, segment.seconds > 0 { result.append(segment) }
            current = nil
        }
        for (previous, next) in zip(sorted, sorted.dropFirst()) {
            let span = next.timeIntervalSince(previous)
            guard span > 0, span <= gap else { continue }
            for (start, end) in EffortLog.splitByDay(from: previous, to: next, calendar: calendar) {
                if var segment = current, calendar.isDate(segment.start, inSameDayAs: start),
                   start.timeIntervalSince(segment.end) <= EffortLog.mergeGap {
                    segment.end = end
                    segment.seconds += end.timeIntervalSince(start)
                    current = segment
                } else {
                    close()
                    current = EffortLog.Segment(pair: pair, pairName: pairName, tag: tag, tagOrigin: .workspace, source: .estimated,
                                                start: start, end: end, seconds: end.timeIntervalSince(start))
                }
            }
        }
        close()
        return result
    }

    /// 設定フォルダを、子を起動するときと同じ順で決める: 選んだアカウント → アプリの環境変数（CLAUDE_CONFIG_DIR・CODEX_HOME）→ 決まりのフォルダ
    public static func configFolder(kind: AgentKind, account: String?, accounts: [AgentAccount], environment: [String: String], home: URL) -> URL {
        if let folder = account.flatMap({ id in accounts.first { $0.id == id }?.folder }) { return URL(fileURLWithPath: folder) }
        if let key = AgentAccounts.environmentKey(kind), let value = environment[key], !value.isEmpty { return URL(fileURLWithPath: value) }
        return home.appendingPathComponent(kind == .codex ? ".codex" : ".claude")
    }

    /// 保存したワークスペースのうち、まだ推し量っていないものを推し量って記録に足す。
    /// 区切りは、そのワークスペースでアプリが見ていた一番古い時刻（無ければ now）より前の分だけ（2回数えない）。
    /// 会話の記録が見つからない人は飛ばす。ワークスペースごとに1回だけ（見つからなくても済んだことにする）
    public static func run(pairs: [StoredPair], accounts: [AgentAccount], log: EffortLog, now: Date = Date(),
                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           environment: [String: String] = ProcessInfo.processInfo.environment, calendar: Calendar = .current) {
        guard let contents = try? log.load() else { return }
        for pair in pairs where !contents.backfilled.contains(pair.id) {
            let liveStart = contents.segments.filter { $0.pair == pair.id && $0.source == .live }.map(\.start).min()
            let before = liveStart ?? now
            var dates: [Date] = []
            for member in pair.resolvedMembers {
                guard let conversation = member.conversation, let kind = AgentKind(rawValue: member.kind) else { continue }
                let file: URL?
                switch kind {
                case .claude:
                    let folder = configFolder(kind: .claude, account: pair.claudeAccount, accounts: accounts, environment: environment, home: home)
                    file = claudeLog(configFolder: folder, session: conversation)
                case .codex:
                    let folder = configFolder(kind: .codex, account: pair.codexAccount, accounts: accounts, environment: environment, home: home)
                    file = codexLog(home: folder, thread: conversation)
                default:
                    file = nil
                }
                guard let file, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
                dates += timestamps(in: data)
            }
            let found = segments(pair: pair.id, pairName: pair.name, dates: dates, before: before, calendar: calendar)
            _ = try? log.addBackfill(pair: pair.id, segments: found)
        }
    }
}
