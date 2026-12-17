import Foundation

/// 初回のセットアップ画面（別の Mac で起動するまでの案内）の、確かめと台本の配置。画面を持たない。
/// - 確かめは SETUP-FOR-AI.md の 2 番・scripts/setup.sh の 1 番と同じものを、アプリの中で行う
/// - ログインの確かめは終了コードだけを見る。出力は読まない・出さない（アカウントの情報が出ることがある）
/// - 足りないものを入れる・ログインするのは、ユーザーさん本人。ここでは何も入れない
/// - 子・ファイルを待つので、画面の外（Task.detached など）で呼ぶ
public enum Onboarding {
    /// 子が使う台本（scripts/agent-scripts/ と同じ名前。scripts/setup.sh の SCRIPTS と合わせる）
    public static let scriptNames = ["notify.sh", "set-task.sh", "board.sh", "deliver.sh", "plan.sh", "tag.sh", "watch-pr.sh", "roadmap.sh", "device.sh"]
    /// 台本の置き先（scripts/setup.sh の SCRIPTS_DEST と同じ）
    public static var scriptsDestination: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/agent-dashboard/scripts")
    }
    /// アプリに入れた台本の場所（scripts/build-app.sh が Contents/Resources/agent-scripts/ に入れる）。
    /// swift run などで、アプリの形でないときは nil
    public static var bundledScripts: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("agent-scripts"),
              scriptNames.allSatisfy({ FileManager.default.isReadableFile(atPath: url.appendingPathComponent($0).path) })
        else { return nil }
        return url
    }

    public enum Need: Sendable, Equatable {
        /// 無いと直接のワークスペースが動かない
        case required
        /// 一部の機能だけが使う
        case optional
        /// Claude Code・Codex CLI。どちらか1つがそろえばよい（両方は要らない）
        case oneOfAgents
    }

    public enum State: Sendable, Equatable {
        case ok
        /// 入っていない
        case missing
        /// 入っているが、ログインしていない
        case notLoggedIn
        /// 確かめられなかった（時間切れ・起動できない）
        case unknown
        /// 台本: 置いていない・中身が違う（アプリから置ける）
        case notPlaced
        /// 台本: 置き先がリンクで、中身が違う（アプリはリンクもリンク先も触らない）
        case linkDiffers
    }

    /// 画面の1行。文はすべて決まった文（コマンドの出力・エラーの生の文は入れない）
    public struct Check: Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
        /// 何に使うか
        public let purpose: String
        public let need: Need
        public let state: State
        /// どうすればよいか（ok のときは nil）
        public let fix: String?
        /// ターミナルで打つコマンド（写せるように出す。無ければ nil）
        public let command: String?

        public init(id: String, title: String, purpose: String, need: Need, state: State, fix: String?, command: String?) {
            self.id = id
            self.title = title
            self.purpose = purpose
            self.need = need
            self.state = state
            self.fix = fix
            self.command = command
        }
    }

    // MARK: - 確かめ

    static let jqPaths = ["/opt/homebrew/bin/jq", "/usr/local/bin/jq", "/usr/bin/jq"]
    static let python3Paths = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
    static let loginTimeout: TimeInterval = 15

    /// すべてを確かめる。並びは画面に出す順
    public static func checkAll(bundledScripts: URL? = Onboarding.bundledScripts,
                                destination: URL = Onboarding.scriptsDestination) -> [Check] {
        agentChecks(
            claude: agentCheck(id: "claude", title: "Claude Code", executable: ClaudeConnection.findExecutable(),
                               statusArgs: ["auth", "status"], loginCommand: "claude",
                               loginFix: "ターミナルで claude を起動して、ログインしてください。"),
            codex: agentCheck(id: "codex", title: "Codex CLI", executable: CodexConnection.findExecutable(),
                              statusArgs: ["login", "status"], loginCommand: "codex login",
                              loginFix: "ターミナルで codex login をして、ログインしてください。"))
        + [
            jqCheck(),
            python3Check(),
            scriptsCheck(source: bundledScripts, destination: destination),
            ghCheck(),
        ]
    }

    /// 必須のものがすべて ok で、Claude Code・Codex CLI のどちらか1つが ok か
    public static func requiredReady(_ checks: [Check]) -> Bool {
        checks.allSatisfy { $0.need != .required || $0.state == .ok } && agentsReady(checks)
    }

    /// Claude Code・Codex CLI のどちらか1つが ok か（その行が無ければ、問わない）
    public static func agentsReady(_ checks: [Check]) -> Bool {
        let agents = checks.filter { $0.need == .oneOfAgents }
        return agents.isEmpty || agents.contains { $0.state == .ok }
    }

    /// 片方が ok なら、もう片方の「どうすればよいか」を、無くても動くと分かる文にする。
    /// Claude Code が無いときは、AI の許可の判断（PermissionJudge。claude -p を使う）も動かないので、そう書く。試しから使うので public
    public static func agentChecks(claude: Check, codex: Check) -> [Check] {
        func note(_ check: Check, other: Check, extra: String) -> Check {
            guard check.state != .ok, other.state == .ok else { return check }
            let head = "\(other.title) だけで動かせます（\(check.title) の人はワークスペースに入れられません）。" + extra
            return Check(id: check.id, title: check.title, purpose: check.purpose, need: check.need, state: check.state,
                         fix: head + "使うときは: " + (check.fix ?? ""), command: check.command)
        }
        return [
            note(claude, other: codex, extra: "AI による許可の判断（claude -p）も使わないので、許可の求めはすべて人に回ります。"),
            note(codex, other: claude, extra: ""),
        ]
    }

    /// ワークスペースの人に選べる種類（子の場所が見つかるもの）。ふりの子（AGENT_DASHBOARD_MOCK_CLAUDE・_CODEX）が
    /// 指定されていれば、それも入っている扱い（DirectSource.Factory.live と同じ読み方）。ログインまでは見ない。
    /// 場所を探すので、画面の外で呼ぶ
    public static func installedKinds(environment: [String: String] = ProcessInfo.processInfo.environment,
                                      claude: () -> String? = ClaudeConnection.findExecutable,
                                      codex: () -> String? = CodexConnection.findExecutable) -> Set<AgentKind> {
        func mock(_ key: String) -> Bool { !(environment[key] ?? "").isEmpty }
        var kinds: Set<AgentKind> = []
        if mock("AGENT_DASHBOARD_MOCK_CLAUDE") || claude() != nil { kinds.insert(.claude) }
        if mock("AGENT_DASHBOARD_MOCK_CODEX") || codex() != nil { kinds.insert(.codex) }
        return kinds
    }

    static func agentCheck(id: String, title: String, executable: String?, statusArgs: [String],
                           loginCommand: String, loginFix: String) -> Check {
        let purpose = "直接のワークスペースで、アプリが子として動かす（Claude Code・Codex CLI のどちらか1つあればよい）"
        guard let executable else {
            return Check(id: id, title: title, purpose: purpose, need: .oneOfAgents, state: .missing,
                         fix: "\(title) が見つかりません。公式の手順で入れてから、もう一度確かめてください。", command: nil)
        }
        switch loginStatus(executable, statusArgs) {
        case .ok:
            return Check(id: id, title: title, purpose: purpose, need: .oneOfAgents, state: .ok, fix: nil, command: nil)
        case .notLoggedIn:
            return Check(id: id, title: title, purpose: purpose, need: .oneOfAgents, state: .notLoggedIn,
                         fix: "\(([id] + statusArgs).joined(separator: " ")) が「ログインしていない」と答えました。" + loginFix,
                         command: loginCommand)
        default:
            return Check(id: id, title: title, purpose: purpose, need: .oneOfAgents, state: .unknown,
                         fix: "ログインしているか確かめられませんでした。ターミナルで \(([id] + statusArgs).joined(separator: " ")) を試してください。",
                         command: nil)
        }
    }

    static func jqCheck() -> Check {
        let purpose = "取り次ぎの台本（notify.sh・board.sh・deliver.sh）が使う"
        if LineProcess.find("jq", knownPaths: jqPaths) != nil {
            return Check(id: "jq", title: "jq", purpose: purpose, need: .required, state: .ok, fix: nil, command: nil)
        }
        return Check(id: "jq", title: "jq", purpose: purpose, need: .required, state: .missing,
                     fix: "jq を入れてください（Homebrew があれば、下のコマンドで入ります）。", command: "brew install jq")
    }

    /// /usr/bin/python3 は、コマンドラインツールが無いと「入れる画面」を出すだけのことがあるので、そのときは動かさない（scripts/setup.sh と同じ）
    static func python3Check() -> Check {
        let purpose = "作業の一言の台本（set-task.sh）が使う"
        let fix = "コマンドラインツールを入れてください。"
        let found = LineProcess.find("python3", knownPaths: python3Paths)
        let usable: Bool
        if let found, found != "/usr/bin/python3" {
            usable = true
        } else if found == "/usr/bin/python3" {
            usable = (try? runProcess("/usr/bin/xcode-select", ["-p"], timeout: 5)) != nil
        } else {
            usable = false
        }
        if usable {
            return Check(id: "python3", title: "python3", purpose: purpose, need: .required, state: .ok, fix: nil, command: nil)
        }
        return Check(id: "python3", title: "python3", purpose: purpose, need: .required, state: .missing,
                     fix: fix, command: "xcode-select --install")
    }

    static func ghCheck() -> Check {
        let purpose = "「問題報告」「要望」「残りの作業」が使う（無くても直接のワークスペースは動く）"
        guard let gh = Feedback.findGh() else {
            return Check(id: "gh", title: "GitHub CLI（gh）", purpose: purpose, need: .optional, state: .missing,
                         fix: "使うときは gh を入れて、ログインしてください。", command: "brew install gh")
        }
        switch loginStatus(gh, ["auth", "status"]) {
        case .ok:
            return Check(id: "gh", title: "GitHub CLI（gh）", purpose: purpose, need: .optional, state: .ok, fix: nil, command: nil)
        case .notLoggedIn:
            return Check(id: "gh", title: "GitHub CLI（gh）", purpose: purpose, need: .optional, state: .notLoggedIn,
                         fix: "使うときは、ターミナルで gh auth login をしてください。", command: "gh auth login")
        default:
            return Check(id: "gh", title: "GitHub CLI（gh）", purpose: purpose, need: .optional, state: .unknown,
                         fix: "ログインしているか確かめられませんでした。ターミナルで gh auth status を試してください。", command: nil)
        }
    }

    enum LoginStatus { case ok, notLoggedIn, unknown }

    /// 終了コードだけを見る。出力は捨てる。子は Finder から開いたときも道具を見つけられるよう、子に渡す PATH で動かす
    static func loginStatus(_ executable: String, _ args: [String]) -> LoginStatus {
        let path = LineProcess.childPath(ProcessInfo.processInfo.environment["PATH"])
        do {
            _ = try runProcess("/usr/bin/env", ["PATH=" + path, executable] + args, timeout: loginTimeout)
            return .ok
        } catch let error as CmuxError {
            // 終了コードが 0 以外で終わったときだけ「ログインしていない」。時間切れ・起動できないなどは分からない
            if case .failed = error { return .notLoggedIn }
            return .unknown
        } catch {
            return .unknown
        }
    }

    // MARK: - 台本

    /// 台本1つの置き具合
    public enum ScriptState: Sendable, Equatable {
        case same
        case absent
        case differs
        /// 置き先がリンク（中身が同じなら same になる）
        case linkDiffers
    }

    public static func scriptState(source: URL, destination: URL) -> ScriptState {
        let fm = FileManager.default
        let isLink = (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
        // contents(atPath:) はリンクをたどって中身を読む（scripts/setup.sh の cmp と同じ比べ方）
        if let want = fm.contents(atPath: source.path), let have = fm.contents(atPath: destination.path), want == have {
            return .same
        }
        if isLink { return .linkDiffers }
        return fm.fileExists(atPath: destination.path) ? .differs : .absent
    }

    public static func scriptsCheck(source: URL?, destination: URL) -> Check {
        let title = "取り次ぎの台本（\(scriptNames.joined(separator: "・"))）"
        let purpose = "2人が相方に送る・作業の一言を書く・作業表を使うときに動かす"
        guard let source else {
            return Check(id: "scripts", title: title, purpose: purpose, need: .required, state: .unknown,
                         fix: "アプリの中に台本が入っていません。リポジトリの scripts/setup.sh で置いてください。", command: nil)
        }
        let states = scriptNames.map {
            scriptState(source: source.appendingPathComponent($0), destination: destination.appendingPathComponent($0))
        }
        if states.allSatisfy({ $0 == .same }) {
            return Check(id: "scripts", title: title, purpose: purpose, need: .required, state: .ok, fix: nil, command: nil)
        }
        if states.contains(.linkDiffers) {
            return Check(id: "scripts", title: title, purpose: purpose, need: .required, state: .linkDiffers,
                         fix: "置き先の台本がリンクで、中身が違います。アプリはリンクもリンク先も変えません。リンク先を新しい中身にしてください。",
                         command: nil)
        }
        return Check(id: "scripts", title: title, purpose: purpose, need: .required, state: .notPlaced,
                     fix: "「台本を置く」で ~/.claude/agent-dashboard/scripts/ に置けます。違う中身があれば、日時付きの控えを作ってから置きます。",
                     command: nil)
    }

    /// 台本を置いた結果。文は決まった文（ファイル名と控えの名前だけを入れる）
    public struct PlaceResult: Sendable, Equatable {
        public var placed: [String] = []
        public var replaced: [String] = []
        /// 作った控えのファイル名
        public var backups: [String] = []
        public var kept: [String] = []
        /// リンクなので触らなかったもの
        public var skippedLinks: [String] = []
        public var failed: [String] = []
    }

    /// scripts/setup.sh の 2 番と同じ決まりで置く:
    /// 無ければ置く・同じなら何もしない・違えば <名前>.YYYYMMDD-HHMMSS.bak の控えを作ってから置く・リンクなら触らない
    public static func placeScripts(source: URL, destination: URL, now: Date = Date()) -> PlaceResult {
        let fm = FileManager.default
        var result = PlaceResult()
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            result.failed = scriptNames
            return result
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        for name in scriptNames {
            let src = source.appendingPathComponent(name)
            let dest = destination.appendingPathComponent(name)
            switch scriptState(source: src, destination: dest) {
            case .same:
                result.kept.append(name)
            case .linkDiffers:
                result.skippedLinks.append(name)
            case .absent:
                if copy(src, to: dest) { result.placed.append(name) } else { result.failed.append(name) }
            case .differs:
                var backup = destination.appendingPathComponent("\(name).\(stamp).bak")
                var n = 1
                while fm.fileExists(atPath: backup.path)
                        || (try? fm.destinationOfSymbolicLink(atPath: backup.path)) != nil {
                    n += 1
                    backup = destination.appendingPathComponent("\(name).\(stamp)-\(n).bak")
                }
                do {
                    try fm.copyItem(at: dest, to: backup)
                } catch {
                    result.failed.append(name)
                    continue
                }
                result.backups.append(backup.lastPathComponent)
                do { try fm.removeItem(at: dest) } catch { result.failed.append(name); continue }
                if copy(src, to: dest) { result.replaced.append(name) } else { result.failed.append(name) }
            }
        }
        return result
    }

    private static func copy(_ src: URL, to dest: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.copyItem(at: src, to: dest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
            return true
        } catch {
            return false
        }
    }
}
