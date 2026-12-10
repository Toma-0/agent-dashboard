import Foundation

/// cmux のコマンドを呼ぶ。アプリは cmux の外（Finder など）から開かれ、PATH が短いことがあるので、決まった場所も探す。
public enum Cmux {
    static let knownPaths = [
        "/Applications/cmux.app/Contents/Resources/bin/cmux",
        "/opt/homebrew/bin/cmux",
        "/usr/local/bin/cmux",
    ]

    static let executable: String? = {
        let fromPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { "\($0)/cmux" }
        return (fromPath + knownPaths).first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// 終わるまで待って、標準出力を返す。失敗したら CmuxError。
    /// 送る本文が入ることがあるので、引数・標準出力・標準エラーはエラーの文にも記録にも使わない。
    static func run(_ args: [String], timeout: TimeInterval = 5) throws -> String {
        guard let executable else { throw CmuxError.notFound }
        return try runProcess(executable, args, timeout: timeout)
    }
}

/// cmux の操作の失敗。画面に出す文は、送る本文を含まない決まった文だけにする。
public enum CmuxError: Error, Equatable, CustomStringConvertible {
    case notFound
    case timedOut
    case launchFailed
    /// 宛先に書きかけの入力がある
    case targetHasDraft
    /// 宛先が質問または確認への入力待ち
    case targetAwaitingAnswer
    case failed(exitCode: Int32)
    case workspaceStillOpen(String)

    public var description: String {
        switch self {
        case .notFound: return "cmux が見つかりません"
        case .timedOut: return "cmux が時間内に終わりませんでした"
        case .launchFailed: return "cmux を実行できませんでした"
        case .targetHasDraft: return "宛先に書きかけの入力があります"
        case .targetAwaitingAnswer: return "宛先が質問または確認への入力待ちです"
        case .failed(let code): return "cmux が失敗しました（終了コード \(code)）"
        case .workspaceStillOpen(let ref): return "ワークスペース \(ref) を閉じられませんでした"
        }
    }

    /// cmux の返事から、わかっている理由だけを見分ける（今の版の _KNOWN_CMUX_ERRORS と同じ言葉）
    static func from(answer: String, exitCode: Int32) -> CmuxError {
        if answer.contains("holds text someone is typing") { return .targetHasDraft }
        if answer.contains("waiting on a question or dialog") { return .targetAwaitingAnswer }
        if answer.contains("timed out") { return .timedOut }
        return .failed(exitCode: exitCode)
    }
}

/// プロセスを動かして待つ。時間切れなら止めて CmuxError.timedOut。
/// input: 標準入力に書いて閉じる中身（引数に載せたくない本文を渡すため。ほかのプロセスから引数は見える）
/// directory: 動かす場所（無ければアプリの今の場所）。environment: 渡す環境（無ければアプリの環境のまま）
func runProcess(_ path: String, _ args: [String], timeout: TimeInterval = 5, input: Data? = nil,
                directory: URL? = nil, environment: [String: String]? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    if let directory { process.currentDirectoryURL = directory }
    if let environment { process.environment = environment }
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    // 出力を閉じたあとも動き続けるプロセスでも、終わるのを待つところまで同じ期限で止める（200番 必須3）
    let inPipe = input.map { _ in Pipe() }
    if let inPipe {
        process.standardInput = inPipe
        // 相手が先に終わって閉じた pipe に書いても、アプリが落ちないようにする（書き込みはエラーになる）
        signal(SIGPIPE, SIG_IGN)
    }
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    let deadline = DispatchTime.now() + timeout
    do { try process.run() } catch { throw CmuxError.launchFailed }
    if let inPipe, let input {
        DispatchQueue.global().async {
            try? inPipe.fileHandleForWriting.write(contentsOf: input)
            try? inPipe.fileHandleForWriting.close()
        }
    }
    // 出力が大きいと詰まるので、待つ前に読み始める
    var outData = Data()
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter()
    DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    if group.wait(timeout: deadline) == .timedOut || exited.wait(timeout: deadline) == .timedOut {
        process.terminate()
        throw CmuxError.timedOut
    }
    guard process.terminationStatus == 0 else {
        let answer = String(decoding: errData, as: UTF8.self) + "\n" + String(decoding: outData, as: UTF8.self)
        throw CmuxError.from(answer: answer, exitCode: process.terminationStatus)
    }
    return String(decoding: outData, as: UTF8.self)
}

/// ペインへの操作（今の版の actions.py と同じ手順）
public enum Actions {
    /// 文章を送る: 本文を貼り付け（--paste。本文中の改行を Enter にしない）→ 0.5秒待つ → Enter。
    /// force: 質問・確認の画面が開いていても送る（その画面への回答として、画面ではっきり確定したときだけ使う）。
    /// force でないときは、送っている途中に許可の確認が出ても承認しないよう、Enter も force しない。
    /// 時間がかかるので、画面の外の処理から呼ぶこと。
    public static func sendMessage(to agent: Agent, text: String, force: Bool = false) throws {
        var args = ["send", "--paste", "--workspace", agent.workspaceRef, "--surface", agent.surfaceRef]
        if force { args.append("--force") }
        _ = try Cmux.run(args + ["--", text])
        Thread.sleep(forTimeInterval: 0.5)
        try sendKey(to: agent, key: "enter", force: force)
    }

