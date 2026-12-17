import Foundation

/// アプリの中からのアップデート（歯車メニューの「アップデート」）。README「更新と再開」の手順を、アプリが代わりに行う。
/// 1. リポジトリの写しで `git fetch` して、追いかける先（upstream）に新しい変更があるかを数える（check）
/// 2. `git pull --ff-only` → `scripts/build-app.sh` で組み立て → zip にまとめる（prepare。アプリは動いたまま）
/// 3. アプリが閉じたあと、`scripts/setup.sh --app-zip <zip> --replace-app` で入れ替えて開き直す（launchSwap）。
///    入れ替えは setup.sh に任せる（失敗しても前の版を残す）。結果は resultFile に書き、次の起動で見せる（takeResult）
/// - リポジトリの場所は scripts/setup.sh が kitPathFile に書く。無ければ人に選んでもらい、remember で書く
/// - 画面に出す文は決まった文だけ。コマンドの出力は logFile にだけ書く
/// - 子・ファイルを待つので、画面の外（Task.detached など）で呼ぶ
public enum AppUpdate {
    /// アプリの名前（scripts/setup.sh の APP_NAME と同じ）
    public static let appName = "Agent Dashboard.app"

    static var baseFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/agent-dashboard")
    }
    /// リポジトリの写しの場所（1行。scripts/setup.sh の KIT_PATH_FILE と同じ）
    public static var kitPathFile: URL { baseFolder.appendingPathComponent("kit-path") }
    /// 入れ替えの結果（setup.sh の終了コード、または timeout）
    public static var resultFile: URL { baseFolder.appendingPathComponent("update-result") }
    /// 組み立て・入れ替えの出力
    public static var logFile: URL { baseFolder.appendingPathComponent("update.log") }

    // MARK: - リポジトリの場所

    /// アップデートに使えるリポジトリの写しか（setup.sh・build-app.sh があり、git の写しである）
    public static func isKit(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.isReadableFile(atPath: folder.appendingPathComponent("scripts/setup.sh").path)
            && fm.isReadableFile(atPath: folder.appendingPathComponent("scripts/build-app.sh").path)
            && fm.fileExists(atPath: folder.appendingPathComponent(".git").path)
    }

    /// 記録したリポジトリの写し。無い・読めない・使えない写しなら nil
    public static func savedKit(file: URL = kitPathFile) -> URL? {
        guard let data = FileManager.default.contents(atPath: file.path),
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first
                .map({ $0.trimmingCharacters(in: .whitespaces) }),
              line.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: line, isDirectory: true)
        return isKit(url) ? url : nil
    }

    /// リポジトリの写しの場所を記録する（人が選んだとき）
    public static func remember(kit: URL, file: URL = kitPathFile) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((kit.standardizedFileURL.path + "\n").utf8).write(to: file, options: .atomic)
    }

    // MARK: - 新しい版の確かめ

    public enum Status: Sendable, Equatable {
        case upToDate(branch: String)
        case available(branch: String, count: Int)
        /// 確かめられなかった（文は決まった文）
        case failed(String)
    }

    static var git: String? {
        LineProcess.find("git", knownPaths: ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"])
    }

    /// 子に渡す環境。CMUX_ で始まるものは渡さない。git がパスワードを聞いて止まらないようにする
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CMUX_") }
        env["PATH"] = LineProcess.childPath(env["PATH"])
        env["GIT_TERMINAL_PROMPT"] = "0"
        return env
    }

    /// 今のブランチが追いかける先に、取り込める新しい変更があるか。fetch: false なら git fetch しない（試し用）
    public static func check(kit: URL, fetch: Bool = true) -> Status {
        guard let git else { return .failed("git が見つかりません") }
        let env = environment()
        func run(_ args: [String], timeout: TimeInterval = 10) throws -> String {
            try runProcess(git, ["-C", kit.path] + args, timeout: timeout, environment: env)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let branch = try? run(["symbolic-ref", "--short", "-q", "HEAD"]), !branch.isEmpty else {
            return .failed("リポジトリの写しが、ブランチの上にありません")
        }
        guard (try? run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])) != nil else {
            return .failed("今のブランチに、追いかける先（upstream）がありません")
        }
        if fetch {
            do { _ = try run(["fetch", "--quiet"], timeout: 60) } catch {
                return .failed("新しい版を確かめられませんでした（git fetch に失敗しました）")
            }
        }
        guard let text = try? run(["rev-list", "--count", "HEAD..@{u}"]), let count = Int(text) else {
            return .failed("新しい変更の数を数えられませんでした")
        }
        return count > 0 ? .available(branch: branch, count: count) : .upToDate(branch: branch)
    }

    // MARK: - 取り込みと組み立て（アプリは動いたまま）

    public enum PrepareError: Error, Sendable, Equatable, CustomStringConvertible {
        case noGit
        case pullFailed
        case buildFailed
        case packFailed

        public var description: String {
            switch self {
            case .noGit: return "git が見つかりません"
            case .pullFailed: return "新しい変更を取り込めませんでした（git pull --ff-only に失敗しました）"
            case .buildFailed: return "アプリを組み立てられませんでした（scripts/build-app.sh に失敗しました）"
            case .packFailed: return "組み立てたアプリを zip にまとめられませんでした"
            }
        }
    }

    /// git pull --ff-only → scripts/build-app.sh → zip。できた zip の場所を返す（一時フォルダの中）。
    /// 出力は log に書く（前の記録は消す）。build: 組み立てるコマンド（試しで差し替える。既定は scripts/build-app.sh）
    public static func prepare(kit: URL, log: URL = logFile, build: [String]? = nil,
                               buildTimeout: TimeInterval = 3600) throws -> URL {
        guard let git else { throw PrepareError.noGit }
        let env = environment()
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard runLogged(git, ["-C", kit.path, "pull", "--ff-only"], folder: kit, environment: env, log: log,
                        timeout: 120) == 0 else { throw PrepareError.pullFailed }
        let command = build ?? ["/bin/bash", kit.appendingPathComponent("scripts/build-app.sh").path]
        guard let tool = command.first,
              runLogged(tool, Array(command.dropFirst()), folder: kit, environment: env, log: log,
                        timeout: buildTimeout) == 0 else { throw PrepareError.buildFailed }
        let built = kit.appendingPathComponent(appName)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("agent-dashboard-update-\(UUID().uuidString.prefix(8))")
        let zip = work.appendingPathComponent("AgentDashboard.zip")
        do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            throw PrepareError.packFailed
        }
        // README の「別の Mac に渡す」と同じまとめ方（scripts/setup.sh --app-zip が読む形）
        guard runLogged("/usr/bin/ditto", ["-c", "-k", "--keepParent", built.path, zip.path], folder: kit,
                        environment: env, log: log, timeout: 300) == 0 else {
            try? FileManager.default.removeItem(at: work)
            throw PrepareError.packFailed
        }
        return zip
    }

    /// 出力を log の後ろに書きながら動かして待つ。終了コードを返す。起動できない・時間切れなら nil（時間切れは止める）
    static func runLogged(_ path: String, _ args: [String], folder: URL, environment: [String: String], log: URL,
                          timeout: TimeInterval) -> Int32? {
        guard let handle = try? FileHandle(forWritingTo: log) else { return nil }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("$ \(([path] + args).joined(separator: " "))\n".utf8))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.currentDirectoryURL = folder
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            // 包みの bash だけでなく、swift build などの子孫も止め、終わるのを待ってから返す（時間切れの組み立てが残って次と重ならないように）
            stopTree(process.processIdentifier, exited: exited)
            return nil
        }
        return process.terminationStatus
    }

    /// root とその子孫を止める。SIGTERM → 最大 10 秒待つ → 残っていれば SIGKILL → root の終わりを待つ
    static func stopTree(_ root: Int32, exited: DispatchSemaphore) {
        func tree() -> [Int32] {
            var all: [Int32] = []
            var queue = [root]
            while let pid = queue.popLast() {
                all.append(pid)
                let children = (try? runProcess("/usr/bin/pgrep", ["-P", String(pid)], timeout: 5))?
                    .split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) } ?? []
                queue.append(contentsOf: children)
            }
            return all
        }
        let first = tree()
        // 子から先に止める（包みが先に終わると、子が親を失って探せなくなる）
        for pid in first.reversed() { kill(pid, SIGTERM) }
        if exited.wait(timeout: .now() + 10) == .timedOut {
            for pid in (tree() + first).reversed() { kill(pid, SIGKILL) }
            _ = exited.wait(timeout: .now() + 5)
        }
    }

    // MARK: - 入れ替え（アプリが閉じたあと）

    public enum SwapError: Error, Sendable, Equatable, CustomStringConvertible {
        /// 動いているアプリの名前が scripts/setup.sh の置き先と違う
        case unexpectedAppName
        /// 動いているアプリが、リポジトリの写しの中にある（組み立てで消える場所）
        case appInsideKit
        case launchFailed

        public var description: String {
            switch self {
            case .unexpectedAppName: return "このアプリの名前が「\(AppUpdate.appName)」ではないので、入れ替えられません"
            case .appInsideKit: return "このアプリはリポジトリの写しの中から動いているので、入れ替えられません。/Applications に置いたアプリから行ってください"
            case .launchFailed: return "入れ替える係を動かせませんでした"
            }
        }
    }

    /// 入れ替えてよい場所で動いているかを確かめる（launchSwap の前に、画面からも使う）
    public static func swapProblem(kit: URL, app: URL) -> SwapError? {
        if app.lastPathComponent != appName { return .unexpectedAppName }
        let kitPath = kit.standardizedFileURL.resolvingSymlinksInPath().path
        let appPath = app.standardizedFileURL.resolvingSymlinksInPath().path
        if appPath == kitPath || appPath.hasPrefix(kitPath + "/") { return .appInsideKit }
        return nil
    }

    /// 入れ替える係。アプリと切り離して動かし、アプリが終わっても残る。
    /// pid が終わるのを最大 120 秒待つ（終わらなければ入れ替えない）→ setup.sh --app-zip --replace-app → 結果を書く → zip を消す → 開き直す
    static let swapScript = #"""
    pid="$1"; kit="$2"; zip="$3"; app="$4"; result="$5"; log="$6"
    (
      trap '' HUP
      i=0
      while kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -gt 240 ]; then echo timeout > "$result"; rm -rf "$(dirname "$zip")"; exit 0; fi
        sleep 0.5
      done
      AGENT_DASHBOARD_APPS_DIR="$(dirname "$app")" /bin/bash "$kit/scripts/setup.sh" --app-zip "$zip" --replace-app >> "$log" 2>&1
      echo "$?" > "$result"
      rm -rf "$(dirname "$zip")"
      /usr/bin/open "$app"
    ) < /dev/null > /dev/null 2>&1 &
    """#

    /// 入れ替える係を動かす。呼んだあと、アプリを閉じる（係は pid が終わるのを待つ）
    public static func launchSwap(kit: URL, zip: URL, app: URL, pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                                  result: URL = resultFile, log: URL = logFile) throws {
        if let problem = swapProblem(kit: kit, app: app) { throw problem }
        try? FileManager.default.removeItem(at: result)
        do {
            _ = try runProcess("/bin/bash", ["-c", swapScript, "agent-dashboard-update", String(pid), kit.path, zip.path,
                                             app.path, result.path, log.path], timeout: 5, environment: environment())
        } catch { throw SwapError.launchFailed }
    }

    // MARK: - 前回の入れ替えの結果

    public enum Outcome: Sendable, Equatable {
        case replaced
        /// 入れ替えたが、置かなかった台本がある（setup.sh の終了コード 6）
        case replacedWithNote
        case notReplaced(String)
    }

    /// 前回の入れ替えの結果を読み、消す（1回だけ見せる）。無ければ nil
    public static func takeResult(file: URL = resultFile) -> Outcome? {
        guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
        try? FileManager.default.removeItem(at: file)
        switch String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "0": return .replaced
        case "6": return .replacedWithNote
        case "timeout": return .notReplaced("アプリが閉じなかったので、入れ替えていません")
        case "1": return .notReplaced("足りないものがあったので、入れ替えていません")
        case "4": return .notReplaced("アプリが動いたままだったので、入れ替えていません")
        case let code: return .notReplaced("入れ替えに失敗しました（終了コード \(code)）。前の版のままです")
        }
    }
}
