import Foundation
import DashboardCore

// 試し用: 全体の予定からの計画（Roadmap・RoadmapStore・roadmap.sh）の、画面を持たないところ。本物の Claude・Codex は動かさない。
// --roadmap-probe <scripts/agent-scripts/roadmap.sh の場所>
// 合否の表示と終わりは main.swift で行う
func roadmapProbe(script: String?) {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("roadmap-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: base) }

    print("== 計画の読み取り")
    let steps: [[String: Any]] = [
        ["number": 1, "title": "一", "text": "中身", "depends": [Int](), "owner": "", "done": true],
        ["number": 2, "title": "二", "text": "", "depends": [1], "owner": "", "done": false,
         "reminder": ["to": "x", "channel": "y", "text": "持ち主の分の下書きは読まない", "at": 1.0] as [String: Any]],
        ["number": 3, "title": "三", "text": "", "depends": [2, 3, 9], "owner": "", "done": false],
        ["number": 4, "title": "四", "text": "", "depends": [1], "owner": "デザインの人", "done": false,
         "reminder": ["to": "@someone", "channel": "#design", "text": "お願いします", "at": 1_700_000_100.25] as [String: Any]],
    ]
    let sample: [String: Any] = ["title": "計画", "source": "https://example.com/spec", "created_at": 1_700_000_000.5, "steps": steps]
    let roadmap = Roadmap.parse(sample)
    check(roadmap?.title == "計画" && roadmap?.source == "https://example.com/spec" && roadmap?.steps.map(\.number) == [1, 2, 3, 4]
          && roadmap?.createdAt == Date(timeIntervalSince1970: 1_700_000_000.5), "題・出どころ・始めた時刻・ストーリーの順を読む")
    check(roadmap?.steps[2].depends == [2], "依存は自分より上の番号だけ残す（自分・下・無い番号は捨てる）")
    check(roadmap?.steps[1].owner == nil && roadmap?.steps[1].reminder == nil && roadmap?.steps[3].owner == "デザインの人",
          "担当が空は持ち主。持ち主の分のリマインドの下書きは読まない")
    check(roadmap?.steps[3].reminder == Roadmap.Reminder(to: "@someone", channel: "#design", text: "お願いします",
                                                          at: Date(timeIntervalSince1970: 1_700_000_100.25)),
          "ほかの人の分のリマインドの下書きを読む")
    if let roadmap {
        check(roadmap.steps.map { roadmap.state(of: $0) } == [.done, .ready, .blocked, .others], "済み・着手できる・依存待ち・ほかの人の担当")
        check(roadmap.doneCount == 1, "済んだ数")
    }
    var skipped = sample
    skipped["steps"] = [["number": 2, "title": "二"] as [String: Any]]
    check(Roadmap.parse(skipped) == nil && Roadmap.parse(["title": "計画", "steps": [Any]()]) == nil && Roadmap.parse(nil) == nil,
          "番号が 1 から順でない・始めた時刻が無い・ファイルが無いときは nil")

    print("== 控え（roadmaps.json）")
    let store = RoadmapStore(url: base.appendingPathComponent("store/roadmaps.json"))
    do {
        check(try store.load().isEmpty, "ファイルが無ければ空")
        if let roadmap {
            let key = RoadmapStore.key(pairId: "direct:abc", roadmap: roadmap)
            check(key == "direct:abc|1700000000500", "鍵はワークスペースの ID と始めた時刻（ミリ秒）")
            let step = roadmap.steps[3]
            try store.update(key) { $0.workspaces["2"] = "direct:new"; return true }
            let at = step.reminder!.at.timeIntervalSince1970
            let reserved = try store.reserve(key, step: 4, at: at)
            check(reserved?.approved(step) == true && reserved?.uncertain(step) == true, "送る前の印: OK した・届いたか分からない")
            check(try store.reserve(key, step: 4, at: at) == nil, "もう OK した下書きは、もう一度は印を書かない（送らない）")
            try store.update(key) { $0.uncertainReminders?["4"] = nil; return true }
            let record = try store.load()[key]
            check(record?.workspace(for: 2) == "direct:new" && record?.workspace(for: 1) == nil, "作ったワークスペースを読み直せる")
            check(record?.approved(step) == true, "OK した下書きを読み直せる")
            let redrafted = Roadmap.Step(number: 4, title: "四", text: "", depends: [1], owner: "デザインの人", done: false,
                                         reminder: Roadmap.Reminder(to: "@someone", channel: "#design", text: "作り直し",
                                                                    at: Date(timeIntervalSince1970: 1_700_000_200)))
            check(record?.approved(redrafted) == false, "作り直した下書きは、OK していない扱い")
            check(record?.uncertain(step) == false, "届いたか分からない印は、つけたときだけ")
            try store.update(key) { $0.uncertainReminders = ["4": at]; return true }
            let marked = try store.load()[key]
            check(marked?.uncertain(step) == true && marked?.uncertain(redrafted) == false, "届いたか分からない印を読み直せる（作り直した下書きには効かない）")
        }
        // ストーリーを頼む文: 送る前に「送り始めた」を書き、残っていたら送り直さない
        try store.update("ask") { $0.pendingInstructions = ["1": "direct:w1", "2": "direct:w2"]; return true }
        check(try store.reserveInstruction("ask", step: 1, workspace: "direct:w1")?.sendingInstructions?["1"] == "direct:w1",
              "送る前に、送り始めた印を書ける")
        check(try store.reserveInstruction("ask", step: 1, workspace: "direct:w1") == nil, "送り始めた印があれば、もう一度は書かない（送り直さない）")
        check(try store.reserveInstruction("ask", step: 2, workspace: "direct:other") == nil, "まだ頼んでいないのワークスペースと違えば書かない")
        check(try store.reserveInstruction("ask", step: 3, workspace: "direct:w3") == nil, "まだ頼んでいないに無いストーリーは書かない")
        try store.releaseInstruction("ask", step: 1)
        let released = try store.load()["ask"]
        check(released?.sendingInstructions?["1"] == nil && released?.pendingInstructions?["1"] == "direct:w1",
              "送れていないと分かれば、送り始めた印だけ外す（まだ頼んでいないのまま）")
        _ = try store.reserveInstruction("ask", step: 1, workspace: "direct:w1")
        try store.finishInstruction("ask", step: 1)
        let finished = try store.load()["ask"]
        check(finished?.pendingInstructions?["1"] == nil && finished?.sendingInstructions?["1"] == nil
              && finished?.pendingInstructions?["2"] == "direct:w2", "頼み終えたら、そのストーリーの両方の印を消す（ほかは残す）")
        check(try store.finishInstruction("ask", step: 1) == nil, "もう消えていれば書かない")
        check(try store.update("other") { _ in false } == nil && (try store.load())["other"] == nil, "change が false なら書かない")
        // 別々の手順から同時に書いても、ほかの下書きの印を消さない（読んでから置き換えるまでを鍵で1つにする）
        DispatchQueue.concurrentPerform(iterations: 20) { index in
            _ = try? RoadmapStore(url: store.url).update("same") { $0.approvedReminders[String(index)] = Double(index); return true }
        }
        check(try store.load()["same"]?.approvedReminders.count == 20, "同時に書いた 20 件が全部残る")
        try Data("{".utf8).write(to: store.url)
        var threw = false
        do { _ = try store.load() } catch { threw = true }
        check(threw && (try? String(contentsOf: store.url, encoding: .utf8)) == "{", "形が違えば投げ、ファイルはそのまま")
    } catch {
        check(false, "控えを読み書きできた")
    }

    print("== AI に届ける文")
    if let roadmap {
        let other = roadmap.steps[3]
        let draft = RoadmapStore.draftRequestText(other, role: "a")
        check(draft.hasPrefix("[計画から] ストーリー #4「四」の担当は「デザインの人」さんです。")
              && draft.contains("bash ~/.claude/agent-dashboard/scripts/roadmap.sh a remind 4 \"<相手>\" \"<チャンネル>\" \"<文>\"")
              && draft.contains("Slack にはまだ送らないでください") && draft.contains("「Slack の道具がありません」"),
              "下書きを頼む文: remind の形と、まだ送らないこと・道具が無いときの返し方")
        let send = RoadmapStore.sendText(other, other.reminder!)
        check(send.hasPrefix("[計画から] 持ち主が、ストーリー #4「四」のリマインドを Slack に送ってよいと決めました。")
              && send.contains("チャンネル「#design」に、相手「@someone」") && send.hasSuffix("---\nお願いします"),
              "送ってもらう文: OK した下書きの中身をそのまま渡す")
        check(RoadmapStore.workspaceDraft(roadmap, roadmap.steps[0])
              == "計画「計画」のストーリー #1「一」を進めてください。\n出どころ: https://example.com/spec\n\n中身",
              "ワークスペースの入力欄に入れる文")
    }
    let rule = DirectSource.roadmapInstructions(environment: [DirectSource.agentEnvironment: "b"])
    check(rule.contains("bash ~/.claude/agent-dashboard/scripts/roadmap.sh b new \"<計画の名前>\" \"<出どころ>\"")
          && rule.contains("`roadmap.sh b remind <番号> \"<相手>\" \"<チャンネル>\" \"<文>\"`")
          && rule.contains("送ってよいと決めました」と届いたときだけ"), "決まりに、自分の役の名前（b）で roadmap.sh の形と、送る条件がある")
    check(rule.contains("アプリが自動でワークスペースにして頼む。開始の操作は無く") && rule.contains("\"<担当>\" \"<型のID>\"")
          && !rule.contains("- 計画を作っただけでは、ワークスペースは作らない。"),
          "決まりに、新しいプロジェクトはアプリが自動で作ること・ストーリーごとの型の書き方がある")

    guard let script else { return }
    print("== roadmap.sh")
    let dir = base.appendingPathComponent("sh-pair")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("roadmap.json")
    func run(_ args: [String]) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script] + args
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
    func read() -> Roadmap? {
        Roadmap.parse((try? Data(contentsOf: file)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] })
    }
    let empty = run(["a"])
    check(empty.code == 0 && empty.out == "（まだ計画はありません）\n" && !fm.fileExists(atPath: file.path), "計画が無ければそう出し、書かない")
    check(run(["a", "add", "題", "", "", ""]).code == 2 && !fm.fileExists(atPath: file.path), "new の前の add は断る")
    check(run(["a", "new", " 全体の  計画 ", "https://example.com/spec"]).code == 0, "new で始める")
    let first = run(["a", "add", "一", "中身\n二行目", "", ""])
    let second = run(["a", "add", "二", "", "1、#1", "デザインの人"])
    check(first.out == "#1\n" && second.out == "#2\n", "add は番号を出す")
    check(run(["a", "add", "三", "", "3", ""]).code == 2 && run(["a", "add", "三", "", "x", ""]).code == 2,
          "自分・下の番号や、番号でない依存は断る")
    check(run(["a", "remind", "1", "相手", "チャンネル", "文"]).code == 2, "持ち主の分のリマインドは断る")
    check(run(["a", "remind", "2", "@someone", "#design", "お願いします"]).code == 0, "ほかの人の分のリマインドの下書きを書く")
    check(run(["a", "done", "1"]).code == 0 && run(["a", "done", "9"]).code == 2, "done は計画にある番号だけ")
    check(run(["a", "add", "三", "", "", "", "research"]).code == 0 && run(["a", "add", "四", "", "", "", "Bad ID"]).code == 2,
          "ストーリーごとに型の ID を書ける（形が違えば断る）")
    check(run(["x", "done", "1"]).code == 2 && run([]).code == 2 && run(["a", "nope"]).code == 2, "知らない役・引数なし・知らない操作は断る")
    if let written = read() {
        check(written.title == "全体の 計画" && written.source == "https://example.com/spec", "名前の空白はまとめる")
        check(written.steps.map(\.title) == ["一", "二", "三"] && written.steps[0].text == "中身\n二行目" && written.steps[1].depends == [1]
              && written.steps[1].owner == "デザインの人", "ストーリーの中身・依存（読点と # もよい）・担当")
        check(written.steps.map { written.state(of: $0) } == [.done, .others, .ready], "done と担当が状態に出る")
        check(written.steps[2].preset == "research" && written.steps[1].preset == nil, "ストーリーの型を読める（書いていなければ nil）")
        check(written.steps[1].reminder?.to == "@someone" && written.steps[1].reminder?.channel == "#design"
              && written.steps[1].reminder?.text == "お願いします", "アプリがリマインドの下書きを読める")
    } else {
        check(false, "roadmap.sh が書いた計画をアプリが読める")
    }
    let shown = run(["b"])
    check(shown.code == 0 && shown.out == "全体の 計画（https://example.com/spec）\n[済] #1 一（担当: 持ち主）\n"
          + "[  ] #2 二（担当: デザインの人・依存: 1） ・リマインドの下書きあり\n[  ] #3 三（担当: 持ち主・型: research）\n", "役だけで今の計画を出す")
    let before = read()
    check(run(["a", "new", "次の計画", ""]).code == 0 && read()?.steps.isEmpty == true && read()?.createdAt != before?.createdAt,
          "new は前の計画を消し、始めた時刻が変わる")
}
