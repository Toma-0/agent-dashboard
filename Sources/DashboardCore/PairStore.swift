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

    /// 組の ID の形（UUID().uuidString と同じ、大文字の UUID）か。作業用の場所の名前にも使うので、ほかの形は受けない（189番 必須2）
    public static func isValidId(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString == id
    }

    struct InvalidId: Error {}

    /// 無いときは空。あるのに読めない・形が違う・ID が UUID の形でないときは投げる（ファイルには触らない。182番 必須1・189番 必須2）
    public func load() throws -> [StoredPair] {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let data = try Data(contentsOf: url)
            let pairs = try JSONDecoder().decode([StoredPair].self, from: data)
            guard pairs.allSatisfy({ Self.isValidId($0.id) }) else { throw InvalidId() }
            return pairs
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
