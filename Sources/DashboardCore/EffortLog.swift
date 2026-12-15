import Foundation

/// 工数の記録（機能ごとの開発時間を月ごとにまとめる）。リポジトリの外（~/Library/Application Support/AgentDashboard/effort-log.json）に置く。
/// - 数えるのは、ワークスペースの AI のだれかが作業中（AgentStatus.running）だった時間。同時に何人動いていても1回だけ数える
/// - 時間は「区切り」ごとに、タグ（機能の名前）を1つ持つ。タグは AI が tag.sh でつけ、間違っていたら持ち主が画面で付け替える
/// - タグが無いワークスペースは、ワークスペースの名前を仮のタグにする
/// - ワークスペースを外しても、記録は残す
/// - 書き換えるときは、鍵（effort-log.json.lock に flock）をかけて、読んでから置き換えるまでを1つにする（WorkBoard と同じ形）
/// - 会話の中身・命令は入れない（時刻・長さ・タグ・ワークスペースの名前だけ）
public struct EffortLog: Sendable {
    /// 区切りの出どころ
    public enum Source: String, Codable, Sendable {
        /// アプリが見ていた作業中の時間
        case live
        /// アプリが記録を始める前の分を、Claude・Codex の会話の記録の時刻から推し量ったもの
        case estimated
    }

    /// タグをつけたもの
    public enum TagOrigin: String, Codable, Sendable {
        /// AI が tag.sh でつけた
        case ai
        /// 持ち主が画面で付け替えた
        case human
        /// タグが無いので、ワークスペースの名前を仮に使った
        case workspace
    }

    /// 時間の区切り。同じワークスペース・同じタグ・同じ日で、あいだが mergeGap 以内の作業中の時間は、1つの区切りにまとめる
    public struct Segment: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        /// 頭（direct:）なしの UUID
        public let pair: String
        /// 記録したときのワークスペースの名前（あとで名前を変えても、ここは変えない）
        public var pairName: String
        public var tag: String
        public var tagOrigin: TagOrigin
        public let source: Source
        /// 区切りの始まりと終わり（壁時計）
        public var start: Date
        public var end: Date
        /// 区切りの中で作業中だった秒数（start〜end の長さ以下）
        public var seconds: Double

