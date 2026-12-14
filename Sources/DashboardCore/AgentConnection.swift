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
    /// 文と画像を送る（195番）。images は画像のファイル（ImageFile.mediaType で受けられる種類）
    func send(_ text: String, images: [URL]) throws
    /// 送って、相手が受け付けたかまで待つ（取り次ぎ用。200番 必須1）。
    /// 書き始める前に止めた → writeFailed・notRunning（届いていない）。はっきり断られた → rejected（届いていない）。
    /// 書き始めてから確かめられなかった・返事が無いまま切れた・期限切れ・受け付けか分からない返事 → noReply
    /// （届いたか分からない。同じ文を自動で送り直さない）
    func sendConfirmed(_ text: String) throws
    /// 選択肢の質問に答える。answers は「質問の文 → 答え」（複数選べる質問は複数）
    func answer(requestId: String, generation: Int, answers: [String: [String]]) throws
    /// 「実行してよいか」に答える
    func decide(requestId: String, generation: Int, allow: Bool) throws
    /// 「実行してよいか」を、理由を付けて拒否する（アプリが拒否だけの確認を拒否するとき。#130）。
    /// 理由を返せないつなぎは、ふつうの拒否と同じ
    func deny(requestId: String, generation: Int, reason: String) throws
    func interrupt() throws
    /// 作業中の番に、状況の知らせ（例: 相方が待機中になった）を足す。番を増やさず、状態（作業中）も履歴も変えない。
    /// 作業中の番が無いときは notRunning で、何も送らない（知らせは捨ててよいもの。送り直さない）
    /// 受け手の番は、知らせを予約したときに noticeTurn() で控え、書く直前にも同じ番か確かめる（252番 必須1）
    func sendNotice(_ text: String, turn: String) throws
    /// 知らせを足せる今の番の印。作業中で、答え待ちの要求が無いときだけ返す
    func noticeTurn() -> String?
    func stop()
    /// stop() のあと、子のプロセスが終わるまで待つ（期限つき）。終わったら true（画面の外の処理から呼ぶ）
    func waitUntilStopped() -> Bool
    /// 子のプロセスがもう終わっている（または起動していない）か。待たずに答える
    var isStopped: Bool { get }
}

protocol MemberAccessConnection: AgentConnection {
    func start(folder: URL, resume: String?, access: MemberAccess?) throws
}

extension AgentConnection {
    /// 理由を返せないつなぎの既定（Codex の decline は理由を持たない形のため。理由を足せるかは未確認）
    public func deny(requestId: String, generation: Int, reason: String) throws {
        try decide(requestId: requestId, generation: generation, allow: false)
    }

    /// 画像を受けないつなぎの既定。画像が無ければ文だけ送る
    public func send(_ text: String, images: [URL]) throws {
        guard images.isEmpty else { throw ConnectionError.unreadableImage }
        try send(text)
    }

    /// 知らせを番の途中に足せないつなぎの既定: 送らない
    public func sendNotice(_ text: String, turn: String) throws { throw ConnectionError.notRunning }
    public func noticeTurn() -> String? { nil }
    public func waitUntilStopped() -> Bool { true }
    public var isStopped: Bool { true }

    /// 今の番に知らせを足す（印を控えてすぐ送るとき）
    public func sendNotice(_ text: String) throws {
        guard let turn = noticeTurn() else { throw ConnectionError.notRunning }
        try sendNotice(text, turn: turn)
    }

    /// 受け付けの返事が無いつなぎの既定。書けたら受け付けたとみなす（Claude は stream-json に受け付けの返事が無い）
    public func sendConfirmed(_ text: String) throws {
        do { try send(text) } catch ConnectionError.writeUnconfirmed { throw ConnectionError.noReply }
    }
}

