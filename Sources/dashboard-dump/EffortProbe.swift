import Foundation
import DashboardCore

// 試し用: 工数（機能ごとの開発時間の月のまとめ）の、画面を持たないところ。本物の Claude・Codex は動かさない。
// --effort-probe <scripts/agent-scripts/tag.sh の場所>
// tag.sh の場所から scripts/mock-claude.py・mock-codex.py も使う（ふりが書いた会話の記録から推し量る）
// 合否の表示と終わりは main.swift で行う
func effortProbe(tagScript: String?) async {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    func jst(_ text: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)!
    }
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("effort-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: base) }
    let pairA = UUID().uuidString, pairB = UUID().uuidString

    print("== 記録: まとめ方・日の境・タグ")
    do {
        let log = EffortLog(url: base.appendingPathComponent("store/effort-log.json"))
        check(try log.load() == EffortLog.Contents(), "ファイルが無ければ空")
        // 10:00〜10:05 と 10:20〜10:30（あいだ15分）は1つの区切り。タグが無いのでワークスペースの名前
        try log.record(pair: pairA, pairName: "  画面 作り ", aiTag: nil, from: jst("2026-12-01T10:00:00+09:00"),
                       to: jst("2026-12-01T10:05:00+09:00"), calendar: calendar)
        try log.record(pair: pairA, pairName: "  画面 作り ", aiTag: nil, from: jst("2026-12-01T10:20:00+09:00"),
                       to: jst("2026-12-01T10:30:00+09:00"), calendar: calendar)
        var segments = try log.load().segments
        check(segments.count == 1 && segments[0].seconds == 15 * 60 && segments[0].tag == "画面 作り"
              && segments[0].tagOrigin == .workspace && segments[0].source == .live
              && segments[0].start == jst("2026-12-01T10:00:00+09:00") && segments[0].end == jst("2026-12-01T10:30:00+09:00"),
              "あいだ30分以内は1つの区切りに足す（15分）。タグが無ければワークスペースの名前（空白は整える）")
        // あいだ31分は別の区切り
        try log.record(pair: pairA, pairName: "画面 作り", aiTag: nil, from: jst("2026-12-01T11:01:00+09:00"),
                       to: jst("2026-12-01T11:02:00+09:00"), calendar: calendar)
        segments = try log.load().segments
        check(segments.count == 2 && segments[1].seconds == 60, "あいだが30分を超えたら新しい区切り")
        // AI のタグ（tag.sh）が来たら、そのタグの新しい区切り
        let aiTag = EffortLog.CurrentTag(tag: "工数の集計", origin: .ai, at: jst("2026-12-01T11:02:30+09:00"))
        try log.record(pair: pairA, pairName: "画面 作り", aiTag: aiTag, from: jst("2026-12-01T11:03:00+09:00"),
                       to: jst("2026-12-01T11:04:00+09:00"), calendar: calendar)
        segments = try log.load().segments
        check(segments.count == 3 && segments[2].tag == "工数の集計" && segments[2].tagOrigin == .ai,
              "AI のタグが来たら、そのタグの区切りにする（前の区切りには足さない）")
        // 日をまたぐ時間は日ごとに分ける
        try log.record(pair: pairA, pairName: "画面 作り", aiTag: aiTag, from: jst("2026-12-01T23:50:00+09:00"),
                       to: jst("2026-12-02T00:10:00+09:00"), calendar: calendar)
        segments = try log.load().segments
        check(segments.count == 5 && segments[3].seconds == 600 && segments[4].seconds == 600
              && segments[4].start == jst("2026-12-02T00:00:00+09:00"),
              "日をまたぐ20分は、10分と10分の2つの区切り（\(segments.map(\.seconds))）")
        // 持ち主の付け替え: 一番新しい区切りなら、これからの時間のタグも替える
        try log.retag(segment: segments[4].id, to: " 工数 画面 ", now: jst("2026-12-02T00:11:00+09:00"))
        var contents = try log.load()
        check(contents.segments[4].tag == "工数 画面" && contents.segments[4].tagOrigin == .human
              && contents.current[pairA] == EffortLog.CurrentTag(tag: "工数 画面", origin: .human, at: jst("2026-12-02T00:11:00+09:00")),
              "一番新しい区切りを付け替えると、これからのタグも替わる")
        // 前の AI のタグ（付け替えより古い）では戻らない
        try log.record(pair: pairA, pairName: "画面 作り", aiTag: aiTag, from: jst("2026-12-02T00:12:00+09:00"),
                       to: jst("2026-12-02T00:13:00+09:00"), calendar: calendar)
        contents = try log.load()
        check(contents.segments.count == 5 && contents.segments[4].tag == "工数 画面" && contents.segments[4].seconds == 660,
              "付け替えより古い AI のタグでは戻らず、付け替えたタグの区切りに足す（11分）")
        // 古い区切りの付け替えは、これからのタグを替えない
        try log.retag(segment: contents.segments[0].id, to: "画面の直し", now: jst("2026-12-02T00:14:00+09:00"))
        contents = try log.load()
        check(contents.segments[0].tag == "画面の直し" && contents.current[pairA]?.tag == "工数 画面",
              "古い区切りを付け替えても、これからのタグはそのまま")
        // 付け替えより新しい AI のタグが来たら、AI のタグに戻る
        let newer = EffortLog.CurrentTag(tag: "工数の集計", origin: .ai, at: jst("2026-12-02T00:15:00+09:00"))
        try log.record(pair: pairA, pairName: "画面 作り", aiTag: newer, from: jst("2026-12-02T00:16:00+09:00"),
                       to: jst("2026-12-02T00:17:00+09:00"), calendar: calendar)
        contents = try log.load()
        check(contents.segments.count == 6 && contents.segments[5].tag == "工数の集計" && contents.current[pairA]?.origin == .ai,
              "付け替えより新しい AI のタグが来たら、AI のタグにする")
        do { try log.retag(segment: contents.segments[0].id, to: "   ") ; check(false, "空のタグを受けてしまった") }
        catch { check(error as? EffortLog.Failure == .emptyTag, "空のタグは断る") }
        do { try log.retag(segment: "nothing", to: "x") ; check(false, "無い区切りを受けてしまった") }
        catch { check(error as? EffortLog.Failure == .notFound, "無い区切りは断る") }
        check(EffortLog.normalizedTag(String(repeating: "あ", count: 61)) == nil && EffortLog.normalizedTag(String(repeating: "あ", count: 60)) != nil,
              "タグは60文字まで")

        // 別のワークスペース・別の月
        try log.record(pair: pairB, pairName: "別の作業", aiTag: nil, from: jst("2026-11-30T09:00:00+09:00"),
                       to: jst("2026-11-30T10:00:00+09:00"), calendar: calendar)
        try log.record(pair: pairB, pairName: "別の作業", aiTag: nil, from: jst("2026-12-03T09:00:00+09:00"),
                       to: jst("2026-12-03T09:30:00+09:00"), calendar: calendar)
        contents = try log.load()
        let december = EffortLog.Month(year: 2026, month: 12)
        let byTag = EffortLog.totalsByTag(contents.segments, in: december, calendar: calendar)
        check(byTag.map(\.tag) == ["別の作業", "画面の直し", "工数の集計", "工数 画面", "画面 作り"]
              && byTag.map(\.seconds) == [1800, 900, 720, 660, 60],
              "12月のタグごとの秒数（多い順）: \(byTag.map { "\($0.tag)=\(Int($0.seconds))" })")
        let byPair = EffortLog.totalsByPair(contents.segments, in: december, calendar: calendar)
        check(byPair == [pairA: 2340.0, pairB: 1800.0], "12月のワークスペースごとの秒数（画面 作り: 900+60+60+600+660+60。11月の分は入らない）")
        check(EffortLog.totalsByTag(contents.segments, in: december.adding(-1), calendar: calendar).map(\.seconds) == [3600],
              "11月は別のワークスペースの1時間だけ")
        check(december.adding(1) == EffortLog.Month(year: 2027, month: 1) && december.adding(-12) == EffortLog.Month(year: 2025, month: 12),
              "月の足し引きは年をまたぐ")
        check(EffortLog.durationText(0) == "0分" && EffortLog.durationText(30) == "1分未満" && EffortLog.durationText(12 * 60) == "12分"
              && EffortLog.durationText(3 * 3600) == "3時間" && EffortLog.durationText(3 * 3600 + 25 * 60 + 59) == "3時間25分",
              "長さの文")

        // 形の違うファイルは読まず、書かない
        let broken = EffortLog(url: base.appendingPathComponent("broken/effort-log.json"))
        try fm.createDirectory(at: broken.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: broken.url)
        do { try broken.record(pair: pairA, pairName: "x", aiTag: nil, from: jst("2026-12-01T10:00:00+09:00"),
                               to: jst("2026-12-01T10:01:00+09:00"), calendar: calendar)
            check(false, "形の違うファイルに書いてしまった")
        } catch { check(error as? EffortLog.Failure == .unreadable, "形の違うファイルには書かない") }
        check((try? String(contentsOf: broken.url, encoding: .utf8)) == "not json", "形の違うファイルは、そのまま残す")
    } catch { check(false, "記録: \(error)") }

    print("== tag.json の読み方")
    check(DirectSource.aiTag(["tag": " 工数  集計 ", "updated_at": 1_700_000_000.5])
          == EffortLog.CurrentTag(tag: "工数 集計", origin: .ai, at: Date(timeIntervalSince1970: 1_700_000_000.5)), "タグと時刻を読む")
    check(DirectSource.aiTag(["tag": "  ", "updated_at": 1.0]) == nil && DirectSource.aiTag(["tag": "x"]) == nil
          && DirectSource.aiTag(nil) == nil, "空・時刻なし・ファイルなしは nil")

    if let tagScript {
        print("== tag.sh")
        let dir = base.appendingPathComponent("sh-pair")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func run(_ args: [String]) -> (code: Int32, out: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [tagScript] + args
            var env = ProcessInfo.processInfo.environment
            env["AGENT_DASHBOARD_DIR"] = dir.path
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return (-1, "") }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let tagFile = dir.appendingPathComponent("tag.json")
        let empty = run(["a"])
        check(empty.code == 0 && empty.out == "（まだタグはありません）\n" && !fm.fileExists(atPath: tagFile.path), "タグが無ければそう出し、書かない")
        let wrote = run(["b", "  工数の   集計 "])
        let dict = (try? JSONSerialization.jsonObject(with: Data(contentsOf: tagFile))) as? [String: Any]
        check(wrote.code == 0 && dict?["tag"] as? String == "工数の 集計" && dict?["by"] as? String == "b"
              && DirectSource.aiTag(dict)?.tag == "工数の 集計", "タグを書き、アプリが読める")
        let shown = run(["c"])
        check(shown.code == 0 && shown.out == "工数の 集計\n", "名前なしで今のタグを出す")
        check(run(["a", "   "]).code == 2 && run(["x", "y"]).code == 2 && run([]).code == 2
              && run(["a", String(repeating: "あ", count: 61)]).code == 2, "空・知らない役・引数なし・長すぎは断る")
        let after = (try? JSONSerialization.jsonObject(with: Data(contentsOf: tagFile))) as? [String: Any]
        check(after?["tag"] as? String == "工数の 集計", "断ったときはタグを変えない")
    }

    print("== 過去の分の推し量り")
    do {
        let lines = [
            #"{"type":"user","timestamp":"2026-12-01T01:00:00.000Z","message":{"content":"timestamp は中身"}}"#,
            #"{"type":"assistant","timestamp":"2026-12-01T01:03:00.500Z"}"#,
            #"{"timestamp": "2026-12-01T01:06:00Z","type":"event_msg"}"#,
            #"not json"#,
            #"{"type":"summary"}"#,
        ].joined(separator: "\n")
        let dates = EffortBackfill.timestamps(in: Data(lines.utf8))
        check(dates == [jst("2026-12-01T10:00:00+09:00"), jst("2026-12-01T10:03:00+09:00").addingTimeInterval(0.5),
                        jst("2026-12-01T10:06:00+09:00")],
              "各行のはじめの timestamp だけを読む（小数の秒あり・なし、空白あり。読めない行は飛ばす）")
        // 10:00, 10:03, 10:06（3分おき）→ 6分。10:20（14分あく）は足さない。10:22 → 2分（同じ区切り、あいだ30分以内）
        // 12:00, 12:04 → 4分（あいだ 1時間38分 なので別の区切り）。23:58, 00:01 → 日の境で分ける
        let sample = ["2026-12-01T10:00:00+09:00", "2026-12-01T10:03:00+09:00", "2026-12-01T10:06:00+09:00",
                      "2026-12-01T10:20:00+09:00", "2026-12-01T10:22:00+09:00", "2026-12-01T12:00:00+09:00",
                      "2026-12-01T12:04:00+09:00", "2026-12-01T23:58:00+09:00", "2026-12-02T00:01:00+09:00",
                      "2026-12-03T09:00:00+09:00", "2026-12-03T09:01:00+09:00"].map(jst)
        let found = EffortBackfill.segments(pair: pairA, pairName: "画面", dates: sample.shuffled(),
                                            before: jst("2026-12-03T00:00:00+09:00"), calendar: calendar)
        check(found.map(\.seconds) == [480, 240, 120, 60] && found.allSatisfy { $0.source == .estimated && $0.tag == "画面" && $0.tagOrigin == .workspace }
              && found[0].start == jst("2026-12-01T10:00:00+09:00") && found[0].end == jst("2026-12-01T10:22:00+09:00")
              && found[3].start == jst("2026-12-02T00:00:00+09:00"),
              "あいだ5分以内を足し、30分を超える・日が変わると分ける。before より後（12/3）は入れない（\(found.map(\.seconds))）")

        // 会話の記録の場所: Claude は projects/*/<session>.jsonl、Codex は sessions/年/月/日/rollout-*-<thread>.jsonl
        let home = base.appendingPathComponent("home")
        let session = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased()
        let claudeFile = home.appendingPathComponent(".claude/projects/-some-folder/\(session).jsonl")
        let codexFile = home.appendingPathComponent(".codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00-\(thread).jsonl")
        for file in [claudeFile, codexFile] { try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try Data([#"{"timestamp":"2026-12-01T01:00:00Z"}"#, #"{"timestamp":"2026-12-01T01:04:00Z"}"#].joined(separator: "\n").utf8).write(to: claudeFile)
        try Data([#"{"timestamp":"2026-12-01T01:02:00.000Z","type":"session_meta"}"#, #"{"timestamp":"2026-12-01T01:07:00.000Z"}"#]
            .joined(separator: "\n").utf8).write(to: codexFile)
        // macOS の一時フォルダは /var → /private/var のリンクで、見つけた場所は /private つきで返るので、両方をたどって比べる
        check(EffortBackfill.claudeLog(configFolder: home.appendingPathComponent(".claude"), session: session)?.resolvingSymlinksInPath()
              == claudeFile.resolvingSymlinksInPath(),
              "Claude の会話の記録を session_id で見つける")
        check(EffortBackfill.codexLog(home: home.appendingPathComponent(".codex"), thread: thread)?.resolvingSymlinksInPath()
              == codexFile.resolvingSymlinksInPath(),
              "Codex の会話の記録を threadId で見つける")
        check(EffortBackfill.claudeLog(configFolder: home.appendingPathComponent(".claude"), session: "../x") == nil,
              "場所に使えない形の ID では探さない")

        // 設定フォルダは、子の起動と同じ順: 選んだアカウント → アプリの環境変数 → 決まりのフォルダ
        let account = AgentAccount(name: "個人", kind: .codex, folder: "/accounts/codex-2")
        let envBoth: [String: String] = ["CLAUDE_CONFIG_DIR": "/env/claude", "CODEX_HOME": "/env/codex"]
        let byAccount: String = EffortBackfill.configFolder(kind: .codex, account: account.id, accounts: [account],
                                                            environment: envBoth, home: home).path
        check(byAccount == "/accounts/codex-2", "設定フォルダ: 選んだアカウントがいちばん先")
        let byEnvCodex: String = EffortBackfill.configFolder(kind: .codex, account: nil, accounts: [account],
                                                             environment: envBoth, home: home).path
        check(byEnvCodex == "/env/codex", "設定フォルダ: アカウントが無ければ環境変数（Codex）")
        let byEnvClaude: String = EffortBackfill.configFolder(kind: .claude, account: nil, accounts: [],
                                                              environment: envBoth, home: home).path
        check(byEnvClaude == "/env/claude", "設定フォルダ: アカウントが無ければ環境変数（Claude）")
        let emptyEnv: [String: String] = ["CLAUDE_CONFIG_DIR": ""]
        let byDefault: URL = EffortBackfill.configFolder(kind: .claude, account: nil, accounts: [], environment: emptyEnv, home: home)
        check(byDefault == home.appendingPathComponent(".claude"), "設定フォルダ: 環境変数が空なら決まりのフォルダ")
        let log = EffortLog(url: base.appendingPathComponent("backfill/effort-log.json"))
        // pairA はアプリが 10:05 から見ていた（それより前だけ推し量る）。pairB は見ていない
        try log.record(pair: pairA, pairName: "画面", aiTag: nil, from: jst("2026-12-01T10:05:00+09:00"),
                       to: jst("2026-12-01T10:06:00+09:00"), calendar: calendar)
        // StoredPair は保存の形（JSON）から作る
        func stored(_ id: String, _ name: String, _ claude: String?, _ codex: String?) throws -> StoredPair {
            var members: [[String: Any]] = [["role": "a", "kind": "claude"], ["role": "b", "kind": "codex"]]
            if let claude { members[0]["conversation"] = claude }
            if let codex { members[1]["conversation"] = codex }
            let json: [String: Any] = ["id": id, "name": name, "folder": "/tmp/\(name)", "members": members]
            return try JSONDecoder().decode(StoredPair.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let storedA = try stored(pairA, "画面", session, thread)
        let storedB = try stored(pairB, "記録なし", nil, nil)
        EffortBackfill.run(pairs: [storedA, storedB], accounts: [], log: log, now: jst("2026-12-02T00:00:00+09:00"), home: home, environment: [:],
                           calendar: calendar)
        var contents = try log.load()
        let estimated = contents.segments.filter { $0.source == .estimated }
        // 10:00(Claude) 10:02(Codex) 10:04(Claude) 10:07(Codex) を合わせ、10:05 より前: 10:00〜10:04 の4分
        check(estimated.count == 1 && estimated[0].pair == pairA && estimated[0].seconds == 240,
              "2人の時刻を合わせ、アプリが見始める前の分だけ足す（\(estimated.map(\.seconds))）")
        check(Set(contents.backfilled) == [pairA, pairB], "記録が見つからないワークスペースも済んだことにする")
        EffortBackfill.run(pairs: [storedA, storedB], accounts: [], log: log, now: jst("2026-12-02T00:00:00+09:00"), home: home, environment: [:],
                           calendar: calendar)
        contents = try log.load()
        check(contents.segments.filter { $0.source == .estimated }.count == 1, "2回目は足さない")
        check(try log.addBackfill(pair: pairA, segments: estimated) == false, "済んだワークスペースには足さない")
    } catch { check(false, "推し量り: \(error)") }

    guard let tagScript else { return }
    print("== 過去の分の推し量り: ふりの Claude・Codex が書いた会話の記録から")
    let scripts = URL(fileURLWithPath: tagScript).deletingLastPathComponent().deletingLastPathComponent()
    let mockClaude = scripts.appendingPathComponent("mock-claude.py").path, mockCodex = scripts.appendingPathComponent("mock-codex.py").path
    let claudeConfig = base.appendingPathComponent("mock-claude-config"), codexHome = base.appendingPathComponent("mock-codex-home")
    // ふりの Codex はフォルダの名前で場面を決める（pair）
    let folder = base.appendingPathComponent("mock-work/pair")
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: claudeConfig, withIntermediateDirectories: true)
        try fm.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let environment = ["MOCK_CONVERSATION_LOG": "1", "CLAUDE_CONFIG_DIR": claudeConfig.path, "CODEX_HOME": codexHome.path]
        let connections: [AgentConnection] = [
            ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "pair"], environment: environment),
            CodexConnection(executable: mockCodex, environment: environment)]
        for connection in connections {
            let log = attach(connection)
            try connection.start(folder: folder, resume: nil)
            // 2回送って、記録の時刻に1秒より長いあいだを作る
            for round in 0..<2 {
                if round > 0 { try await Task.sleep(for: .milliseconds(1200)) }
                let from = log.count
                try connection.send("hello")
                check(await log.wait(from: from, timeout: 15, isTurnEnd) != nil, "ふりの答えの終わりが来た（\(round + 1) 回目）")
            }
            await stopAndWait(connection, log, "ふり")
        }
        check(EffortBackfill.claudeLog(configFolder: claudeConfig, session: "mock-session") != nil, "ふりの Claude の会話の記録が見つかる")
        check(EffortBackfill.codexLog(home: codexHome, thread: "T1") != nil, "ふりの Codex の会話の記録が見つかる")
        let log = EffortLog(url: base.appendingPathComponent("backfill-mock/effort-log.json"))
        let json: [String: Any] = ["id": pairA, "name": "ふり", "folder": folder.path,
                                   "members": [["role": "a", "kind": "claude", "conversation": "mock-session"],
                                               ["role": "b", "kind": "codex", "conversation": "T1"]]]
        let pair = try JSONDecoder().decode(StoredPair.self, from: JSONSerialization.data(withJSONObject: json))
        EffortBackfill.run(pairs: [pair], accounts: [], log: log, now: Date().addingTimeInterval(60),
                           home: base.appendingPathComponent("no-home"),
                           environment: ["CLAUDE_CONFIG_DIR": claudeConfig.path, "CODEX_HOME": codexHome.path])
        let contents = try log.load()
        let seconds: [Double] = contents.segments.map(\.seconds)
        check(contents.segments.count == 1, "推し量った区切りは1つ（\(seconds)）")
        if let first = contents.segments.first {
            let estimated: Bool = first.source == .estimated
            let tagged: Bool = first.tag == "ふり"
            let long: Bool = first.seconds >= 2 && first.seconds < 120
            check(estimated && tagged && long, "環境変数の設定フォルダから2人の記録を読み、推定・仮のタグ・2秒以上の区切りにした")
        }
        check(contents.backfilled == [pairA], "推し量りを済んだことにした")
    } catch { check(false, "ふりの会話の記録: \(error)") }
}