    /// キーを送る（例: "enter"、"escape"、"up"）。force は sendMessage と同じ。
    public static func sendKey(to agent: Agent, key: String, force: Bool = false) throws {
        var args = ["send-key", "--workspace", agent.workspaceRef, "--surface", agent.surfaceRef]
        if force { args.append("--force") }
        _ = try Cmux.run(args + [key])
    }

    /// cmux でそのペインを手前に出す
    public static func focus(_ agent: Agent) throws {
        _ = try Cmux.run(["select-workspace", "--workspace", agent.workspaceRef])
        _ = try Cmux.run(["focus-pane", "--pane", agent.paneRef, "--workspace", agent.workspaceRef])
    }

    /// ワークスペースを、中のペイン（Claude・Codex など）ごと閉じる。動いているプロセスも終わる。元に戻せないので、画面で確認してから呼ぶこと。
    /// workspaceId: ワークスペースの UUID（Pair.id・Agent.workspaceId と同じ値）。ref や番号は、閉じたあとに
    /// 別のワークスペースに振り直されるかが未確認なので受け付けない。
    /// 閉じたあと tree から消えたことを確かめる。1回目で消えないことがあった（古い版 actions.py:111）ので、残っていればもう1回だけ閉じる。
    /// 失敗は CmuxError（決まった文だけ）。消えたことを確かめられないときは workspaceStillOpen。時間がかかるので、画面の外の処理から呼ぶこと。
    public static func closeWorkspace(_ workspaceId: String) throws {
        guard UUID(uuidString: workspaceId) != nil else { throw CmuxError.workspaceStillOpen(workspaceId) }
        for attempt in 0..<2 {
            // --force: 中でプロセス（Claude・Codex など）が動いていると、cmux は confirmation_required で断る（257番で確かめた）。
            // 確認は画面の確認の窓で済ませているので、ここでは cmux 側の確認を省く
            do {
                _ = try Cmux.run(["close-workspace", "--force", "--workspace", workspaceId])
            } catch {
                // 2回目は、1回目が遅れて効いて、もう無いために失敗することがある。そのときは閉じたものとする
                if attempt > 0, (try? workspaceExists(workspaceId)) == false { return }
                throw error
            }
            for _ in 0..<10 {
                if try !workspaceExists(workspaceId) { return }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        throw CmuxError.workspaceStillOpen(workspaceId)
    }

    /// tree にその UUID のワークスペースがあるか。読めないとき・形が欠けているとき（窓に workspaces が無い、
    /// ワークスペースに id が無い）は、閉じたことにしない（258番 Codex 指摘2）
    static func workspaceExists(_ workspaceId: String) throws -> Bool {
        let text: String
        do { text = try Cmux.run(["tree", "--all", "--json", "--id-format", "both"]) } catch {
            throw CmuxError.workspaceStillOpen(workspaceId)
        }
        guard let tree = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let windows = tree["windows"] as? [[String: Any]] else { throw CmuxError.workspaceStillOpen(workspaceId) }
        var ids: [String] = []
        for window in windows {
            guard let workspaces = window["workspaces"] as? [[String: Any]] else { throw CmuxError.workspaceStillOpen(workspaceId) }
            for workspace in workspaces {
                guard let id = workspace["id"] as? String, !id.isEmpty else { throw CmuxError.workspaceStillOpen(workspaceId) }
                ids.append(id)
            }
        }
        return ids.contains { $0.caseInsensitiveCompare(workspaceId) == .orderedSame }
    }
}
