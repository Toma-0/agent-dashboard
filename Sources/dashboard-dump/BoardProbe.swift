import Foundation
import DashboardCore

// 試し用: 共有の作業表（#59・#65）の試し。本物の Claude・Codex・GitHub は使わない（利用枠を使わない）。
// --board-mock-probe <mock-claude.py> <mock-codex.py>
// 表・組の一覧・作業用の場所は、すべて一時フォルダに作る（ユーザーさんの表・組には触らない）。出すのは合否と数だけ（題・中身は出さない）
// board.sh は mock-claude.py の隣の agent-scripts/board.sh（リポジトリの写し）を動かす。合否の表示と終わりは main.swift で行う
func boardMockProbe(mockClaude: String, mockCodex: String) async {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("board-mock-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    print("== 作業表: 置く・取る・終える・戻す")
    let board = WorkBoard(url: base.appendingPathComponent("store/work-board.json"))
    let x = WorkBoard.Owner(pair: "P1", role: "a", pairName: "一つ目")
    let y = WorkBoard.Owner(pair: "P2", role: "b", pairName: "二つ目")
    do {
        let empty = try board.load()
        check(empty.isEmpty, "ファイルが無いときは空")
        let emptyExport = try board.handoffMarkdown()
        check(emptyExport.contains("## 未完了（0件）") && emptyExport.contains("## 完了（0件）"), "空の表も書き出せる")
        let emptyMirror = board.mirrorData().flatMap { try? decoder.decode([WorkBoard.Item].self, from: $0) }
        check(emptyMirror?.isEmpty == true, "ファイルが無いときは、空の表を写す")
        check(!FileManager.default.fileExists(atPath: board.url.path + ".lock"), "読むだけでは鍵のファイルを作らない")
        let first = try board.add(title: "  一つ目の作業 ", text: "中身1", by: nil)
        let second = try board.add(title: "二つ目の作業", text: "中身2", by: x)
        check(first.number == 1 && second.number == 2, "番号は 1・2 の順（\(first.number)・\(second.number)）")
        check(first.title == "一つ目の作業" && first.addedBy == nil && second.addedBy == x, "題の前後の空白を除き、置いた人を記録する")
        do { try board.add(title: " \n", text: "x", by: nil); check(false, "空の題を受けてしまった") }
        catch { check(error as? WorkBoard.Failure == .emptyTitle, "空の題は断る") }
        let took1 = try board.take(by: y)
        check(took1?.number == 1 && took1?.state == .taken && took1?.takenBy == y, "一番古い #1 を取った")
        let took2 = try board.take(by: x)
        check(took2?.number == 2, "次は #2")
        let none = try board.take(by: x)
        check(none == nil, "待っている作業が無ければ nil")
        do { try board.finish(1, by: x); check(false, "取っていない人が終えてしまった") }
        catch { check(error as? WorkBoard.Failure == .notTaker, "取っていない人は終えられない") }
        do { try board.release(9, by: x); check(false, "無い番号を戻してしまった") }
        catch { check(error as? WorkBoard.Failure == .notFound, "無い番号は notFound") }
        // 同じ組の同じ役なら、組の名前が変わっていても取った人
        try board.finish(1, by: WorkBoard.Owner(pair: "P2", role: "b", pairName: "名前を変えた"))
        try board.release(2, by: x)
        let items = try board.load()
        check(items.count == 2 && items.map(\.state) == [.done, .waiting] && items[1].takenBy == nil,
              "#1 は終わり、#2 は待ちに戻った（\(items.map(\.state.rawValue))）")
        do { try board.finish(1, by: y); check(false, "終わった作業をもう一度終えてしまった") }
        catch { check(error as? WorkBoard.Failure == .notTaker, "終わった作業は、もう終えられない") }
        let again = try board.take(by: y)
        check(again?.number == 2, "戻した #2 は、また取れる")
        try board.add(title: "三つ目", text: "前半\n後半", by: nil, now: Date(timeIntervalSince1970: 0))
        let before = try Data(contentsOf: board.url)
        let md = try board.handoffMarkdown()
        let headings = md.components(separatedBy: "\n").filter { $0.hasPrefix("##") }
        check(headings == ["## 未完了（2件）", "### #2　二つ目の作業", "### #3　三つ目", "## 完了（1件）", "### #1　一つ目の作業"],
              "作業中・待ちを番号順にまとめ、完了を後にして全件出す")
        check(md.contains("状態　作業中\n- 依頼元　一つ目（a）\n- 担当　二つ目（b）")
              && md.contains("状態　待ち\n- 依頼元　ユーザーさん\n- 担当　未割り当て")
              && md.contains("状態　完了\n- 依頼元　ユーザーさん\n- 担当　二つ目（b）"), "依頼元・担当・状態が分かる")
        check(md.contains("登録日時　1970-01-01T00:00:00Z\n- 更新日時　1970-01-01T00:00:00Z")
              && md.contains("    前半\n    後半") && md.contains("    中身1") && md.contains("    中身2"), "日時と複数行の本文を保つ")
        check((try? Data(contentsOf: board.url)) == before, "書き出しても作業表は変わらない")
        try Data("not json".utf8).write(to: board.url)
        do { _ = try board.handoffMarkdown(); check(false, "壊れた表を書き出した") }
        catch { check(error as? WorkBoard.Failure == .unreadable, "壊れた表は書き出さない") }
        do { _ = try board.load(); check(false, "壊れた表を読めてしまった") }
        catch { check(error as? WorkBoard.Failure == .unreadable, "形の違う表は unreadable") }
        do { try board.add(title: "t", text: "", by: nil); check(false, "壊れた表に書いてしまった") }
        catch { check(error as? WorkBoard.Failure == .unreadable, "形の違う表には書かない") }
        check((try? String(contentsOf: board.url, encoding: .utf8)) == "not json", "形の違う表は、そのまま残す")
        check(board.mirrorData() == nil, "形の違う表は写さない")
    } catch { check(false, "作業表: \(error)") }

    print("== board.sh: 頼みの形")
    let script = URL(fileURLWithPath: mockClaude).deletingLastPathComponent().appendingPathComponent("agent-scripts/board.sh").path
    let shDir = base.appendingPathComponent("sh-pair")
    try? FileManager.default.createDirectory(at: shDir, withIntermediateDirectories: true)
    func runBoard(_ args: [String], env extra: [String: String?] = [:]) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script] + args
        var env = ProcessInfo.processInfo.environment
        env["AGENT_DASHBOARD_DIR"] = shDir.path
        env["AGENT_DASHBOARD_AGENT"] = "b"
        for (key, value) in extra { env[key] = value }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    let shRequests = shDir.appendingPathComponent("board")
    func requests() -> [[String: Any]] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: shRequests.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        return names.compactMap {
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: shRequests.appendingPathComponent($0)))) as? [String: Any]
        }
    }
    func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: shRequests.path)) ?? []).filter { !$0.hasSuffix(".json") }
    }
    func clear() { try? FileManager.default.removeItem(at: shRequests) }
    var r = runBoard(["add", "題です", "中身です"])
    var reqs = requests()
    check(r.code == 0 && reqs.count == 1, "add: 終了コード 0・頼みが1件（\(r.code)・\(reqs.count)）")
    check(reqs.first?["op"] as? String == "add" && reqs.first?["from"] as? String == "b"
          && reqs.first?["title"] as? String == "題です" && reqs.first?["text"] as? String == "中身です" && reqs.first?.count == 4,
          "add: {op, from, title, text} の形")
    check(leftovers().isEmpty, "add: .tmp を残さない")
    clear()
    r = runBoard(["take"]); reqs = requests()
    check(r.code == 0 && reqs.count == 1 && reqs.first?["op"] as? String == "take" && reqs.first?["from"] as? String == "b"
          && reqs.first?.count == 2, "take: {op, from} の形")
    clear()
    r = runBoard(["done", "12"]); reqs = requests()
    check(r.code == 0 && reqs.count == 1 && reqs.first?["op"] as? String == "done" && reqs.first?["number"] as? Int == 12,
          "done: 番号は数で入る")
    clear()
    r = runBoard(["release", "3"]); reqs = requests()
    check(r.code == 0 && reqs.count == 1 && reqs.first?["op"] as? String == "release" && reqs.first?["number"] as? Int == 3,
          "release: 番号は数で入る")
    clear()
    let wrong: [([String], String)] = [
        (["done", "x"], "番号でない"), (["done", "0"], "番号が 0"), (["release"], "番号が無い"),
        (["add", " ", "中身"], "題が空"), (["add", "題だけ"], "中身が無い"), (["take", "1"], "take に引数"),
        (["nope"], "知らない頼み"), ([], "頼みが無い"),
    ]
    for (args, label) in wrong {
        r = runBoard(args)
        check(r.code == 2 && requests().isEmpty, "\(label) → 終了コード 2・頼みを置かない（\(r.code)）")
    }
    r = runBoard(["take"], env: ["AGENT_DASHBOARD_DIR": nil])
    check(r.code == 1 && requests().isEmpty, "ワークスペースの外（AGENT_DASHBOARD_DIR が無い）→ 終了コード 1")
    r = runBoard(["take"], env: ["AGENT_DASHBOARD_AGENT": "claude"])
    check(r.code == 1 && requests().isEmpty, "役の名前が a〜e でない → 終了コード 1")
    r = runBoard(["list"])
    check(r.code == 0 && r.out.contains("まだ写されていません"), "list: 写しが無いときは、そう出す")
    let listed = #"[{"number":1,"title":"T1","text":"x","state":"taken","takenBy":{"pair":"P","role":"a","pairName":"組"},"#
        + #""addedAt":"2026-12-09T00:00:00Z","updatedAt":"2026-12-09T00:00:00Z"},"#
        + #"{"number":2,"title":"T2","text":"y","state":"waiting","addedAt":"2026-12-09T00:00:00Z","updatedAt":"2026-12-09T00:00:00Z"}]"#
    try? listed.write(to: shDir.appendingPathComponent("board.json"), atomically: true, encoding: .utf8)
    r = runBoard(["list"])
    check(r.code == 0 && r.out == "#1 [取った] T1（組 の a）\n#2 [待ち] T2\n", "list: 1件1行（番号・状態・題・取った組と役）")
    try? "[]".write(to: shDir.appendingPathComponent("board.json"), atomically: true, encoding: .utf8)
    r = runBoard(["list"])
    check(r.code == 0 && r.out == "作業表は空です\n", "list: 空の表")

    print("== 直接の組: 作業表の頼みを片づける")
    let folder = base.appendingPathComponent("pair")   // ふりの Codex は、フォルダの名前で場面を決める
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let liveBoard = WorkBoard(url: base.appendingPathComponent("store/live-board.json"))
    let factory = DirectSource.Factory(
        claude: { ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "pair"], environment: $0) },
        codex: { CodexConnection(executable: mockCodex, environment: $0) })
    let workRoot = base.appendingPathComponent("work")
    let direct = DirectSource(store: PairStore(url: base.appendingPathComponent("store/direct-pairs.json")), factory: factory,
                              workRoot: workRoot, board: liveBoard)
    do {
        let pairId = try await direct.createPair(name: "作業表の試し", folder: folder, a: .claude, b: .codex)
        let uuid = String(pairId.dropFirst("direct:".count))
        let pairDir = workRoot.appendingPathComponent("direct-" + uuid)
        let requestDir = pairDir.appendingPathComponent("board")
        try? FileManager.default.createDirectory(at: requestDir, withIntermediateDirectories: true)
        func state() async -> PairState? { (try? await direct.snapshot())?.first { $0.id == pairId } }
        func codexStatus() async -> AgentStatus? { await state()?.members.first { $0.target.role == "b" }?.status }
        func mirror() -> [WorkBoard.Item]? {
            guard let data = try? Data(contentsOf: pairDir.appendingPathComponent("board.json")) else { return nil }
            return try? decoder.decode([WorkBoard.Item].self, from: data)
        }
        func put(_ name: String, _ json: String) {
            try? json.write(to: requestDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func names(_ sub: String?) -> [String] {
            let dir = sub.map { requestDir.appendingPathComponent($0) } ?? requestDir
            return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        }
        func items() -> [WorkBoard.Item] { (try? liveBoard.load()) ?? [] }
        func toCodex() async -> [String] {
            await direct.history(pairId: pairId).filter { $0.to == .agent(.codex) && $0.from == .unknown }.map(\.text)
        }
        check(await until(15) { await state()?.members.allSatisfy { $0.connection == .connected } == true }, "2人ともつながった")
        check(await until(5) { mirror()?.isEmpty == true }, "空の表が board.json に写された")
        let now = Int(Date().timeIntervalSince1970)

        // add（a から）
        put("\(now)-1.json", #"{"op":"add","from":"a","title":"board-item-1","text":"body-1"}"#)
        check(await until(5) { items().count == 1 && names(nil).isEmpty }, "add: 表に1件入り、頼みは片づいた")
        let added = items().first
        check(added?.number == 1 && added?.addedBy?.pair == uuid && added?.addedBy?.role == "a"
              && added?.addedBy?.pairName == "作業表の試し" && added?.state == .waiting, "add: 置いた組と役（a）を記録し、待ち")
        check(await until(5) { mirror()?.map(\.number) == [1] }, "表が変わると board.json に写し直す")
        check(names("sending").isEmpty && names("failed").isEmpty, "add: sending/・failed/ に残らない")
        if let a = await state()?.members.first(where: { $0.target.role == "a" })?.target {
            let screen = (try? await direct.readScreen(a, lines: 50)) ?? []
            check(screen.contains("▤ 作業表に #1 を置きました"), "add: 置いた人の画面に、番号だけの1行が出る（題は出さない）")
        } else { check(false, "a が見つからない") }

        // take（b から）: Codex に題と中身が届く
        put("\(now + 1)-2.json", #"{"op":"take","from":"b"}"#)
        check(await until(10) { await toCodex().contains { $0.hasPrefix("[作業表から] #1 board-item-1\nbody-1\n") } },
              "take: Codex に [作業表から] #1 の題と中身が届いた")
        // 履歴は受け取った人の役で見分ける（#64 の a・b。同じ種類が2人でも取った人にだけ出る）
        let delivered = await direct.history(pairId: pairId).filter { $0.text.hasPrefix("[作業表から] #1 ") }
        let members = await state()?.members.map(\.target) ?? []
        check(delivered.count == 1 && delivered.first?.toRole == "b" && delivered.first?.fromRole == nil,
              "take: 届けた文の履歴は1件で、受け取った役は b")
        check(members.count == 2 && members.allSatisfy { t in delivered.first?.involves(t) == (t.role == "b") },
              "take: 届けた文は b の履歴にだけ入る")
        let taken = items().first
        check(taken?.state == .taken && taken?.takenBy?.pair == uuid && taken?.takenBy?.role == "b", "take: 表では b が取った")
        check(await until(5) { names(nil).isEmpty && names("sending").isEmpty }, "take: 頼みは片づいた")
        check(await until(10) { await codexStatus() == .idle }, "Codex が待機中に戻った")

        // 待っている作業が無い take
        put("\(now + 2)-3.json", #"{"op":"take","from":"b"}"#)
        check(await until(10) { await toCodex().contains(DirectSource.boardEmptyText) }, "take: 待っている作業が無いと、そう届く")
        check(items().count == 1 && items().first?.state == .taken, "空の take では表を変えない")
        check(await until(10) { await codexStatus() == .idle }, "Codex が待機中に戻った（2回目）")

        // 取っていない a の done → failed/。表は変えない
        put("\(now + 3)-4.json", #"{"op":"done","from":"a","number":1}"#)
        check(await until(5) { names("failed").contains("\(now + 3)-4.json") }, "取っていない人の done は board/failed/ に移す")
        let warn = await direct.warning()
        check(warn?.contains("作業表の頼み") == true && warn?.contains("board-item-1") == false && warn?.contains("body-1") == false,
              "警告が出る（題・中身は入らない）")
        check(items().first?.state == .taken, "取っていない人の done では表を変えない")

        // 取った b の done
        put("\(now + 4)-5.json", #"{"op":"done","from":"b","number":1}"#)
        check(await until(5) { items().first?.state == .done && names(nil).isEmpty }, "取った b の done で終わりになった")

        // 形の違う頼み
        put("\(now + 5)-6.json", #"{"op":"take","from":"claude"}"#)
        put("\(now + 6)-7.json", #"{"op":"jump","from":"a"}"#)
        put("\(now + 7)-8.json", "not json")
        put("\(now + 8)-9.json", #"{"op":"add","from":"a","title":"  ","text":"x"}"#)
        put("\(now + 9)-10.json", #"{"op":"release","from":"b","number":"1"}"#)
        let bad = ["\(now + 5)-6.json", "\(now + 6)-7.json", "\(now + 7)-8.json", "\(now + 8)-9.json", "\(now + 9)-10.json"]
        check(await until(5) { Set(names("failed")).isSuperset(of: bad) && names(nil).isEmpty },
              "役の名前でない・知らない頼み・JSON でない・題が空・番号が数でないものは board/failed/ に移す")
        let deliveredCount = await toCodex().count
        check(deliveredCount == 2, "Codex に届いた作業表の文は2つだけ（\(deliveredCount)）")
        check(items().count == 1, "形の違う頼みでは表を変えない")

        // 閉じているあいだは片づけない
        try await direct.closePair(pairId)
        put("\(now + 10)-11.json", #"{"op":"add","from":"a","title":"while-closed","text":""}"#)
        try? await Task.sleep(for: .seconds(2))
        check(names(nil) == ["\(now + 10)-11.json"] && items().count == 1, "閉じているあいだは、頼みを残して待つ")

        // 開いたとき、sending/ に残っていた頼みは、やり直さずに failed/ に移す。残っていた頼みは片づける
        let stale = requestDir.appendingPathComponent("sending")
        try? FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try? #"{"op":"add","from":"a","title":"stale","text":""}"#.write(to: stale.appendingPathComponent("\(now)-stale.json"),
                                                                       atomically: true, encoding: .utf8)
        try await direct.openPair(pairId)
        check(names("failed").contains("\(now)-stale.json") && names("sending").isEmpty,
              "開いたとき、sending/ に残っていた頼みは、やり直さずに failed/ に移す")
        check(await until(10) { items().count == 2 && names(nil).isEmpty }, "開き直すと、残っていた頼みを片づける")
        check(!items().contains { $0.title == "stale" }, "sending/ に残っていた頼みは、表に入れない")
        check(await until(5) { mirror()?.map(\.number) == [1, 2] }, "開き直したあとも board.json に写す")
        func resumptions(_ source: DirectSource) async -> [PairMessage] {
            await source.history(pairId: pairId).filter { $0.text.hasPrefix("[作業表の再開]") }
        }
        check(await until(10) { await resumptions(direct).count == 2 }, "つなぎ直すと待ち一覧を2人に1回ずつ渡す")
        let waiting = await resumptions(direct)
        check(Set(waiting.compactMap(\.toRole)) == ["a", "b"] && waiting.allSatisfy {
            $0.text.contains("#2 [待ち] \"while-closed\"") && !$0.text.contains("board-item-1") && $0.text.contains("一覧の確認だけ")
        }, "完了は除き、担当分がなければ引き取らない")
        try await direct.closePair(pairId)

        let ownerA = WorkBoard.Owner(pair: uuid, role: "a", pairName: "以前の名前")
        let ownerB = WorkBoard.Owner(pair: uuid, role: "b", pairName: "以前の名前")
        _ = try liveBoard.take(by: ownerA)
        try liveBoard.add(title: "external", text: "only-b", by: nil)
        _ = try liveBoard.take(by: ownerB)
        try liveBoard.add(title: "foreign", text: "other-pair", by: x)
        try liveBoard.add(title: "team-next", text: "waiting-body", by: ownerA)
        let restarted = DirectSource(store: PairStore(url: base.appendingPathComponent("store/direct-pairs.json")),
                                     factory: factory, workRoot: workRoot, board: liveBoard)
        let saved = try await restarted.snapshot()
        check(saved.first?.id == pairId && saved.first?.members.allSatisfy { $0.connection != .connected } == true,
              "組を読み直すだけでは接続しない")
        check(await resumptions(restarted).isEmpty, "起動だけでは再開の文を送らない")
        try await restarted.openPair(pairId)
        check(await until(10) { await resumptions(restarted).count == 2 }, "保存した組を開くと2人に渡す")
        try? await Task.sleep(for: .seconds(2))
        let resumed = await resumptions(restarted)
        let aText = resumed.first { $0.toRole == "a" }?.text ?? ""
        let bText = resumed.first { $0.toRole == "b" }?.text ?? ""
        check(resumed.count == 2 && resumed.allSatisfy {
            $0.text.contains("#2 [作業中] \"while-closed\"") && $0.text.contains("#5 [待ち] \"team-next\"")
                && !$0.text.contains("waiting-body") && !$0.text.contains("foreign") && !$0.text.contains("board-item-1")
        }, "自分の組が登録した未完了だけを一覧にし、同じ接続で繰り返さない")
        check(aText.contains("#2 \"while-closed\"") && !aText.contains("external") && !aText.contains("only-b"),
              "組の名前が変わっても a は自分の作業だけ再開する")
        check(bText.contains("#3 \"external\"") && bText.contains("only-b") && bText.contains("続きから再開"),
              "組以外が置いた作業でも b が取った本文は b だけに渡す")
        check(items().map(\.state) == [.done, .taken, .taken, .waiting, .waiting], "再開時に作業の状態は書き換えない")
        try await restarted.closePair(pairId)
        try liveBoard.finish(3, by: ownerB)
        let previous = await resumptions(restarted).count
        try await restarted.openPair(pairId)
        check(await until(10) { await resumptions(restarted).count == previous + 2 }, "再度つなぎ直すと改めて渡す")
        let latest = await resumptions(restarted).suffix(2)
        check(latest.count == 2 && latest.allSatisfy { !$0.text.contains("only-b") }, "前回以降に完了した作業は再開しない")
        try await restarted.removePair(pairId)
    } catch { check(false, "直接の組の作業表: \(error)") }

    // 後片づけ: この試しが起動したふりの子が残っていないか（親がこの試しのものだけ。210番）
    let gone = await until(25) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(ProcessInfo.processInfo.processIdentifier), "-f", "mock-(claude|codex)\\.py"]
        p.standardOutput = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 1
    }
    check(gone, "ふりの子は残っていない")
    try? FileManager.default.removeItem(at: base)
}
