import Foundation

/// 子プロセスを動かし、1行1つの JSON を読み書きする共通の部品（ClaudeConnection・CodexConnection が使う）。
/// 中身は 170番で確かめた ClaudeConnection の作りを移したもの（171〜173番の指摘を反映済み）。
///
/// 順番の決まり:
/// - 状態を変えること・届いた行を渡すことは、すべて `queue` の列で1つずつ行う。使う側も、自分の状態はこの列の中でだけ触る
/// - 書き込みは `writer` の列で行う。書き込みごとに期限の時刻を1つ決め、書き始める直前に「まだ送ってよいか・期限内か」を確かめる
/// - 期限切れ・失敗したら、つなぎを止める。書き始めたあとで結果が分からないときも、送っていないとは決めず、止めて再送しない
/// - 終わりは「標準出力が閉じた」と「プロセスが終わった」の両方がそろってから。そろわなければ期限で終わりにする
/// - 送る本文・届いた本文・標準エラーは、エラーの文にも記録にも使わない
final class LineProcess: @unchecked Sendable {
    static let writeTimeout: TimeInterval = 5
    static let outputGrace: TimeInterval = 3
    static let stopGrace: TimeInterval = 5
    /// 終わる合図（SIGTERM）に応じないとき、強く止める（SIGKILL）までの時間
    static let killGrace: TimeInterval = 3

