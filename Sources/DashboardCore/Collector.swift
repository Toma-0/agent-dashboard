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

/// 小さな読み取りの道具
public enum Collector {
    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
