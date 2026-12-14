import Foundation
import DashboardCore

// 試し用: ワークスペースごとのアカウント（AgentAccounts・AccountStore）。ふりの Claude・Codex だけを動かす（利用枠を使わない）。
// --accounts-mock-probe <mock-claude.py> <mock-codex.py>
// 家のフォルダ・アカウントのフォルダ・保存は、すべて一時フォルダに作る（ユーザーさんの ~/.claude・~/.codex には触らない）

/// 子に渡した環境変数を、種類ごとに起動した順に覚える
private final class EnvironmentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(kind: AgentKind, env: [String: String])] = []
    func add(_ kind: AgentKind, _ env: [String: String]) { lock.withLock { items.append((kind, env)) } }
    func all() -> [(kind: AgentKind, env: [String: String])] { lock.withLock { items } }
    func clear() { lock.withLock { items = [] } }
}

func accountsMockProbe(mockClaude: String, mockCodex: String) async {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("accounts-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: base) }
    let home = base.appendingPathComponent("home").path
    try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)

    print("== 登録してよいかの確かめ")
    let fake = "/Users/someone"
    check(AgentAccounts.normalizedFolder("~/.claude-personal", home: fake) == "/Users/someone/.claude-personal", "~ を家のフォルダに直す")
    check(AgentAccounts.normalizedFolder(" ~/.codex-work/ ", home: fake) == "/Users/someone/.codex-work", "前後の空白と末尾の / を取る")
    func problem(_ name: String, _ kind: AgentKind, _ folder: String, _ existing: [AgentAccount] = []) -> String? {
        AgentAccounts.problem(name: name, kind: kind, folder: AgentAccounts.normalizedFolder(folder, home: fake), existing: existing, home: fake)
    }
    check(problem("個人", .claude, "~/.claude-personal") == nil, "Claude: ~/.claude-personal は通る")
    check(problem("個人", .codex, "~/.codex-personal") == nil, "Codex: ~/.codex-personal は通る")
    check(problem(" ", .claude, "~/.claude-personal") == "名前を入れてください", "空の名前は断る")
    check(problem(String(repeating: "あ", count: 31), .claude, "~/.claude-a") == "名前は 30 字までにしてください", "長すぎる名前は断る")
    check(problem("個人", .claude, "~/.claude") == "フォルダの名前は .claude-名前（英数字と . _ - だけ）にしてください", "いつもの（~/.claude）は断る")
    check(problem("個人", .claude, "~/.codex-personal") == "フォルダの名前は .claude-名前（英数字と . _ - だけ）にしてください", "Claude に .codex- は断る")
    check(problem("個人", .claude, "~/.claude-") == "フォルダの名前は .claude-名前（英数字と . _ - だけ）にしてください", ".claude- だけは断る")
    check(problem("個人", .claude, "~/.claude-a b") == "フォルダの名前は .claude-名前（英数字と . _ - だけ）にしてください", "空白の入った名前は断る")
    check(problem("個人", .claude, "~/.claude-plugin") == "フォルダの名前は .claude-名前（英数字と . _ - だけ）にしてください", ".claude-plugin は断る（守る名前から除いているため）")
    check(problem("個人", .claude, "~/work/.claude-a") == "フォルダは家のフォルダの直下（~/.claude-名前）にしてください", "家の直下でないものは断る")
    check(problem("個人", .claude, "~/x/../../.claude-a") == "フォルダは家のフォルダの直下（~/.claude-名前）にしてください", ".. で家の外に出るものは断る")
    check(problem("個人", .claude, ".claude-a") == "フォルダは家のフォルダの直下（~/.claude-名前）にしてください", "相対パスは断る")
    let taken = AgentAccount(name: "個人", kind: .claude, folder: "/Users/someone/.claude-personal")
    check(problem("個人", .claude, "~/.claude-other", [taken]) == "同じ名前のアカウントがあります", "同じ種類で同じ名前は断る")
    check(problem("個人", .codex, "~/.codex-personal", [taken]) == nil, "種類が違えば同じ名前でよい")
    check(problem("別", .claude, "~/.claude-personal", [taken]) == "同じフォルダのアカウントがあります", "同じフォルダは断る")

    print("== ログインと設定を写す命令")
    check(AgentAccounts.loginCommand(taken)
          == "mkdir -p '/Users/someone/.claude-personal' && CLAUDE_CONFIG_DIR='/Users/someone/.claude-personal' claude auth login",
          "Claude のログインの命令")
    let codexTaken = AgentAccount(name: "個人", kind: .codex, folder: "/Users/someone/.codex-personal")
    check(AgentAccounts.loginCommand(codexTaken)
          == "mkdir -p '/Users/someone/.codex-personal' && CODEX_HOME='/Users/someone/.codex-personal' codex login",
          "Codex のログインの命令")
    check(AgentAccounts.copySettingsCommand(taken, home: fake)
          == #"for f in settings.json CLAUDE.md agents commands skills; do [ -e '/Users/someone/.claude'/"$f" ] && [ ! -e '/Users/someone/.claude-personal'/"$f" ] && cp -R '/Users/someone/.claude'/"$f" '/Users/someone/.claude-personal'/; done"#,
          "Claude の設定を写す命令（ログイン・会話は写さない）")
    check(AgentAccounts.copySettingsCommand(codexTaken, home: fake)
          == #"for f in config.toml AGENTS.md skills; do [ -e '/Users/someone/.codex'/"$f" ] && [ ! -e '/Users/someone/.codex-personal'/"$f" ] && cp -R '/Users/someone/.codex'/"$f" '/Users/someone/.codex-personal'/; done"#,
          "Codex の設定を写す命令")

    print("== 鍵の置き場として守る")
    let triageRoot = base.appendingPathComponent("triage")
    try? fm.createDirectory(at: triageRoot, withIntermediateDirectories: true)
    func mayPreapprove(_ tool: String, _ command: String) -> Bool {
        PermissionTriage.mayPreapprove(tool: tool, command: command, cwd: triageRoot.path, allowable: true, folder: triageRoot.path)
    }
    check(mayPreapprove("Read", triageRoot.appendingPathComponent("notes.txt").path), "作業先の通常ファイルは事前承認の対象")
    for name in [".claude-personal", ".codex-personal"] {
        let file = triageRoot.appendingPathComponent(name + "/settings.json").path
        check(!mayPreapprove("Read", file), "アカウントの設定は読み取りを事前承認しない")
        check(!mayPreapprove("Bash", "cat " + file), "アカウントの設定を読む命令は事前承認しない")
    }

    print("== Codex の起動の指定: node_repl を切る指定は、設定にあるときだけ")
    let emptyHome = base.appendingPathComponent("codex-empty")
    let configuredHome = base.appendingPathComponent("codex-configured")
    try? fm.createDirectory(at: emptyHome, withIntermediateDirectories: true)
    try? fm.createDirectory(at: configuredHome, withIntermediateDirectories: true)
    try? "[mcp_servers.node_repl]\ncommand = \"node_repl\"\n".write(to: configuredHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    check(DirectSource.liveCodexArgs(environment: ["CODEX_HOME": emptyHome.path]) == ["--disable", "plugins", "-c", "features.default_mode_request_user_input=true"],
          "config.toml が無いアカウントには node_repl を切る指定を足さない（足すと Codex が起動を断る）")
    check(DirectSource.liveCodexArgs(environment: ["CODEX_HOME": configuredHome.path])
          == ["-c", "mcp_servers.node_repl.enabled=false", "--disable", "plugins", "-c", "features.default_mode_request_user_input=true"],
          "config.toml に node_repl があるアカウントには足す")

    for (kind, tool, other) in [(AgentKind.codex, "request_user_input", "AskUserQuestion"),
                                (.claude, "AskUserQuestion", "request_user_input")] {
        let instructions = DirectSource.launchInstructions(environment: [:], kind: kind)
        check(instructions.contains(tool) && !instructions.contains(other), "\(kind) の正式な質問手段を案内")
    }

    print("== 登録の保存")
    let accounts = AccountStore(url: base.appendingPathComponent("store/accounts.json"))
    check((try? accounts.load()) == [], "無いときは空")
    guard let claudeAccount = try? accounts.add(name: "個人", kind: .claude, folderText: "~/.claude-personal", home: home),
          let codexAccount = try? accounts.add(name: "個人", kind: .codex, folderText: "~/.codex-personal", home: home) else {
        check(false, "アカウントを足せた")
        return
    }
    check(claudeAccount.folder == home + "/.claude-personal" && codexAccount.folder == home + "/.codex-personal", "フォルダは絶対パスで残す")
    check((try? accounts.load())?.map(\.id) == [claudeAccount.id, codexAccount.id], "足した順に2件残る")
    do { _ = try accounts.add(name: "個人", kind: .claude, folderText: "~/.claude-x", home: home); check(false, "同じ名前を断る") }
    catch { check((error as? PairHubError) == .failed("同じ名前のアカウントがあります"), "同じ名前を断る") }

    print("== 作るときに選んだアカウントを、その種類の子にだけ渡す")
    let log = EnvironmentLog()
    let factory = DirectSource.Factory(
        claude: { env in log.add(.claude, env); return ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "pair"], environment: env) },
        codex: { env in log.add(.codex, env); return CodexConnection(executable: mockCodex, environment: env) })
    let folder = base.appendingPathComponent("pair")   // ふりの Codex は、フォルダの名前で場面を決める
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let pairs = PairStore(url: base.appendingPathComponent("store/direct-pairs.json"))
    let direct = DirectSource(store: pairs, factory: factory, workRoot: base.appendingPathComponent("work"), board: nil,
                              presetsFolder: base.appendingPathComponent("presets"), accounts: accounts)
    // フォルダが無いうちは作れない（いつものアカウントで動かさない）
    do {
        _ = try await direct.createPair(name: "個人の組", folder: folder, members: [.claude, .codex],
                                        accounts: [.claude: claudeAccount.id, .codex: codexAccount.id])
        check(false, "フォルダが無いアカウントでは作らない")
    } catch {
        check((error as? PairHubError) == .failed("Claude のアカウント「個人」のフォルダがありません。アカウントの画面のログインの命令を先に動かしてください"),
              "フォルダが無いアカウントでは作らない")
    }
    check(log.all().isEmpty && (try? pairs.load())?.isEmpty == true, "そのときは子を起動せず、保存もしない")

    try? fm.createDirectory(atPath: claudeAccount.folder, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: codexAccount.folder, withIntermediateDirectories: true)
    let made = try? await direct.createPair(name: "個人の組", folder: folder, members: [.claude, .codex],
                                            accounts: [.claude: claudeAccount.id, .codex: codexAccount.id])
    check(made != nil, "フォルダを作ったら作れる")
    if let made {
        let stored = (try? pairs.load())?.first { "direct:" + $0.id == made }
        check(stored?.claudeAccount == claudeAccount.id && stored?.codexAccount == codexAccount.id, "選んだアカウントを保存した")
        let started = log.all()
        check(started.count == 2, "2人を起動した（\(started.count) 人）")
        let claudeEnv = started.first { $0.kind == .claude }?.env ?? [:]
        let codexEnv = started.first { $0.kind == .codex }?.env ?? [:]
        check(claudeEnv["CLAUDE_CONFIG_DIR"] == claudeAccount.folder && claudeEnv["CODEX_HOME"] == nil,
              "Claude には CLAUDE_CONFIG_DIR だけ渡す")
        check(codexEnv["CODEX_HOME"] == codexAccount.folder && codexEnv["CLAUDE_CONFIG_DIR"] == nil, "Codex には CODEX_HOME だけ渡す")
        try? await direct.closePair(made)

        print("== 使っているアカウントは外せない")
        do { try accounts.remove(id: claudeAccount.id, pairs: pairs); check(false, "使っているアカウントを断る") }
        catch { check((error as? PairHubError) == .failed("ワークスペース「個人の組」が使っているので、外せません"), "使っているアカウントを断る") }
        check((try? accounts.load())?.count == 2, "断ったときは登録を変えない")

        print("== あとでフォルダが消えたら、開かない")
        try? fm.removeItem(atPath: codexAccount.folder)
        log.clear()
        do { try await direct.openPair(made); check(false, "Codex のフォルダが消えたら開かない") }
        catch {
            check((error as? PairHubError) == .failed("Codex のアカウント「個人」のフォルダがありません。アカウントの画面のログインの命令を先に動かしてください"),
                  "Codex のフォルダが消えたら開かない")
        }
        check(log.all().isEmpty, "そのときは子を1人も起動しない")
    }

    print("== いつものアカウント・人にいない種類")
    log.clear()
    do {
        let plain = try await direct.createPair(name: "いつもの組", folder: folder, members: [.claude, .claude],
                                                accounts: [.codex: codexAccount.id])
        let started = log.all()
        check(started.count == 2 && started.allSatisfy { $0.env["CLAUDE_CONFIG_DIR"] == nil && $0.env["CODEX_HOME"] == nil },
              "いつものなら、どちらも渡さない（人にいない種類のアカウントも渡さない）")
        let saved = (try? pairs.load())?.first { "direct:" + $0.id == plain }
        check(saved != nil && saved?.claudeAccount == nil && saved?.codexAccount == nil, "人にいない種類のアカウントは保存しない")
        try? await direct.closePair(plain)
    } catch { check(false, "いつものアカウントで作れる") }
    do {
        _ = try await direct.createPair(name: "x", folder: folder, members: [.claude, .codex], accounts: [.claude: codexAccount.id])
        check(false, "種類の違うアカウントは断る")
    } catch { check((error as? PairHubError) == .failed("Claude のアカウントが見つかりません"), "種類の違うアカウントは断る") }
    do {
        _ = try await direct.createPair(name: "x", folder: folder, members: [.claude, .codex], accounts: [.claude: UUID().uuidString])
        check(false, "登録に無いアカウントは断る")
    } catch { check((error as? PairHubError) == .failed("Claude のアカウントが見つかりません"), "登録に無いアカウントは断る") }

    print("== 使っていないアカウントは外せる")
    // 個人の組を一覧から外してから
    if let made { try? await direct.removePair(made) }
    do { try accounts.remove(id: claudeAccount.id, pairs: pairs) } catch { check(false, "使っていないアカウントを外せる") }
    check((try? accounts.load())?.map(\.id) == [codexAccount.id], "外したものだけ消えた")
    check(fm.fileExists(atPath: claudeAccount.folder), "外してもフォルダには触らない")
}
