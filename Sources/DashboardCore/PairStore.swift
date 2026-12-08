import Foundation

/// 直接の組の保存。リポジトリの外（~/Library/Application Support/AgentDashboard/direct-pairs.json）に置く。秘密は入れない
public struct StoredPair: Codable, Equatable, Sendable {
    /// 頭（direct:）なしの UUID
    public let id: String
    public var name: String
    public var folder: String
    public var claudeSession: String?
    public var codexThread: String?
    /// 動いた版（記録だけ。版が変わったときの知らせは、まだ作っていない）
    public var claudeVersion: String?
    public var codexVersion: String?
}

public final class PairStore: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentDashboard/direct-pairs.json")
    }

    private let url: URL
    private let lock = NSLock()

    public init(url: URL = PairStore.defaultURL) {
        self.url = url
    }

    /// 読めない・無いときは空（壊れたファイルは上書きしないよう、save は呼ぶ側が load のあとにだけ行う）
    public func load() -> [StoredPair] {
        lock.withLock {
            guard let data = try? Data(contentsOf: url) else { return [] }
            return (try? JSONDecoder().decode([StoredPair].self, from: data)) ?? []
        }
    }

    public func save(_ pairs: [StoredPair]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(pairs).write(to: url, options: .atomic)
        }
    }
}
