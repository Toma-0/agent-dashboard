import Foundation

/// 「実行してよいか」の求めを、アプリが決めてよいもの（読むだけと分かるもの）と、持ち主が決めるものに分ける。
/// - 決め方は、この型の決まった規則だけ（モデルには聞かない。届いた文に言いくるめられないように）
/// - 迷うもの・規則に当てはまらないものは、すべて持ち主に回す。アプリが拒否を決めることはない
/// - 画面に出す理由は決まった文だけ（命令の文そのものは理由に入れない）
public enum PermissionTriage {
    public enum Verdict: Equatable, Sendable {
        /// 読むだけと分かる。アプリが許可してよい
        case autoAllow(reason: String)
        /// 持ち主が決める。highRisk は、消す・送る・権限を上げるなど、特に気をつけてほしいもの
        case human(reason: String, highRisk: Bool)

        public var isAutoAllow: Bool { if case .autoAllow = self { return true } else { return false } }
    }

    /// tool・command・cwd は ConnectionRequest.Kind.permission の値。folder は組の作業フォルダ。
    /// cwdMayHaveMoved: 持ち主が cd などを許可したあと。実行場所が届かない命令（Claude の Bash）は、作業フォルダで動くと決められない
    public static func classify(tool: String, command: String?, cwd: String?, allowable: Bool, folder: String,
                                cwdMayHaveMoved: Bool = false) -> Verdict {
        guard allowable else { return .human(reason: "中身を確かめられない形なので、拒否だけできます", highRisk: false) }
        switch tool {
        case "Read":
            guard let path = command, isInside(path, folder: folder) else {
                return .human(reason: "作業フォルダの外か、隠しファイルを読みます", highRisk: false)
            }
            return .autoAllow(reason: "作業フォルダの中のファイルを読むだけ")
        case "Write", "Edit", "fileChange":
            return .human(reason: "ファイルを書き換えます", highRisk: false)
        case "Bash", "command":
            guard let command else { return .human(reason: "命令が届いていません", highRisk: false) }
            // 作業フォルダの外で動く命令（Codex が別の worktree で commit するなど）は、中身によらず持ち主へ
            if let cwd, !(isInside(cwd, folder: folder) || realPath(cwd) == realPath(folder)) {
                return .human(reason: "作業フォルダの外で動く命令です", highRisk: true)
            }
            let verdict = classifyCommand(command, folder: cwd ?? folder, originFolder: folder)
            if verdict.isAutoAllow, cwd == nil, cwdMayHaveMoved {
                return .human(reason: "前に読むだけと決められない命令を許可したので、どこで動くか決められません", highRisk: false)
            }
            return verdict
        default:
            return .human(reason: "読むだけと決められない道具です", highRisk: false)
        }
    }

    // MARK: - 命令

    /// 命令に使ってよい文字。これ以外（; & | < > ` $ ( ) 引用符・* 改行・日本語など）が1つでもあれば持ち主へ
    static let plainCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@,=+%?~^ ")

    /// 消す・送る・権限を上げるなど、特に気をつけてほしい命令の頭
    static let riskyHeads: Set<String> = ["rm", "rmdir", "sudo", "su", "mv", "dd", "chmod", "chown", "kill", "killall",
                                          "curl", "wget", "ssh", "scp", "rsync", "mkfs", "shutdown", "reboot"]
    /// 消す・送る・書き換える git の命令
    static let riskyGit: Set<String> = ["push", "reset", "clean", "rebase", "checkout", "switch", "restore", "rm",
                                        "commit", "merge", "cherry-pick", "revert", "stash", "filter-branch", "gc", "prune"]

    /// 中身を読むだけの命令と、付けてよい1文字の旗（まとめた形 -la も可）。引数の場所は作業フォルダの中・隠しファイルでないものだけ。
    /// 中をたどる旗（ls -R・grep -r -R -d）・ファイルから読む旗（grep -f）・長い旗（--files0-from= など）は付けられない
    static let readers: [String: Set<Character>] = [
        "ls": Set("laAh1tSFd"),
        "cat": Set("nbsv"),
        "head": Set("nc"),
        "tail": Set("nc"),
        "wc": Set("lwcm"),
        "grep": Set("inclvwHhoEFqsx"),
    ]

    /// 命令が作業場所を変えないと言い切れるか。言い切れるのは、自動で許可できる読むだけの命令だけ。
    /// 単語の検索では引用（c""d）・展開・関数を経た cd を見落とすので、ほかの命令はすべて「変えたかもしれない」とみなす。
    /// 持ち主がこれに当たらない Bash を許可したら、そのつなぎでは以後、実行場所の届かない命令を自動で許可しない
    public static func keepsDirectory(_ command: String, folder: String) -> Bool {
        classifyCommand(command, folder: folder).isAutoAllow
    }