    /// 本物のコマンドの場所。cmux の中継（cmux-cli-shims）は除く
    static func find(_ name: String, knownPaths: [String]) -> String? {
        let fromPath = childPath(ProcessInfo.processInfo.environment["PATH"]).split(separator: ":").map { "\($0)/\(name)" }
        return (knownPaths + fromPath).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// ログインシェルの PATH。Finder から開くと PATH が短く、子が git や brew の道具を見つけられないため、1回だけ読む。
    /// .zprofile が文字を出すことがあるので、最後の行だけを使う。読めなければ nil
    static let loginPath: String? = {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        guard let out = try? runProcess(shell, ["-l", "-c", "printf '\\n%s' \"$PATH\""], timeout: 3),
              let last = out.split(separator: "\n").last.map(String.init), last.contains("/") else { return nil }
        return last
    }()

    /// 子に渡す PATH: 今の PATH・ログインシェルの PATH・よく使う場所を、重なりなく並べる。cmux の中継は除く
    static func childPath(_ current: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", home + "/.local/bin",
                     "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        let all = (current ?? "").split(separator: ":").map(String.init)
            + (loginPath ?? "").split(separator: ":").map(String.init) + extra
        return all.filter { !$0.isEmpty && !$0.contains("cmux-cli-shims") && seen.insert($0).inserted }.joined(separator: ":")
    }

    /// 状態の列。使う側も、自分の状態をこの列の中でだけ触る
    let queue: DispatchQueue
    private let writer: DispatchQueue

    /// 1行届いたとき（queue の列の中で呼ぶ）
    var onLine: ((Data) -> Void)?
    /// 終わったとき。1回だけ（queue の列の中で呼ぶ）
    var onFinish: ((String) -> Void)?

    // ここから下は queue の列の中でだけ触る
    /// 送ってよいか。止める・失敗・終わりで、すぐ false にする
    private(set) var accepting = false
    private(set) var finished = false
    private(set) var stderrCount = 0
    private var process: Process?
    private var stdin: FileHandle?
    private var exited = false
    /// 子を起動している途中（run を呼んでから process に記録するまで）。この間は、まだ終わっていないとみなす（293番 必須）
    private var launching = false
    private var outputClosed = false
    private var shuttingDown = false
    /// 止めるよう頼まれた。起動の途中で頼まれたときも、起動し終えたらすぐ止める
    private var stopRequested = false
    private var endReason = ""
    private var failure: String?
    private var buffer = Data()

    init(label: String) {
        queue = DispatchQueue(label: "\(label).state")
        writer = DispatchQueue(label: "\(label).writer")
    }

    /// 起動する。CMUX_ で始まる環境変数と、PATH の cmux の中継は渡さない
    /// environment: 足す環境変数（直接の組の ID など）。秘密は入れない
    func start(executable: String, arguments: [String], folder: URL, environment: [String: String] = [:]) throws {
        // 閉じた pipe に書いたときにアプリが落ちないようにする（書き込みはエラーになる）
        signal(SIGPIPE, SIG_IGN)
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CMUX_") }
        env["PATH"] = Self.childPath(env["PATH"])
        env.merge(environment) { _, new in new }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = env
        let input = Pipe(), output = Pipe(), error = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            self?.queue.async { self?.processExited(status: status) }
        }
        // 起動する前に止めるよう頼まれていたら、起動しない
        // 止めるよう頼まれていないかの確かめと「起動している途中」の印は、同じ列の中で行う（取り消し・失敗・本当の終わりを分ける）
        if queue.sync(execute: { () -> Bool in
            if stopRequested { return true }
            launching = true
            return false
        }) { throw ConnectionError.notRunning }
        do { try process.run() } catch {
            queue.sync { launching = false }
            throw ConnectionError.launchFailed
        }
        let stoppedWhileStarting: Bool = queue.sync {
            launching = false
            self.process = process
            stdin = input.fileHandleForWriting
            accepting = !stopRequested
            return stopRequested
        }

        // 読む処理は専用のスレッド。読んだものは queue の列に並べる（画面の更新や答え待ちで止めない）
        let out = output.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            while true {
                let chunk = out.availableData
                if chunk.isEmpty { break }
                self?.queue.async { self?.consume(chunk) }
            }
            self?.queue.async { self?.outputDidClose() }
        }
        // 起動の途中で止めるよう頼まれた: 子は動き出したので、ふつうの止め方で止める（何もせずに残さない）
        if stoppedWhileStarting { stop() }
        let err = error.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            while true {
                let chunk = err.availableData
                if chunk.isEmpty { break }
                let n = chunk.count
                self?.queue.async { self?.stderrCount += n }
            }
        }
    }

    /// 1行を書く（queue の列の外から呼ぶ）。
    /// valid は書き始める直前に queue の列の中で呼ぶ。止めた・valid が false なら書かずに skipError を投げる（答えなら staleRequest）
    func write(_ object: [String: Any], skipError: ConnectionError = .notRunning,
               valid: @escaping () -> Bool = { true }) throws {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { throw ConnectionError.writeFailed }
        data.append(0x0A)
        guard let handle = queue.sync(execute: { accepting ? stdin : nil }) else { throw ConnectionError.notRunning }
        /// ok は writer の列で書き、待ち終えてから読む。skipped・expired・abandoned は queue の列の中でだけ触る
        /// started は書き始めたか（queue の列の中でだけ触る）。書き始めたあとの失敗は、届いたか分からない（203番 必須1）
        final class Outcome: @unchecked Sendable {
            var ok = false; var skipped = false; var expired = false; var abandoned = false; var started = false
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        // 待つ側と書く側で同じ期限の時刻を使う。書く側は、待つ側の印より先に時刻で判断できる
        let deadline = DispatchTime.now() + Self.writeTimeout
        writer.async { [self] in
            let go: Bool = queue.sync {
                if DispatchTime.now() >= deadline { outcome.expired = true }
                guard accepting, !outcome.abandoned, !outcome.expired, valid() else { outcome.skipped = true; return false }
                outcome.started = true
                return true
            }
            if go { do { try handle.write(contentsOf: data); outcome.ok = true } catch {} }
            done.signal()
        }
        if done.wait(timeout: deadline) == .timedOut {
            let started: Bool = queue.sync { outcome.abandoned = true; fail("書き込みが期限切れ"); return outcome.started }
            throw started ? ConnectionError.writeUnconfirmed : ConnectionError.writeFailed
        }
        if queue.sync(execute: { outcome.expired }) {
            queue.sync { fail("書き込みが期限切れ") }
            throw ConnectionError.writeFailed
        }
        if queue.sync(execute: { outcome.skipped }) {
            throw skipError
        }
        if !outcome.ok {
            // ここに来るのは書き始めたあと（一部は相手に届いたかもしれない）
            queue.sync { fail("書き込めなかった") }
            throw ConnectionError.writeUnconfirmed
        }
    }

    /// 送るのをすぐやめ、入力を閉じて終わらせる。5秒たっても終わらなければ止める。書き込みが詰まっていても待たない（queue の列の外から呼ぶ）
    func stop() {
        let (process, handle): (Process?, FileHandle?) = queue.sync {
            stopRequested = true
            accepting = false
            let result = (self.process, stdin)
            stdin = nil
            return result
        }
        // 入力を閉じるのは書き込みの列で（書いている途中で閉じない）。列で待っていた書き込みは accepting を見て書かない
        writer.async { try? handle?.close() }
        guard process != nil else { return }
        queue.asyncAfter(deadline: .now() + Self.stopGrace) { [weak self] in
            guard let self, !self.finished, !self.exited else { return }
            self.shutDown()
        }
    }

    /// 子が終わる（または、起動していない・終わりにした）まで待つ。期限内に終われば true（queue の列の外から呼ぶ）。
    /// 開き直すとき、前の子が会話を握ったまま新しい子が続きから開くと断られるため（251番）
    func waitUntilGone(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while true {
            if queue.sync(execute: { (process == nil && !launching) || exited || finished }) { return true }
            if Date() >= end { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// 止めてから終わりを待つときの期限（入力を閉じる → 止める合図 → 強く止める、まで）
    static var goneTimeout: TimeInterval { stopGrace + killGrace + 1 }

    /// つなぎを止める（知らない要求・同じ要求 ID・書き込めないなど）。終わりは、ふつうの終わりと同じ道を通る（queue の列の中で呼ぶ）
    func fail(_ reason: String) {
        guard !finished else { return }
        if failure == nil { failure = reason }
        accepting = false
        shutDown()
    }

    /// 起動できなかったとき、終わりの知らせだけ出す（queue の列の外から呼ぶ）
    func finishWithoutProcess(_ reason: String) {
        queue.sync {
            endReason = reason
            finish()
        }
    }

    // MARK: - queue の列の中

    /// 子を止める。終わる合図に応じなければ強く止める。それでも終わりがそろわなければ、期限で終わりにする
    private func shutDown() {
        guard !shuttingDown, !finished else { return }
        shuttingDown = true
        accepting = false
        guard let process else { finish(); return }
        if process.isRunning { process.terminate() }
        queue.asyncAfter(deadline: .now() + Self.killGrace) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        queue.asyncAfter(deadline: .now() + Self.killGrace + Self.outputGrace + 1) { [weak self] in
            guard let self, !self.finished else { return }
            if self.endReason.isEmpty { self.endReason = "止まらなかった" }
            self.finish()
        }
    }

    private func processExited(status: Int32) {
        exited = true
        accepting = false
        endReason = "終了コード \(status)"
        if outputClosed { finish() }
        queue.asyncAfter(deadline: .now() + Self.outputGrace) { [weak self] in
            guard let self, !self.finished else { return }
            self.endReason += "（出力の残りを待ちきれなかった）"
            self.finish()
        }
    }

    private func outputDidClose() {
        if !buffer.isEmpty { onLine?(buffer); buffer.removeAll() }
        outputClosed = true
        if exited { finish(); return }
        // 出力だけが先に閉じた。受け取れないので、送るのはすぐ止める。ふつうの終わりなら少し後に終了の知らせが来る
        accepting = false
        queue.asyncAfter(deadline: .now() + Self.outputGrace) { [weak self] in
            guard let self, !self.finished, !self.exited else { return }
            self.fail("出力が閉じた")
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        accepting = false
        onFinish?(failure.map { "\($0)・\(endReason)" } ?? endReason)
    }

    /// 行の途中で分かれて届いても、改行までためてから渡す
    private func consume(_ chunk: Data) {
        guard !finished else { return }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            onLine?(Data(line))
            if finished { return }
        }
        // 読み終えたら、ためておいた場所を手放す（大きな行を読んだあとも、その大きさのまま持ち続けないため）
        if buffer.isEmpty { buffer = Data() }
    }
}
