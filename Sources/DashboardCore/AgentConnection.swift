import Foundation

/// 動いているエージェント1人とのやりとり（cmux なしで、アプリが子プロセスとして動かす形）。
/// 知らせは events に順に流れる。プロセスが終わると events も終わる。
/// 1つのつなぎで start できるのは1回だけ。再開するときは新しいつなぎを作り、会話の ID を渡す。
public protocol AgentConnection: AnyObject {
    var events: AsyncStream<ConnectionEvent> { get }
    /// つなぎの世代。つなぎを作るたびに増える。答えるときに照らし合わせ、古い画面からの操作を断る
    var generation: Int { get }
    func start(folder: URL, resume sessionId: String?) throws
    func send(_ text: String) throws
    /// 選択肢の質問に答える。answers は「質問の文 → 答え」
    func answer(requestId: String, generation: Int, answers: [String: String]) throws
    /// 「実行してよいか」に答える
    func decide(requestId: String, generation: Int, allow: Bool) throws
    func interrupt() throws
    func stop()
}

public enum ConnectionEvent: Sendable {
    /// 会話が始まった（会話の ID・エージェントの版・使える道具）
    case started(sessionId: String, version: String?, tools: [String])
    case status(AgentStatus)
    case message(ConnectionMessage)
    case request(ConnectionRequest)
    /// 待っていた要求が片づいた。答えを送れた・相手が取り消した・つなぎが切れた、を分ける
    case requestResolved(id: String, how: RequestResolution)
    case usage(ConnectionUsage)
    /// 1回の答えが終わった
    case turnFinished(isError: Bool)
    /// プロセスが終わった
    case ended(reason: String)
}

public struct ConnectionMessage: Sendable {
    public enum Role: Sendable { case user, assistant }
    public let role: Role
    public let text: String
    public let date: Date?
}

public enum RequestResolution: Sendable {
    /// こちらの答えを送れた（相手が処理したかまでは分からない）
    case answered
    /// 相手が取り消した
    case cancelled
    /// つなぎが切れた・終わった。もう答えられない
    case disconnected
}

/// 答えを待つ要求
public struct ConnectionRequest: Sendable {
    public enum Kind: Sendable {
        /// 選択肢の質問
        case question([InputRequest.Question])
        /// 「実行してよいか」。command は命令（Bash のとき）、cwd は実行する場所（届いたときだけ）、detail は説明
        case permission(tool: String, command: String?, cwd: String?, detail: String?)
        /// 形が分からない要求。拒否だけできる
        case unsupported(String)
    }

    public let id: String
    public let generation: Int
    public let kind: Kind
    /// 許可してよい形か。試して確かめた形で、届いた中身をすべて画面に出せるものだけ true。false なら拒否だけできる
    public let allowable: Bool
}

/// 使用率の知らせ（利用上限・会話の記憶）。取れない値は nil
public struct ConnectionUsage: Sendable {
    /// 枠の種類（例: five_hour）
    public let window: String?
    public let status: String?
    public let utilization: Double?
    /// 会話の記憶の使用率（%）。取れないときは nil
    public let contextPercent: Double?
}

/// つなぎの失敗。画面に出す文は、送る本文を含まない決まった文だけにする。
public enum ConnectionError: Error, Equatable, CustomStringConvertible {
    case notFound
    case launchFailed
    case alreadyStarted
    case notRunning
    /// 世代がちがう・もう片づいた・知らない要求
    case staleRequest
    /// 要求の種類と答え方が合わない（質問に許可で答えた、など）
    case wrongAnswerKind
    /// 中身を確かめられない要求なので、許可できない
    case notAllowable
    case writeFailed

    public var description: String {
        switch self {
        case .notFound: return "エージェントのコマンドが見つかりません"
        case .launchFailed: return "エージェントを起動できませんでした"
        case .alreadyStarted: return "このつなぎはもう始まっています"
        case .notRunning: return "エージェントが動いていません"
        case .staleRequest: return "この要求にはもう答えられません"
        case .wrongAnswerKind: return "この要求には、その答え方はできません"
        case .notAllowable: return "中身を確かめられない要求なので、許可できません"
        case .writeFailed: return "エージェントに送れませんでした"
        }
    }
}

/// つなぎの世代を配る（プロセス全体で1つずつ増える）
enum ConnectionGeneration {
    private static let lock = NSLock()
    private static var last = 0
    static func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        last += 1
        return last
    }
}