    /// 読むだけの git の命令。引数は場所・版・旗。書き出しの旗（--output など）は持ち主へ
    /// status・ls-files・diff・blame は入れない（作業ツリーを見るので、core.fsmonitor の設定で外の道具を動かせる。持ち主が決めた・PR #77 の指摘）
    static let gitReaders: Set<String> = ["log", "show", "rev-parse", "describe",
                                          "shortlog", "merge-base"]
    /// 旗だけ付けてよい git の命令（名前を付けると作る・消すになるので、場所や名前は付けられない）
    static let gitListOnly: [String: Set<String>] = [
        "branch": ["-a", "-r", "-v", "-vv", "--all", "--remotes", "--list", "--show-current", "--verbose"],
        "tag": ["-l", "--list"],
        // -v は URL をそのまま出す（URL に入れた合言葉も出る）ので、名前だけの git remote だけ（PR #77 の指摘）
        "remote": [],
    ]
    /// 読むだけの git の命令に付けてよい旗（ここにないもの、例えば --contents=・--output=・--ext-diff は持ち主へ）。
    /// 区切りの -- も入れない（-- の後ろは旗の形でも場所になるので、旗として確かめられない。PR #77 の指摘）
    static let gitFlags: Set<String> = ["--oneline", "--stat", "--shortstat", "--name-only", "--name-status", "--graph",
                                        "--decorate", "--all", "--no-color", "--color=never", "-s", "--short",
                                        "-b", "--branch", "--porcelain", "--cached", "--staged", "--abbrev-commit", "--reverse",
                                        "--first-parent", "--merges", "--no-merges", "-v", "--verbose", "-n", "--no-patch",
                                        "--abbrev-ref", "--show-toplevel", "--tags", "--others", "--exclude-standard", "-w",
                                        "--ignore-all-space", "--no-ext-diff", "--no-textconv", "--no-show-signature"]
    /// 差分を作る git の命令（diff.external・textconv で外の道具を動かせる）
    static let gitDiffing: Set<String> = ["diff", "show", "log", "shortlog"]
    /// 差分の中身を出さず、名前・数だけを出す旗
    static let gitSummaryFlags: Set<String> = ["--stat", "--shortstat", "--name-only", "--name-status", "--no-patch", "-s"]