/// 送れる画像のファイル（195番。Claude の stream-json・Codex の localImage で、png を本物で確かめた）
public enum ImageFile {
    /// 1枚の上限（Claude に base64 で渡すため。値は Anthropic の API の上限に合わせた推測で、まだ確かめていない）
    public static let maxBytes = 5_000_000

    public static func mediaType(_ url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        default: nil
        }
    }

    /// 種類・あるか・大きさを確かめて、中身を返す。だめなら nil
    public static func read(_ url: URL) -> Data? {
        guard mediaType(url) != nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size > 0, size <= maxBytes,
              let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= maxBytes else { return nil }
        // 読むあいだに中身が変わっても、上限は実際に読んだ量で守る（200番 任意）
        return data
    }
}

/// 会話に出てきた画像（Codex が生成したものなど）
public struct ConnectionImage: Sendable, Equatable {
    public let path: String
    /// 生成のときの指示文（Codex の revisedPrompt）。無ければ nil
    public let prompt: String?

    public init(path: String, prompt: String?) {
        self.path = path
        self.prompt = prompt
    }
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
    /// 道具を使い始めた（直接の組の「画面の末尾」に出す。284番）
    case tool(ConnectionTool)
    /// 選べるモデルの名前（#135。Codex の model/list の返事。Claude は出さない）
    case models([String])
    case unsupportedModel(replacement: String?, ping: String?)
}

/// 使った道具の名前と、画面に出す一言（命令・ファイルの場所・検索の言葉など。1行に縮める）
public struct ConnectionTool: Sendable, Equatable {
    public let name: String
    public let detail: String?

    var filePaths: [String] = []

    public init(name: String, detail: String?) {
        self.name = name
        self.detail = detail.map(Self.oneLine).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 最初の行だけを、長ければ縮めて返す。2行以上あったときは「…」を付ける
    static func oneLine(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
        let first = lines.first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let cut = first.count > 160 ? String(first.prefix(160)) + "…" : first
        return lines.count > 1 && !cut.hasSuffix("…") ? cut + " …" : cut
    }

    /// Claude の道具（tool_use）の中身から、画面に出す一言を選ぶ。知らない道具は名前だけ
    static func claude(name: String, input: [String: Any]) -> ConnectionTool {
        let key: [String: String] = ["Bash": "command", "Read": "file_path", "Write": "file_path", "Edit": "file_path",
                                     "MultiEdit": "file_path", "NotebookEdit": "notebook_path", "Grep": "pattern",
                                     "Glob": "pattern", "WebFetch": "url", "WebSearch": "query", "Task": "description",
                                     "Agent": "description"]
        let value = key[name].flatMap { input[$0] as? String }
        var tool = ConnectionTool(name: name, detail: value)
        if let value, ["Read", "Write", "Edit", "MultiEdit", "NotebookEdit"].contains(name) { tool.filePaths = [value] }
        return tool
    }
}

public struct ConnectionMessage: Sendable {
    public enum Role: Sendable { case user, assistant }
    public let role: Role
    public let text: String
    public let date: Date?
    /// 画像（195番）。無ければ空
    public var images: [ConnectionImage] = []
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
    /// ファイルを書き換える求め（Claude の Write・Edit）の、書く中身。AI の判断（PermissionJudge）に渡すだけで、画面には出さない
    public var change: String? = nil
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
    /// 書き始めたが、書き終わりを確かめられなかった（一部が届いたかもしれない）
    case writeUnconfirmed
    /// 送れない画像（種類・大きさ・読めない）
    case unreadableImage
    /// 相手が受け付けを断った（届いていない）
    case rejected
    /// 受け付けの返事が来なかった（届いたか分からない）
    case noReply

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
        case .writeUnconfirmed: return "送り始めましたが、届いたか確かめられませんでした"
        case .unreadableImage: return "送れない画像です"
        case .rejected: return "エージェントが受け付けませんでした"
        case .noReply: return "エージェントから受け付けの返事がありませんでした（届いたか分かりません）"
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