        public init(id: String = UUID().uuidString, pair: String, pairName: String, tag: String, tagOrigin: TagOrigin,
                    source: Source, start: Date, end: Date, seconds: Double) {
            self.id = id
            self.pair = pair
            self.pairName = pairName
            self.tag = tag
            self.tagOrigin = tagOrigin
            self.source = source
            self.start = start
            self.end = end
            self.seconds = seconds
        }
    }

    /// ワークスペースの今のタグ（これからの時間につける）
    public struct CurrentTag: Codable, Equatable, Sendable {
        public let tag: String
        public let origin: TagOrigin
        /// つけた時刻（AI の tag.sh の時刻と比べて、新しい方を使う）
        public let at: Date

        public init(tag: String, origin: TagOrigin, at: Date) {
            self.tag = tag
            self.origin = origin
            self.at = at
        }
    }

    public struct Contents: Codable, Equatable, Sendable {
        public var segments: [Segment] = []
        /// ワークスペースごとの今のタグ（キーは頭なしの UUID）
        public var current: [String: CurrentTag] = [:]
        /// 過去の分の推し量りを済ませたワークスペース（2回足さないため）
        public var backfilled: [String] = []

        public init(segments: [Segment] = [], current: [String: CurrentTag] = [:], backfilled: [String] = []) {
            self.segments = segments
            self.current = current
            self.backfilled = backfilled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            segments = try c.decodeIfPresent([Segment].self, forKey: .segments) ?? []
            current = try c.decodeIfPresent([String: CurrentTag].self, forKey: .current) ?? [:]
            backfilled = try c.decodeIfPresent([String].self, forKey: .backfilled) ?? []
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// 記録のファイルの形が違う（ファイルはそのまま）
        case unreadable
        case unwritable
        case notFound
        case emptyTag

        public var description: String {
            switch self {
            case .unreadable: return "工数の記録（effort-log.json）を読めません。ファイルはそのままにしています"
            case .unwritable: return "工数の記録を書けませんでした"
            case .notFound: return "その区切りは記録にありません"
            case .emptyTag: return "タグが空です"
            }
        }
    }

    /// 同じ区切りにまとめる、あいだの長さの上限
    public static let mergeGap: TimeInterval = 30 * 60
    /// タグの長さの上限（画面に出すため）
    public static let maxTagLength = 60

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/effort-log.json")
    }

    public let url: URL

    public init(url: URL = EffortLog.defaultURL) {
        self.url = url
    }

    // MARK: - 読む

    /// 記録を読む（鍵をかけない。置き換えは atomic なので、読むだけなら鍵は要らない）。ファイルが無ければ空
    public func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: url.path) else { return Contents() }
        guard let data = try? Data(contentsOf: url) else { throw Failure.unreadable }
        do { return try Self.decoder.decode(Contents.self, from: data) } catch { throw Failure.unreadable }
    }

    /// タグの形を整える（前後の空白・改行を1つの空白に）。空・長すぎるときは nil
    public static func normalizedTag(_ text: String) -> String? {
        let joined = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !joined.isEmpty, joined.count <= maxTagLength else { return nil }
        return joined
    }

    /// 年と月（Mac の暦）
    public struct Month: Hashable, Comparable, Sendable {
        public let year: Int
        public let month: Int

        public init(year: Int, month: Int) {
            self.year = year
            self.month = month
        }

        public init(_ date: Date, calendar: Calendar = .current) {
            let c = calendar.dateComponents([.year, .month], from: date)
            self.init(year: c.year ?? 0, month: c.month ?? 0)
        }

        public func adding(_ months: Int) -> Month {
            let index = year * 12 + (month - 1) + months
            return Month(year: index / 12, month: index % 12 + 1)
        }

        public static func < (lhs: Month, rhs: Month) -> Bool {
            (lhs.year, lhs.month) < (rhs.year, rhs.month)
        }
    }

    /// その月の区切り（始まりの時刻の月で決める。区切りは日をまたがないので、月もまたがない）
    public static func segments(_ segments: [Segment], in month: Month, calendar: Calendar = .current) -> [Segment] {
        segments.filter { Month($0.start, calendar: calendar) == month }
    }

    /// その月の、タグごとの秒数（多い順。同じなら名前の順）
    public static func totalsByTag(_ segments: [Segment], in month: Month, calendar: Calendar = .current) -> [(tag: String, seconds: Double)] {
        var sums: [String: Double] = [:]
        for segment in Self.segments(segments, in: month, calendar: calendar) { sums[segment.tag, default: 0] += segment.seconds }
        return sums.map { (tag: $0.key, seconds: $0.value) }
            .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.tag < $1.tag }
    }

    /// その月の、ワークスペースごとの秒数（キーは頭なしの UUID）
    public static func totalsByPair(_ segments: [Segment], in month: Month, calendar: Calendar = .current) -> [String: Double] {
        var sums: [String: Double] = [:]
        for segment in Self.segments(segments, in: month, calendar: calendar) { sums[segment.pair, default: 0] += segment.seconds }
        return sums
    }

    /// 画面のワークスペースの ID（direct:<UUID>）から、記録のキー（頭なしの UUID）を作る。直接のワークスペースでなければ nil
    public static func pairKey(_ pairStateID: String) -> String? {
        let prefix = PairOrigin.direct.prefix
        guard pairStateID.hasPrefix(prefix) else { return nil }
        return String(pairStateID.dropFirst(prefix.count))
    }

    /// 画面に出す長さ（例: 3時間25分・12分・1分未満）
    public static func durationText(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return seconds > 0 ? "1分未満" : "0分" }
        let hours = minutes / 60
        if hours == 0 { return "\(minutes)分" }
        return minutes % 60 == 0 ? "\(hours)時間" : "\(hours)時間\(minutes % 60)分"
    }

    // MARK: - 書き換える

    /// 作業中だった時間（from〜to）を記録する。AI の今のタグ（tag.sh が書いたもの）が記録の今のタグより新しければ、そちらに替える。
    /// タグがどちらにも無ければ、ワークスペースの名前を仮のタグにする。日をまたぐ時間は、日ごとに分けて記録する
    public func record(pair: String, pairName: String, aiTag: CurrentTag?, from: Date, to: Date,
                       calendar: Calendar = .current) throws {
        guard to > from else { return }
        try modify { contents in
            Self.applyAITag(&contents, pair: pair, aiTag: aiTag)
            let current = contents.current[pair]
            let tag = current?.tag ?? Self.normalizedTag(pairName) ?? "名前の無いワークスペース"
            let origin = current?.origin ?? .workspace
            for (start, end) in Self.splitByDay(from: from, to: to, calendar: calendar) {
                Self.append(&contents.segments, pair: pair, pairName: pairName, tag: tag, origin: origin,
                            from: start, to: end, calendar: calendar)
            }
        }
    }

    /// 区切りのタグを付け替える（持ち主）。そのワークスペースの一番新しい区切りなら、これからの時間のタグも替える
    /// （AI があとで tag.sh を動かすと、AI のタグに戻る）
    public func retag(segment id: String, to text: String, now: Date = Date()) throws {
        guard let tag = Self.normalizedTag(text) else { throw Failure.emptyTag }
        try modify { contents in
            guard let index = contents.segments.firstIndex(where: { $0.id == id }) else { throw Failure.notFound }
            contents.segments[index].tag = tag
            contents.segments[index].tagOrigin = .human
            let pair = contents.segments[index].pair
            let latest = contents.segments.filter { $0.pair == pair }.max { $0.end < $1.end }
            if latest?.id == id {
                contents.current[pair] = CurrentTag(tag: tag, origin: .human, at: now)
            }
        }
    }

    /// 過去の分の推し量りを足す。そのワークスペースで済んでいれば何もしない（false を返す）
    @discardableResult
    public func addBackfill(pair: String, segments: [Segment]) throws -> Bool {
        try modify { contents in
            guard !contents.backfilled.contains(pair) else { return false }
            contents.segments.append(contentsOf: segments)
            contents.backfilled.append(pair)
            return true
        }
    }

    // MARK: - 中（試しからも呼ぶ）

    static func applyAITag(_ contents: inout Contents, pair: String, aiTag: CurrentTag?) {
        guard let aiTag, let tag = normalizedTag(aiTag.tag) else { return }
        if let current = contents.current[pair], current.at >= aiTag.at { return }
        contents.current[pair] = CurrentTag(tag: tag, origin: .ai, at: aiTag.at)
    }

    /// from〜to を日（Mac の暦）の境で分ける
    static func splitByDay(from: Date, to: Date, calendar: Calendar) -> [(Date, Date)] {
        var pieces: [(Date, Date)] = []
        var start = from
        while start < to {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start)) ?? to
            let end = min(to, nextDay)
            pieces.append((start, end))
            start = end
        }
        return pieces
    }

    /// 同じ日の作業中の時間を足す。同じワークスペース・同じタグ・同じ日の一番新しい区切り（アプリが見ていた分）の終わりから
    /// mergeGap 以内なら、その区切りを伸ばす。ほかは新しい区切りにする
    static func append(_ segments: inout [Segment], pair: String, pairName: String, tag: String, origin: TagOrigin,
                       from: Date, to: Date, calendar: Calendar) {
        let seconds = to.timeIntervalSince(from)
        guard seconds > 0 else { return }
        if let index = segments.indices.filter({ segments[$0].pair == pair && segments[$0].source == .live })
            .max(by: { segments[$0].end < segments[$1].end }),
           segments[index].tag == tag,
           calendar.isDate(segments[index].start, inSameDayAs: from),
           from >= segments[index].end, from.timeIntervalSince(segments[index].end) <= mergeGap {
            segments[index].end = to
            segments[index].seconds += seconds
            segments[index].pairName = pairName
            return
        }
        segments.append(Segment(pair: pair, pairName: pairName, tag: tag, tagOrigin: origin, source: .live,
                                start: from, end: to, seconds: seconds))
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// 鍵をかけて読み、変えて、置き換える。body が投げたら書かない
    private func modify<T>(_ body: (inout Contents) throws -> T) throws -> T {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw Failure.unwritable }
        let fd = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unwritable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure.unwritable }
        defer { flock(fd, LOCK_UN) }
        var contents = try load()
        let result = try body(&contents)
        do { try Self.encoder.encode(contents).write(to: url, options: .atomic) } catch { throw Failure.unwritable }
        return result
    }
}