    /// 版:場所 の形で、場所が作業フォルダの中の隠しファイルでない普通のファイル
    static func isBlob(_ word: String, folder: String) -> Bool {
        let parts = word.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        let path = String(parts[1])
        guard isInside(path, folder: folder), let root = realPath(folder) else { return false }
        var isDir: ObjCBool = false
        let full = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: full, isDirectory: &isDir) && !isDir.boolValue
    }

    /// 値を付けてよい git の旗（値は場所を受け取らないもの）
    static let gitValueFlags = ["--format=", "--pretty=", "--max-count=", "--since=", "--until=", "--author=", "--grep=",
                                "--date="]

    /// 読むだけの gh の命令（種類 → 動き）
    static let ghReaders: [String: Set<String>] = [
        "issue": ["list", "view"],
        "pr": ["list", "view", "checks", "status"],
    ]
    /// gh api で付けてよい旗（-X・-f・-F・--input などを付けると書き込みになるので、ここにないものは持ち主へ）
    static let ghApiFlags: Set<String> = ["--paginate", "-i", "--include", "--silent", "--slurp"]

    /// originFolder: 組の作業フォルダ。gh を自動で許可するのは、命令を動かす場所（folder）の origin が、組の作業フォルダの origin と
    /// 同じときだけ（中の子リポジトリ・submodule で、別の origin のリポジトリを読ませないため。PR #108 の指摘）
    static func classifyCommand(_ command: String, folder: String, originFolder: String? = nil) -> Verdict {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        let words = trimmed.split(separator: " ").map(String.init)
        guard let head = words.first else { return .human(reason: "命令が空です", highRisk: false) }
        let headName = (head as NSString).lastPathComponent
        if riskyHeads.contains(headName) || (headName == "git" && words.count > 1 && riskyGit.contains(words[1])) {
            return .human(reason: "消す・送る・書き換える・権限を上げる命令です", highRisk: true)
        }
        guard trimmed.allSatisfy({ plainCharacters.contains($0) }) else {
            return .human(reason: "命令をつなぐ・書き出す・広げる記号が入っています", highRisk: false)
        }
        let args = Array(words.dropFirst())
        let readOnly: Bool
        switch head {
        case "pwd":
            readOnly = args.isEmpty
        case _ where readers[head] != nil:
            let letters = readers[head] ?? []
            readOnly = args.allSatisfy { word in
                if word.hasPrefix("-") { return isShortFlags(word, allowed: letters) || isCount(word) }
                return !word.contains("?") && isInside(word, folder: folder)
            }
        case "git":
            readOnly = gitIsReadOnly(args, folder: folder)
        case "gh":
            let repo = githubRepo(folder: folder)
            let sameOrigin = originFolder.map { githubRepo(folder: $0) == repo } ?? true
            readOnly = ghIsReadOnly(args, repo: sameOrigin ? repo : nil)
        default:
            readOnly = false
        }
        return readOnly ? .autoAllow(reason: "読むだけの命令")
                        : .human(reason: "読むだけと決められない命令です", highRisk: false)
    }

    /// 1文字の旗をまとめた形（-la など）で、どの文字も allowed にあるか
    static func isShortFlags(_ word: String, allowed: Set<Character>) -> Bool {
        guard word.hasPrefix("-"), !word.hasPrefix("--"), word.count > 1 else { return false }
        return word.dropFirst().allSatisfy { allowed.contains($0) }
    }

    /// -5・-n5 のような行数の旗
    static func isCount(_ word: String) -> Bool {
        let body = word.hasPrefix("-n") ? word.dropFirst(2) : word.dropFirst()
        return word.hasPrefix("-") && !body.isEmpty && body.allSatisfy(\.isNumber)
    }

    static func isGitFlag(_ word: String) -> Bool {
        if gitFlags.contains(word) || isCount(word) { return true }
        if let prefix = ["--format=", "--pretty="].first(where: { word.hasPrefix($0) }) {
            return isSafeGitFormat(String(word.dropFirst(prefix.count)))
        }
        return gitValueFlags.contains { word.hasPrefix($0) && word.count > $0.count }
    }

    /// 書式に使ってよい組み込みの名前（ほかの名前は設定の pretty.名前 の別名で、中身を確かめられない）
    static let gitBuiltinFormats: Set<String> = ["oneline", "short", "medium", "full", "fuller", "reference", "raw"]

    /// 署名を確かめる書式（%G?・%GG・%GS・%GK・%GF・%GP・%GT）は、設定の gpg.program などで外の道具を動かせるので持ち主へ。
    /// % の無い名前は、組み込みでなければ設定の別名なので持ち主へ（PR #77 のセキュリティの指摘）
    static func isSafeGitFormat(_ value: String) -> Bool {
        if gitBuiltinFormats.contains(value) { return true }
        var body = Substring(value)
        for prefix in ["format:", "tformat:"] where body.hasPrefix(prefix) { body = body.dropFirst(prefix.count) }
        return !body.isEmpty && body.contains("%") && !body.contains("%G")
    }

    static func gitIsReadOnly(_ args: [String], folder: String) -> Bool {
        var rest = args[...]
        // 前に付けてよい旗は --no-pager だけ（-c・-C などで設定・場所を変えさせない）
        if rest.first == "--no-pager" { rest = rest.dropFirst() }
        guard let sub = rest.first else { return false }
        let subArgs = rest.dropFirst()
        if sub == "worktree" {
            return subArgs.first == "list" && subArgs.dropFirst().allSatisfy { ["--porcelain", "-v", "--verbose"].contains($0) }
        }
        if let flags = gitListOnly[sub] { return subArgs.allSatisfy { flags.contains($0) } }
        guard gitReaders.contains(sub) else { return false }
        // 差分を作る命令は、設定（diff.external・textconv）で外の道具を動かせる。止める旗が両方あるときだけ（PR #77 の指摘）
        if gitDiffing.contains(sub), !(subArgs.contains("--no-ext-diff") && subArgs.contains("--no-textconv")) { return false }
        // log・show は、設定の log.showSignature で署名を確かめる道具（gpg.program）を動かせる。止める旗があるときだけ（PR #77 の指摘）
        if sub == "log" || sub == "show", !subArgs.contains("--no-show-signature") { return false }
        // 中身の差分（patch）は、たどったファイル（隠しファイルを含むことがある）を確かめられないので出させない（PR #77 の指摘）。
        // show は名前・数だけの旗があるときだけ。show の 版:場所 の形は、場所が作業フォルダの中の普通のファイルのときだけ
        if sub == "show" {
            let summary = subArgs.contains { gitSummaryFlags.contains($0) }
            let blobs = sub == "show" && !subArgs.filter { !$0.hasPrefix("-") }.isEmpty
                && subArgs.filter { !$0.hasPrefix("-") }.allSatisfy { isBlob($0, folder: folder) }
            if !summary && !blobs { return false }
        }
        return subArgs.allSatisfy { word in
            if word.contains("?") { return false }
            if word.hasPrefix("-") { return isGitFlag(word) }
            // 版（HEAD~1・origin/main・abc123）や場所。版:場所 の形は、場所の側を確かめる
            let path = word.split(separator: ":", maxSplits: 1).last.map(String.init) ?? word
            return isInside(path, folder: folder)
        }
    }

    /// gh は持ち主のログインで動くので、読めるのは作業フォルダのリポジトリ（origin）だけ（PR #77 の指摘）。
    /// repo は「持ち主/名前」の小文字。分からないときは持ち主へ
    static func ghIsReadOnly(_ args: [String], repo: String?) -> Bool {
        guard let group = args.first, let repo else { return false }
        // 子は親の環境を受け継ぐ。GH_REPO・GH_HOST があると、引数に関わらず別のリポジトリ・ホストを読むので持ち主へ（PR #77 の指摘）
        let env = ProcessInfo.processInfo.environment
        guard env["GH_REPO"].map({ $0.isEmpty }) ?? true, env["GH_HOST"].map({ $0.isEmpty }) ?? true else { return false }
        if group == "api" {
            let rest = args.dropFirst()
            let endpoints = rest.filter { !$0.hasPrefix("-") }
            // ? の付いた形（クエリ）は、道の確かめをすり抜けるので持ち主へ（PR #77 の指摘）
            guard endpoints.count == 1, var endpoint = endpoints.first?.lowercased(), !endpoint.contains(".."),
                  !endpoint.contains("?"), !endpoint.contains("#"), !endpoint.contains("%") else { return false }
            if endpoint.hasPrefix("/") { endpoint.removeFirst() }
            // issue と PR の情報だけ（contents・git・commits などはファイルの中身が読めるので持ち主へ。PR の files は差分の中身が出る）
            let base = "repos/" + repo + "/"
            guard endpoint.hasPrefix(base) else { return false }
            let route = endpoint.dropFirst(base.count).split(separator: "/").map(String.init)
            guard let first = route.first, first == "issues" || (first == "pulls" && !route.contains("files")) else { return false }
            return rest.filter { $0.hasPrefix("-") }.allSatisfy { ghApiFlags.contains($0) }
        }
        guard args.count > 1, let actions = ghReaders[group], actions.contains(args[1]) else { return false }
        // 別のリポジトリを指す形（--repo・-R・URL・持ち主/名前）と、書き出す旗は持ち主へ
        return !args.dropFirst(2).contains { word in
            word.contains("?") || word.contains("/") || word.contains(":") || word == "-R" || word.hasPrefix("--repo")
                || word.hasPrefix("--output") || word.hasPrefix("-R")
        }
    }

    /// 作業フォルダの origin の GitHub のリポジトリ（「持ち主/名前」の小文字）。.git を上へたどって config を読む（命令は動かさない）
    static func githubRepo(folder: String) -> String? {
        guard var dir = realPath(folder) else { return nil }
        let fm = FileManager.default
        while true {
            let dotGit = (dir as NSString).appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                var gitDir = dotGit
                if !isDir.boolValue {
                    // worktree: 「gitdir: 場所」。共通の場所は commondir に書いてある
                    guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                          let line = text.split(separator: "\n").first, line.hasPrefix("gitdir: ") else { return nil }
                    let target = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces)
                    gitDir = target.hasPrefix("/") ? target : (dir as NSString).appendingPathComponent(target)
                    if let common = try? String(contentsOfFile: (gitDir as NSString).appendingPathComponent("commondir"), encoding: .utf8) {
                        let c = common.trimmingCharacters(in: .whitespacesAndNewlines)
                        gitDir = c.hasPrefix("/") ? c : (gitDir as NSString).appendingPathComponent(c)
                    }
                }
                guard let config = try? String(contentsOfFile: (gitDir as NSString).appendingPathComponent("config"), encoding: .utf8) else {
                    return nil
                }
                return originRepo(config: config)
            }
            if dir == "/" { return nil }
            dir = (dir as NSString).deletingLastPathComponent
        }
    }

    /// git の config の [remote "origin"] の url から「持ち主/名前」を取る。github.com 以外・形が違うものは nil
    /// gh の既定のリポジトリ（gh repo set-default が書く gh-resolved）が origin 以外の remote にあるときも nil（PR #77 の指摘）
    public static func originRepo(config: String) -> String? {
        var inOrigin = false, inOtherRemote = false
        var found: String?, decided = false
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line == "[remote \"origin\"]"
                inOtherRemote = !inOrigin && line.hasPrefix("[remote ")
                continue
            }
            if inOtherRemote, line.lowercased().hasPrefix("gh-resolved") { return nil }
            guard inOrigin, !decided, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") else { continue }
            decided = true
            found = urlRepo(String(line[line.index(after: eq)...]))
        }
        return found
    }

    /// GitHub の URL から「持ち主/名前」の小文字。github.com 以外・形が違うものは nil
    static func urlRepo(_ raw: String) -> String? {
        var url = raw.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["https://github.com/", "git@github.com:", "ssh://git@github.com/"] where url.hasPrefix(prefix) {
            url.removeFirst(prefix.count)
            if url.hasSuffix(".git") { url.removeLast(4) }
            if url.hasSuffix("/") { url.removeLast() }
            let parts = url.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ part in
                !part.isEmpty && part.allSatisfy { c in c.isLetter || c.isNumber || "-_.".contains(c) } })
            else { return nil }
            return url
        }
        return nil
    }

    // MARK: - AI に任せてよいか

    /// 規則で持ち主に回したもののうち、AI（PermissionJudge）が「今回だけ許可」を押してよいものか。
    /// ここで false のものは、AI には説明だけさせ、許可は必ず持ち主が決める（持ち主が決めた・2026-12-10）。
    /// - 許可できる形（allowable）で、規則が特に気をつけてほしいもの（highRisk）としていない
    /// - Write・Edit: 作業フォルダの中の、隠しファイルでない場所
    /// - 命令: 長すぎず、展開（$ `）・作業フォルダの外・隠しファイル・送る・消す・入れる・gh などの言葉が、どこにも無い
    public static func aiMayAllow(tool: String, command: String?, cwd: String?, allowable: Bool, folder: String,
                                  cwdMayHaveMoved: Bool = false) -> Bool {
        guard allowable, case .human(_, false) = classify(tool: tool, command: command, cwd: cwd, allowable: allowable,
                                                         folder: folder, cwdMayHaveMoved: cwdMayHaveMoved) else { return false }
        switch tool {
        case "Write", "Edit":
            guard let path = command else { return false }
            // 相対の場所は Claude の今の場所から読まれる。場所が変わったかもしれないときは決められない
            if !path.hasPrefix("/"), cwdMayHaveMoved { return false }
            return isInside(path, folder: folder)
        case "Bash", "command":
            guard let command, !command.isEmpty, command.count <= aiCommandLimit else { return false }
            if let cwd { guard isInside(cwd, folder: folder) || realPath(cwd) == realPath(folder) else { return false } }
            else if cwdMayHaveMoved { return false }
            return commandStaysHome(command, folder: folder, cwd: cwd)
        default:
            return false
        }
    }

    // MARK: - オートモード

    /// オートモード（ワークスペースごとの切り替え。#130）で、アプリが「今回だけ許可」を押してよいか。
    /// ユーザーさんが決めた範囲（2026-12-10）: 許可できる形なら全部。ただし注意（highRisk）と作業フォルダの外は、今までどおり持ち主へ。
    /// - 許可できる形（allowable）で、規則が注意（highRisk）としていない
    /// - Read・Write・Edit・fileChange: 作業フォルダの中の、隠しファイルでない場所
    /// - 命令: 動く場所が作業フォルダの中。命令のどこにも、注意の言葉（消す・送る・権限・git の push や commit など）・
    ///   作業フォルダの外や隠しファイルの場所・展開（$ `）・家（~）が無い（つないだ命令の後ろに注意の言葉を隠す形も持ち主へ）
    /// - 命令: gh（読むだけと決まりで分かるもの以外）・security・osascript など（alwaysHumanWords）・git -c も持ち主へ
    /// - ほかの道具（MCP など）: どこに働くか決められないので持ち主へ
    public static func autoModeMayAllow(tool: String, command: String?, cwd: String?, allowable: Bool, folder: String,
                                        cwdMayHaveMoved: Bool = false) -> Bool {
        guard allowable else { return false }
        let verdict = classify(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: folder,
                               cwdMayHaveMoved: cwdMayHaveMoved)
        if case .human(_, true) = verdict { return false }
        switch tool {
        case "Read", "Write", "Edit":
            guard let path = command else { return false }
            if !path.hasPrefix("/"), cwdMayHaveMoved { return false }
            return isInside(path, folder: folder)
        case "fileChange":
            // Codex のファイル変更。場所は「追加: 場所」「更新: 場所 → 移し先」の行（CodexConnection.fileChangeSummary）。
            // どの場所も（移し先も）作業フォルダの中のときだけ
            guard let command, !command.isEmpty else { return false }
            let paths = command.split(separator: "\n").flatMap { line -> [String] in
                guard let colon = line.range(of: ": ") else { return [""] }
                return line[colon.upperBound...].components(separatedBy: " → ")
            }
            return !paths.isEmpty && paths.allSatisfy { $0.hasPrefix("/") && isInside($0, folder: folder) }
        case "Bash", "command":
            guard let command, !command.isEmpty else { return false }
            if let cwd { guard isInside(cwd, folder: folder) || realPath(cwd) == realPath(folder) else { return false } }
            else if cwdMayHaveMoved { return false }
            // gh は読むだけと決まりで分かるもの（classify の autoAllow）だけ。書き込み（pr create・merge など）は持ち主へ
            if case .autoAllow = verdict { return true }
            if hasGitConfigFlag(command) { return false }
            return commandStaysHome(command, folder: folder, cwd: cwd, blockedWords: riskyHeads.union(alwaysHumanWords),
                                    blockedGit: riskyGit, blockPackageActions: false)
        default:
            return false
        }
    }

    /// オートモードでも、どこにあっても持ち主へ回す言葉（gh・送る・鍵束を読む・ほかの道具を動かす・設定を変える・止める）
    static let alwaysHumanWords: Set<String> = ["gh", "nc", "ncat", "netcat", "telnet", "ftp", "sftp", "security", "osascript",
                                                "launchctl", "crontab", "defaults", "pkill", "shred", "eval"]

    /// git -c（設定をその場で変えて、外の道具を動かせる）があるか
    static func hasGitConfigFlag(_ command: String) -> Bool {
        let words = command.split { !"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@,=+%".contains($0) }
            .map(String.init)
        return zip(words, words.dropFirst()).contains { pair in (pair.0 as NSString).lastPathComponent == "git" && pair.1 == "-c" }
    }

    // MARK: - ターボモード

    /// ターボモード（ワークスペースごと。オートモードを含む）で、アプリが「今回だけ許可」を押してよいか。
    /// ユーザーさんが決めた範囲（2026-12-10）: オートモードに足して
    /// 1. 作業フォルダの中のファイルを消す・移す（rm・rmdir・mv。* などの広げる記号があるときは持ち主へ）
    /// 2. git の手元だけの書き換え（commit・stash・checkout・switch・restore・merge・rebase・cherry-pick）
    /// 3. 作業フォルダの中の隠しファイル（.git/・.env 系・AI の設定 .claude/・.codex/・.mcp.json は除く）
    /// 4. /tmp の中の読み書き
    /// 6. パッケージを入れる（npm install など。オートモードでもすでに許可している）
    /// 7. 作業フォルダの外を読むだけ（鍵・合言葉の置き場は除く）
    /// 選ばなかったもの（展開 $ ` ~ の入った命令・MCP などほかの道具）と、git push・gh・送る命令・sudo・chmod・kill・
    /// 作業フォルダの外への書き込み（/tmp を除く）・秘密情報・作業フォルダの外で動く命令は、今までどおり持ち主へ
    public static func turboModeMayAllow(tool: String, command: String?, cwd: String?, allowable: Bool, folder: String,
                                         cwdMayHaveMoved: Bool = false) -> Bool {
        guard allowable, let root = realPath(folder) else { return false }
        switch tool {
        case "Read", "Write", "Edit":
            guard let path = command, !path.isEmpty, !path.hasPrefix("~"), !path.split(separator: "/").contains("..") else {
                return false
            }
            // 相対の場所は Claude の今の場所から読まれる。場所が変わったかもしれないときは決められない
            if !path.hasPrefix("/"), cwdMayHaveMoved { return false }
            let absolute = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
            return tool == "Read" ? turboReadable(absolute) : turboWritable(absolute, root: root)
        case "fileChange":
            guard let command, !command.isEmpty else { return false }
            let paths = command.split(separator: "\n").flatMap { line -> [String] in
                guard let colon = line.range(of: ": ") else { return [""] }
                return line[colon.upperBound...].components(separatedBy: " → ")
            }
            return !paths.isEmpty && paths.allSatisfy {
                $0.hasPrefix("/") && !$0.split(separator: "/").contains("..") && turboWritable($0, root: root)
            }
        case "Bash", "command":
            guard let command, !command.isEmpty, command.count <= aiCommandLimit else { return false }
            // 作業フォルダの外で動く命令は、持ち主だけが決める（PR #108 で決めたまま）
            if let cwd { guard isInside(cwd, folder: folder) || realPath(cwd) == root else { return false } }
            else if cwdMayHaveMoved { return false }
            // 見えない書式の文字・制御文字は、画面の見た目と中身がずれるので持ち主へ
            guard !command.unicodeScalars.contains(where: { $0.properties.generalCategory == .format
                || $0.properties.generalCategory == .control }) else { return false }
            // gh は読むだけと決まりで分かるもの（classify の autoAllow）だけ。書き込みは持ち主へ
            if case .autoAllow = classify(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: folder,
                                          cwdMayHaveMoved: cwdMayHaveMoved) { return true }
            let words = command.split { !turboWordCharacters.contains($0) }.map { ($0 as NSString).lastPathComponent }
            // 消す・移す命令は、広げる記号（* ? [ ]）があると、どこまで消すか決められないので持ち主へ
            if words.contains(where: turboFileHeads.contains), command.contains(where: { "*?[]{}".contains($0) }) { return false }
            // 外を読むだけの命令（頭が読むだけの命令で、つなぐ・書き出す記号が無い）は、鍵・合言葉の置き場でなければ外も読める
            let head = (command.split(separator: " ").first.map(String.init) ?? "")
            // 外を読むときは、中をたどる旗（grep -r・ls -R・--directories=recurse）を付けられない（鍵の置き場までたどるため）
            let readsOnly = turboOutsideReaders.contains(head) && command.allSatisfy { plainCharacters.contains($0) }
                && !command.split(separator: " ").contains { $0.hasPrefix("-") && ($0.contains("r") || $0.contains("R")) }
                && !command.contains("recurse")
            if mentionsProtectedName(command) { return false }
            // git -c（設定をその場で変えて外の道具を動かせる）は持ち主へ
            let plainWords = command.split(separator: " ").map(String.init)
            if zip(plainWords, plainWords.dropFirst()).contains(where: { pair in (pair.0 as NSString).lastPathComponent == "git" && pair.1 == "-c" }) {
                return false
            }
            guard commandStaysHome(command, folder: folder, cwd: cwd, blockedWords: turboBlockedWords,
                                   blockedGit: turboBlockedGit, blockPackageActions: false,
                                   pathAllowed: { readsOnly ? turboReadable($0) : turboWritable($0, root: root) }) else {
                return false
            }
            // 消す・移す命令は、指したフォルダの中身ごと動かす。中に .git・.env・鍵・AI の設定があれば持ち主へ（PR #143 の指摘）
            if words.contains(where: turboFileHeads.contains) {
                let base = cwd ?? root
                for word in command.split(whereSeparator: { !turboWordCharacters.contains($0) }).map(String.init)
                where !word.hasPrefix("-") {
                    let absolute = word.hasPrefix("/") ? word : (base as NSString).appendingPathComponent(word)
                    if hasProtectedDescendant(absolute) { return false }
                }
            }
            return true
        default:
            return false
        }
    }

    /// commandStaysHome で言葉を分ける文字（命令の言葉を取り出すため）
    static let turboWordCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@,=+%")
    /// ターボで許可する、ファイルを消す・移す命令
    static let turboFileHeads: Set<String> = ["rm", "rmdir", "mv"]
    /// ターボでもどこにあっても持ち主へ回す言葉（送る・権限・止める・鍵を出す・ほかの命令を動かす・設定を変える・gh）
    static let turboBlockedWords: Set<String> = riskyHeads.subtracting(turboFileHeads).union([
        "gh", "nc", "ncat", "netcat", "telnet", "ftp", "sftp", "security", "osascript", "launchctl", "crontab", "defaults",
        "pkill", "shred", "eval",
    ])
    /// ターボでも git の後ろにあれば持ち主へ回す言葉（送る・消して戻せない・設定を変える）
    static let turboBlockedGit: Set<String> = ["push", "reset", "clean", "rm", "revert", "filter-branch", "gc", "prune",
                                               "config", "update-ref", "submodule", "remote", "worktree"]
    /// ターボで作業フォルダの外も読める、読むだけの命令の頭
    static let turboOutsideReaders: Set<String> = ["ls", "cat", "head", "tail", "wc", "grep", "file", "stat"]

    /// 鍵・合言葉の置き場の名前（区切りのどこかがこれなら、読むのも書くのも持ち主へ）
    static let secretNames: Set<String> = [".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", ".netrc", ".npmrc",
                                           ".pypirc", ".git-credentials", ".credentials.json", "keychains", ".password-store",
                                           ".1password", ".git", ".claude", ".codex", "auth.json"]
    /// ~/.config の下の、ログインの合言葉が入る置き場
    static let secretConfigNames: Set<String> = ["gh", "gcloud", "hub", "op"]
    static let secretExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "keychain-db", "kdbx"]

    /// 鍵・合言葉が入っていそうな場所か（リンクをたどったあとの場所で確かめる）
    static func isSecretPath(_ resolved: String) -> Bool {
        let parts = resolved.split(separator: "/").map { $0.lowercased() }
        for (index, name) in parts.enumerated() {
            // .claude-…・.codex-… は、ワークスペースごとのアカウントの設定フォルダ（AgentAccounts。ログインが入る）。
            // .claude-plugin はプラグインの決まった名前なので除く
            if secretNames.contains(name) || name.hasPrefix(".env") || name.hasPrefix("id_rsa")
                || (name.hasPrefix(".claude-") && name != ".claude-plugin") || name.hasPrefix(".codex-")
                || name.hasPrefix("id_ed25519") || name.hasPrefix("id_ecdsa") || name.hasPrefix("id_dsa")
                || secretExtensions.contains((name as NSString).pathExtension) { return true }
            if name == ".config", index + 1 < parts.count, secretConfigNames.contains(parts[index + 1]) { return true }
        }
        return false
    }

    /// 命令の言葉のどこかが、鍵・合言葉の置き場や AI の設定の名前か（まだ無いファイルを作る形 touch .env なども持ち主へ）
    static func mentionsProtectedName(_ command: String) -> Bool {
        command.split { !turboWordCharacters.contains($0) }.contains { word in
            word.split(separator: "=").contains { part in
                isSecretPath(String(part)) || part.split(separator: "/").contains { agentConfigNames.contains($0.lowercased()) }
            }
        }
    }

    /// 中を見るファイルの数の上限。これを超えるフォルダは、中に守るものが無いと言い切れないので持ち主へ
    static let descendantLimit = 20000

    /// フォルダ（リンクはたどらない）の中に、鍵・合言葉の置き場・AI の設定（.git・.env・.claude など）があるか。
    /// 多すぎて見きれないときも true。フォルダでないもの・無いものは false
    static func hasProtectedDescendant(_ path: String) -> Bool {
        // attributesOfItem はリンクをたどらない（リンクそのものの種類を返す）
        guard let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType,
              type == .typeDirectory else { return false }
        guard let walker = FileManager.default.enumerator(atPath: path) else { return true }
        var count = 0
        while let inner = walker.nextObject() as? String {
            count += 1
            if count > descendantLimit { return true }
            if isSecretPath(inner) || inner.split(separator: "/").contains(where: { agentConfigNames.contains($0.lowercased()) }) {
                return true
            }
        }
        return false
    }

    /// ターボで読んでよい場所: 鍵・合言葉の置き場でなければどこでも（7）
    static func turboReadable(_ absolute: String) -> Bool {
        guard absolute.hasPrefix("/") else { return false }
        if absolute == "/dev/null" { return true }
        return !isSecretPath(resolve((absolute as NSString).standardizingPath))
    }

    /// AI の設定の名前（書き換えると、アプリを通さずに許可を足したり MCP を足したりできる）
    static let agentConfigNames: Set<String> = [".claude", ".codex", ".mcp.json"]

    /// ターボで書いてよい場所: 作業フォルダの中（隠しファイルもよい。3）か /tmp の中（4）。
    /// どちらも .git/・.env 系・鍵の置き場・AI の設定は除く
    static func turboWritable(_ absolute: String, root: String) -> Bool {
        guard absolute.hasPrefix("/") else { return false }
        if absolute == "/dev/null" { return true }
        let resolved = resolve((absolute as NSString).standardizingPath)
        guard !isSecretPath(resolved) else { return false }
        for base in [root, realPath("/tmp")].compactMap({ $0 }) where resolved == base || resolved.hasPrefix(base + "/") {
            let inner = resolved.dropFirst(base.count).split(separator: "/")
            return !inner.isEmpty && !inner.contains { agentConfigNames.contains($0.lowercased()) }
        }
        return false
    }

    /// 「このワークスペースでは許可」で覚える種類（#130）。nil なら覚えられない（ボタンを出さない）。
    /// ユーザーさんが決めた範囲（2026-12-10）: 同じ種類の命令（引数がちがってもよい）。注意と作業フォルダの外のものは除く。
    /// - オートモードと同じ範囲（autoModeMayAllow）に入るものだけ。覚えたあとに来た確認も、来た場所でもう一度確かめる
    /// - 命令: つなぐ・書き出す・引用の記号が無い形（plainCharacters だけ）。種類は頭の命令の名前と、続く言葉が
    ///   ふつうの言葉（旗・場所でない）ならそれも（例: swift build・git status・ls）
    /// - ファイル: 道具ごと（作業フォルダの中の Write・Edit・Codex のファイル変更）
    public static func workspaceRuleKey(tool: String, command: String?, cwd: String?, allowable: Bool, folder: String,
                                        cwdMayHaveMoved: Bool = false) -> String? {
        guard autoModeMayAllow(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: folder,
                               cwdMayHaveMoved: cwdMayHaveMoved) else { return nil }
        switch tool {
        case "Write": return "ファイルの書き換え（Write）"
        case "Edit": return "ファイルの書き換え（Edit）"
        case "fileChange": return "ファイルの書き換え（Codex）"
        case "Bash", "command":
            guard let command, command.allSatisfy(plainCharacters.contains) else { return nil }
            let words = command.split(separator: " ").map(String.init)
            guard let first = words.first else { return nil }
            let head = (first as NSString).lastPathComponent
            guard !head.isEmpty else { return nil }
            if words.count > 1, let second = words[1].first, second.isLetter,
               words[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
                return "命令: \(head) \(words[1])"
            }
            return "命令: \(head)"
        default:
            return nil
        }
    }

    /// 予定の命令（#132）を、先に承認してよい形か。オートモードと同じ範囲（注意・作業フォルダの外は、その時に聞く）を、
    /// 作業フォルダで動く命令として確かめる。実際に確認が来たときは、来た場所でもう一度 autoModeMayAllow で確かめる。
    /// 画面で1件ずつ見てもらうので、改行・制御文字・見えない書式の文字（Unicode の Cf）を含むもの・長すぎるものは承認させない
    public static func planMayApprove(_ command: String, folder: String) -> Bool {
        guard !command.isEmpty, command.count <= aiCommandLimit,
              !command.unicodeScalars.contains(where: { $0.properties.generalCategory == .format
                  || $0.properties.generalCategory == .control }) else { return false }
        return autoModeMayAllow(tool: "Bash", command: command, cwd: folder, allowable: true, folder: folder)
    }

    /// AI に任せてよい命令の長さの上限（文字）
    static let aiCommandLimit = 2000

    /// どこにあっても AI に任せない言葉（送る・つなぐ・消す・権限・設定・ほかの命令を動かす・外から入れる）
    static let aiBlockedWords: Set<String> = riskyHeads.union([
        "gh", "nc", "ncat", "netcat", "telnet", "ftp", "sftp", "open", "osascript", "security", "launchctl", "crontab",
        "defaults", "eval", "exec", "source", "npx", "bunx", "brew", "pip", "pip3", "gem", "truncate", "shred", "unlink",
        "pkill", "env", "export", "alias", "nohup", "disown",
    ])
    /// git の後ろにあれば AI に任せない言葉（書き換える・送る・取ってくる・設定を変える）
    static let aiBlockedGit: Set<String> = riskyGit.union(["pull", "fetch", "clone", "config", "remote", "submodule",
                                                           "worktree", "tag", "branch", "update-ref", "notes", "init", "am", "apply"])
    /// 入れる・消す・出す の動き。npm などの後ろにあれば AI に任せない
    static let aiBlockedPackageActions: Set<String> = ["install", "i", "add", "ci", "publish", "update", "upgrade", "remove",
                                                       "uninstall", "rm", "link", "exec", "dlx", "x", "get", "login", "logout"]
    static let packageManagers: Set<String> = ["npm", "yarn", "pnpm", "bun", "cargo", "go", "swift", "pod", "bundle", "poetry", "uv"]

    /// 命令の言葉が、作業フォルダの中だけで済み、送る・消す・入れる・権限の言葉を含まないか（AI に任せる前の決まった確かめ）
    /// cwd: 命令を動かす場所（届かないときは作業フォルダ）。相対の場所はここから読み、リンクをたどって作業フォルダの中かを確かめる
    static func commandStaysHome(_ command: String, folder: String, cwd: String? = nil,
                                 blockedWords: Set<String> = aiBlockedWords, blockedGit: Set<String> = aiBlockedGit,
                                 blockPackageActions: Bool = true, pathAllowed: ((String) -> Bool)? = nil) -> Bool {
        // 展開（$・`）・家（~）・改行は持ち主へ
        guard !command.contains("$"), !command.contains("`"), !command.contains("~"), !command.contains("\n"),
              !command.contains("\r") else { return false }
        let wordCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@,=+%")
        let words = command.split { !wordCharacters.contains($0) }.map(String.init)
        guard !words.isEmpty else { return false }
        for (index, word) in words.enumerated() {
            let name = (word as NSString).lastPathComponent
            if blockedWords.contains(name) { return false }
            let next = words.dropFirst(index + 1)
            if name == "git", next.contains(where: blockedGit.contains) { return false }
            if blockPackageActions, packageManagers.contains(name), next.contains(where: aiBlockedPackageActions.contains) { return false }
            if word.contains("..") || word.contains("://") { return false }
            // pathAllowed があるとき（ターボモード）は、隠しファイルかどうかも含めて場所の確かめを pathAllowed に任せる
            if let pathAllowed {
                if word.hasPrefix("/"), !pathAllowed(word) { return false }
            } else {
                // 隠しファイル（. で始まる区切り。. だけの区切りは今の場所なのでよい）
                if word.split(separator: "/").contains(where: { $0.hasPrefix(".") && $0 != "." }) { return false }
                if word.hasPrefix("/"), word != "/dev/null", !isInside(word, folder: folder) { return false }
            }
            // 相対の場所（/ を含む・今あるファイルやリンクの名前。--out=x の = の後ろも）は、動かす場所から読んで、
            // リンクをたどった先が作業フォルダの中の隠しファイルでない場所か（道具のない AI には確かめられない。PR #100 の指摘）
            for part in word.split(separator: "=").map(String.init) {
                // 旗に場所をくっつけた形（-I/x・-ofoo/x）は、どこからが場所か決められないので持ち主へ
                if part.hasPrefix("-") { if part.contains("/") { return false } else { continue } }
                // 旗の値の絶対の場所（--x=/y）も、リンクをたどって中かを確かめる（PR #100 の指摘）
                if part.hasPrefix("/") {
                    if let pathAllowed { if !pathAllowed(part) { return false } }
                    else if part != "/dev/null", !isInside(part, folder: folder) { return false }
                    continue
                }
                guard let base = cwd ?? realPath(folder) else { return false }
                let absolute = (base as NSString).appendingPathComponent(part)
                var info = stat()
                let exists = lstat(absolute, &info) == 0
                guard exists || part.contains("/") else { continue }
                if let pathAllowed { if !pathAllowed(absolute) { return false } }
                else if !isInside(absolute, folder: folder) { return false }
            }
        }
        return true
    }

    // MARK: - 場所

    /// 作業フォルダの中で、どの区切りも隠しファイル（. で始まる名前）でない場所か。
    /// 相対の場所は作業フォルダから読む。リンクは本当の場所に直してから確かめる（無いファイルは、書かれた形で確かめる）
    static func isInside(_ path: String, folder: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("~"), !path.split(separator: "/").contains(".."),
              let root = realPath(folder) else { return false }
        let absolute = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
        let resolved = resolve((absolute as NSString).standardizingPath)
        guard resolved == root || resolved.hasPrefix(root + "/") else { return false }
        let inner = resolved.dropFirst(root.count).split(separator: "/")
        return !inner.contains { $0.hasPrefix(".") }
    }

    /// 本当の場所に直す。無いファイルは、あるところまでの親を本当の場所に直し、残りをつなげる
    static func resolve(_ path: String) -> String {
        var head = path, tail: [String] = []
        while realPath(head) == nil, head != "/", !head.isEmpty {
            tail.insert((head as NSString).lastPathComponent, at: 0)
            head = (head as NSString).deletingLastPathComponent
        }
        let base = realPath(head) ?? head
        return tail.reduce(base) { ($0 as NSString).appendingPathComponent($1) }
    }

    static func realPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}
