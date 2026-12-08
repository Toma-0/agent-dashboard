import Foundation

public struct HistoryItem: Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
    }

    public let role: Role
    public let text: String
    /// 記録に書かれた時刻（ISO 8601 の文字列）。無いときは nil
    public let timestamp: String?
}

public enum History {
    /// 会話の記録の末尾 maxBytes から、ユーザーとアシスタントの発言だけを古い順に返す。
    /// more は、ファイルにまだ前の部分が残っているか（遡るときは maxBytes を増やして呼び直す）。
    /// 道具の出力・自動で入る指示は返さない。本文はログに書かないこと。
    public static func read(kind: AgentKind, path: String, maxBytes: Int = 512 * 1024) -> (items: [HistoryItem], more: Bool) {
        guard kind != .watcher, let handle = FileHandle(forReadingAtPath: path) else { return ([], false) }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return ([], false) }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return ([], false) }
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // 途中から読んだ最初の行は欠けているので捨てる
        var items: [HistoryItem] = []
        for line in lines {
            guard let dict = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            items += kind == .claude ? claudeItems(dict) : codexItems(dict)
        }
        return (items, start > 0)
    }

    static func claudeItems(_ d: [String: Any]) -> [HistoryItem] {
        if d["isMeta"] as? Bool == true || d["isSidechain"] as? Bool == true || d["isCompactSummary"] as? Bool == true {
            return []
        }
        let timestamp = d["timestamp"] as? String
        if d["type"] as? String == "attachment", let attachment = d["attachment"] as? [String: Any] {
            // Claude の作業中に人が送った発言。origin が human のものだけ（見張りの知らせなどは除く）
            guard attachment["type"] as? String == "queued_command",
                  (attachment["origin"] as? [String: Any])?["kind"] as? String == "human" else { return [] }
            var prompt = attachment["prompt"] as? String
            if let blocks = attachment["prompt"] as? [[String: Any]] {
                prompt = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: " ")
            }
            guard let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [HistoryItem(role: .user, text: prompt, timestamp: attachment["timestamp"] as? String ?? timestamp)]
        }
        guard let type = d["type"] as? String, let role = HistoryItem.Role(rawValue: type) else { return [] }
        let content = (d["message"] as? [String: Any])?["content"]
        var texts: [String] = []
        if let text = content as? String {
            texts = [text]
        } else if let blocks = content as? [[String: Any]] {
            // 道具の呼び出し・結果（tool_use / tool_result）や考えている途中（thinking）は出さない
            texts = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        }
        return texts.compactMap { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // ユーザー側の「<system-reminder>」「<task-notification>」などは自動で入るものなので出さない
            if trimmed.isEmpty || (role == .user && trimmed.hasPrefix("<")) { return nil }
            return HistoryItem(role: role, text: text, timestamp: timestamp)
        }
    }

    /// Codex の記録で、ユーザーの発言の形をしているが、自動で入る指示のもの
    static let codexInjectedPrefixes = ["<", "# AGENTS"]

    static func codexItems(_ d: [String: Any]) -> [HistoryItem] {
        guard d["type"] as? String == "response_item", let payload = d["payload"] as? [String: Any],
              payload["type"] as? String == "message", let roleName = payload["role"] as? String,
              let role = HistoryItem.Role(rawValue: roleName) else { return [] }
        let want = role == .user ? "input_text" : "output_text"
        let blocks = payload["content"] as? [[String: Any]] ?? []
        return blocks.compactMap { block in
            guard block["type"] as? String == want, let text = block["text"] as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || (role == .user && codexInjectedPrefixes.contains { trimmed.hasPrefix($0) }) { return nil }
            return HistoryItem(role: role, text: text, timestamp: d["timestamp"] as? String)
        }
    }
}
