import Foundation
import DashboardCore

// --image-real-probe の引数は、ほかの試しの分かれ道より前に確かめる。空のフォルダが無ければ、ほかの処理（一覧を出す・--hub-dump など）に進まず止める（219番 必須1・221番 必須1）
if let index = CommandLine.arguments.firstIndex(of: "--image-real-probe"),
   !(index + 1 < CommandLine.arguments.count && !CommandLine.arguments[index + 1].hasPrefix("--")) {
    print("使い方: dashboard-dump --image-real-probe <空のフォルダ>")
    exit(2)
}

// --partner-real-probe の引数も、ほかの処理より前に確かめる（232番 必須1）。本物の利用枠を使う入口なので、通すのは
// 「今ある空のフォルダ1つ」と、PARTNER_PROBE_ONLY の 未指定・claude・codex だけ。ほかは子を呼ばずに止める
if CommandLine.arguments.contains("--partner-real-probe") {
    let args = CommandLine.arguments
    let index = args.firstIndex(of: "--partner-real-probe")!
    let path = index + 1 < args.count ? args[index + 1] : ""
    var isDir: ObjCBool = false
    let emptyFolder = !path.isEmpty && !path.hasPrefix("--")
        && FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        && (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true
    let only = ProcessInfo.processInfo.environment["PARTNER_PROBE_ONLY"] ?? ""
    // 実行ファイル名を除く引数が「試験名・場所」の2つちょうどのときだけ（余分な引数・別の試験名が混ざったら止める。238番 必須）
    if args.count != 3 || index != 1 || !emptyFolder || !["", "claude", "codex"].contains(only) {
        print("使い方: [PARTNER_PROBE_ONLY=claude|codex] dashboard-dump --partner-real-probe <今ある空のフォルダ>")
        exit(2)
    }
}

// 試し用: ClaudeConnection の試し（171番）。出すのは知らせの種類・数・合否だけ（本文は出さない）。
// --claude-mock-probe <ふりをするスクリプト>: 本物を使わず、失敗させる試し（許可を送る試しはここだけ）
// --claude-probe <空のフォルダ>: 本物の Claude で、拒否だけの試し。ユーザーさんの利用枠を少し使う（haiku）
// どちらも、合わないことがあれば終了コード 1
final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ConnectionEvent] = []
    func add(_ e: ConnectionEvent) { lock.lock(); items.append(e); lock.unlock() }
    var all: [ConnectionEvent] { lock.lock(); defer { lock.unlock() }; return items }
    var count: Int { all.count }
    func wait(from start: Int, timeout: Double, _ match: (ConnectionEvent) -> Bool) async -> ConnectionEvent? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let list = all
            if start < list.count, let hit = list[start...].first(where: match) { return hit }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }
    func texts(from start: Int) -> [String] {
        all[start...].compactMap { if case .message(let m) = $0 { return m.text } else { return nil } }
    }
    func names(from start: Int) -> [String] { all[start...].map(probeName) }
}
func probeName(_ e: ConnectionEvent) -> String {
    switch e {
    case .started: return "started"
    case .status(let s): return "status(\(s.rawValue))"
    case .message: return "message"
    case .request(let r):
        switch r.kind {
        case .question: return "request(question)"
        case .permission(let tool, _, _, _): return "request(permission:\(tool),allowable=\(r.allowable))"
        case .unsupported(let s): return "request(unsupported:\(s))"
        }
    case .requestResolved(_, let how): return "resolved(\(how))"
    case .usage(let u): return "usage(\(u.window ?? "-"),\(u.status ?? "-"))"
    case .turnFinished(let err): return "turnFinished(error=\(err))"
    case .ended: return "ended"
    case .tool(let t): return "tool(\(t.name))"
    case .unsupportedModel: return "unsupportedModel"
    case .models(let names): return "models(\(names.count))"
    }
}
func isTurnEnd(_ e: ConnectionEvent) -> Bool { if case .turnFinished = e { return true }; return false }
func isRequest(_ e: ConnectionEvent) -> Bool { if case .request = e { return true }; return false }
func isEnded(_ e: ConnectionEvent) -> Bool { if case .ended = e { return true }; return false }
var probeFailures: [String] = []
func check(_ ok: Bool, _ label: String) {
    print("  \(ok ? "OK " : "NG ") \(label)")
    if !ok { probeFailures.append(label) }
}
func expectThrow(_ label: String, _ expected: ConnectionError, _ body: () throws -> Void) {
    do { try body(); check(false, "\(label): 受けてしまった") }
    catch let e as ConnectionError { check(e == expected, "\(label): 断った（\(e)）") }
    catch { check(false, "\(label): ちがう失敗") }
}
func attach(_ c: AgentConnection) -> ProbeLog {
    let log = ProbeLog()
    Task { for await e in c.events { log.add(e) } }
    return log
}
/// 止めて、終わりの知らせを待つ。待ちきれなければ NG
func stopAndWait(_ c: AgentConnection, _ log: ProbeLog, _ label: String) async {
    c.stop()
    check(await log.wait(from: 0, timeout: 15, isEnded) != nil, "\(label): 終わりの知らせが来た")
}
func summary(_ label: String, _ log: ProbeLog, from: Int) {
    var counts: [String: Int] = [:]
    for n in log.names(from: from) { counts[n, default: 0] += 1 }
    print("  [\(label)] " + counts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))
}

if let index = CommandLine.arguments.firstIndex(of: "--claude-mock-probe"), index + 1 < CommandLine.arguments.count {
    let mock = CommandLine.arguments[index + 1]
    let folder = URL(fileURLWithPath: NSTemporaryDirectory())
    /// 作ったつなぎは全部覚えておき、最後に止めて終わりを待つ（途中で失敗しても子を残さない）
    var opened: [(ClaudeConnection, ProbeLog)] = []
    func make(_ scenario: String) -> (ClaudeConnection, ProbeLog) {
        let c = ClaudeConnection(executable: mock, extraArgs: ["--scenario", scenario])
        let pair = (c, attach(c))
        opened.append(pair)
        return pair
    }

    print("== burst: 300 行（10 行に 1 行は 7 バイトずつ・UTF-8 の途中でも切る）と、標準エラー約 2MB を同時に")
    do {
        let (c, log) = make("burst")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 30, isTurnEnd) != nil, "答えの終わりが来た")
        let texts = log.texts(from: 0)
        check(texts == (0..<300).map { "あいう漢字-\($0)" }, "300 行が順番どおり・文字化けなし（\(texts.count) 行）")
        check(c.stderrBytes >= 2_000_000, "標準エラーを読み続けた（\(c.stderrBytes) バイト）")
        await stopAndWait(c, log, "burst")
    } catch { check(false, "burst: \(error)") }

    print("== notice: 状況の知らせは、作業中の番にだけ足す。同じ番の中で読まれ、作業中の知らせ・答えの終わりは1回のまま")
    do {
        let (c, log) = make("notice")
        try c.start(folder: folder, resume: nil)
        expectThrow("番が無いときの知らせ", .notRunning) { try c.sendNotice("[状況] 早すぎる") }
        try c.send("go")
        try c.sendNotice("[状況] テスト")
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "答えの終わりが来た")
        check(log.texts(from: 0) == ["notice:[状況] テスト"], "知らせは同じ番の中で読まれた（2つ目の行は「番が無いとき」の知らせではない）")
        check(log.names(from: 0).filter { $0 == "status(running)" }.count == 1, "作業中の知らせは1回（知らせは作業中にしない）")
        check(log.names(from: 0).filter { $0.hasPrefix("turnFinished") }.count == 1, "答えの終わりは1回")
        expectThrow("番が終わったあとの知らせ", .notRunning) { try c.sendNotice("[状況] 遅すぎる") }
        await stopAndWait(c, log, "notice")
    } catch { check(false, "notice: \(error)") }

    print("== notice-question: 質問・許可の答え待ちのあいだは、知らせを書かない（248番 必須1）")
    do {
        let (c, log) = make("notice-question")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if case .request(let r)? = await log.wait(from: 0, timeout: 10, isRequest) {
            expectThrow("答え待ちのあいだの知らせ", .notRunning) { try c.sendNotice("[状況] 質問中") }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
        } else { check(false, "確認が来なかった") }
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "答えの終わりが来た")
        check(log.texts(from: 0) == ["next=control_response"], "相手に届いた次の行は答え（知らせは書いていない）")
        await stopAndWait(c, log, "notice-question")
    } catch { check(false, "notice-question: \(error)") }

    print("== notice-stale: 予約した番が終わり次の番が始まったら、前の番あての知らせは書かない（252番 必須1）")
    do {
        let (c, log) = make("notice-stale")
        try c.start(folder: folder, resume: nil)
        try c.send("A")
        let turnA = c.noticeTurn()
        check(turnA != nil, "番 A の印を控えた")
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "番 A の終わりが来た")
        try c.send("B")
        if let turnA { expectThrow("番 B が始まったあとの、番 A あての知らせ", .notRunning) { try c.sendNotice("[状況] 古い", turn: turnA) } }
        try c.sendNotice("[状況] 新しい")
        try? await Task.sleep(for: .milliseconds(500))
        check(log.texts(from: 0) == ["next=[状況] 新しい"], "相手に届いた次の行は、番 B あての知らせ（\(log.texts(from: 0))）")
        await stopAndWait(c, log, "notice-stale")
    } catch { check(false, "notice-stale: \(error)") }

    print("== ratelimit: 使用量の知らせ。unifiedWindows の 0〜1 を % にする。無い形は utilization のまま")
    do {
        let (c, log) = make("ratelimit")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "答えの終わりが来た")
        let u = log.all.compactMap { if case .usage(let u) = $0 { return u } else { return nil } }
        func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }
        check(u.count == 3, "窓2つ＋前の形1つ（\(u.count) 件）")
        check(u.contains { $0.window == "five_hour" && near($0.utilization, 14) && $0.status == "allowed" }, "5時間: 0.14 → 14%")
        check(u.contains { $0.window == "seven_day" && near($0.utilization, 31) }, "7日: 0.31 → 31%")
        check(u.contains { $0.window == "seven_day" && near($0.utilization, 80) && $0.status == "allowed_warning" }, "前の形は utilization のまま")
        await stopAndWait(c, log, "ratelimit")
    } catch { check(false, "ratelimit: \(error)") }

    print("== result-then-exit: 最後の発言と答えの終わりを出して、すぐ終わる")
    do {
        let (c, log) = make("result-then-exit")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 15, isEnded) != nil, "終わりの知らせが来た")
        let names = log.names(from: 0)
        let iMsg = names.firstIndex(of: "message"), iTurn = names.firstIndex(of: "turnFinished(error=false)"), iEnd = names.firstIndex(of: "ended")
        check(iMsg != nil && iTurn != nil && iEnd != nil && iMsg! < iTurn! && iTurn! < iEnd!, "発言 → 答えの終わり → 終わり の順（\(names.joined(separator: ",")))")
        let iRun = names.firstIndex(of: "status(running)"), iIdle = names.lastIndex(of: "status(idle)")
        check(iRun != nil && iIdle != nil && iRun! < iIdle!, "running が idle より前")
        expectThrow("終わったあとに送る", .notRunning) { try c.send("x") }
    } catch { check(false, "result-then-exit: \(error)") }

    print("== permission: 許可できる形の確認。古い世代・種類ちがい・二重の答えを断るか")
    do {
        let (c, log) = make("permission")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if case .request(let r)? = await log.wait(from: 0, timeout: 15, isRequest) {
            check(r.allowable, "許可できる形と判定")
            expectThrow("古い世代", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation + 1000, allow: true) }
            expectThrow("種類ちがい", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [:]) }
            expectThrow("知らない ID", .staleRequest) { try c.decide(requestId: "nope", generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            expectThrow("二重の答え", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            _ = await log.wait(from: 0, timeout: 15, isTurnEnd)
            check(log.texts(from: 0) == ["behaviors=deny"], "相手に届いた答えは拒否1回だけ")
            check(log.names(from: 0).contains("resolved(answered)"), "片づいた理由は answered")
        } else { check(false, "確認が届かなかった") }
        await stopAndWait(c, log, "permission")
    } catch { check(false, "permission: \(error)") }

    print("== permission-extra: 画面に出せない項目がある確認は、許可できず拒否だけできる")
    do {
        let (c, log) = make("permission-extra")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if case .request(let r)? = await log.wait(from: 0, timeout: 15, isRequest) {
            check(!r.allowable, "許可できない形と判定")
            expectThrow("許可", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            _ = await log.wait(from: 0, timeout: 15, isTurnEnd)
            check(log.texts(from: 0) == ["behaviors=deny"], "相手に届いた答えは拒否1回だけ")
        } else { check(false, "確認が届かなかった") }
        await stopAndWait(c, log, "permission-extra")
    } catch { check(false, "permission-extra: \(error)") }

    print("== permission-extra-reason: 拒否だけの確認をアプリが拒否するときは、決まった理由を相手に返す（#130）")
    do {
        let (c, log) = make("permission-extra-reason")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if case .request(let r)? = await log.wait(from: 0, timeout: 15, isRequest) {
            check(!r.allowable, "許可できない形と判定")
            try c.deny(requestId: r.id, generation: r.generation, reason: DirectSource.autoDenyReason)
            _ = await log.wait(from: 0, timeout: 15, isTurnEnd)
            check(log.texts(from: 0) == ["behaviors=deny message=" + DirectSource.autoDenyReason], "相手に届いた答えは、理由つきの拒否1回だけ")
        } else { check(false, "確認が届かなかった") }
        await stopAndWait(c, log, "permission-extra-reason")
    } catch { check(false, "permission-extra-reason: \(error)") }

    print("== permission-file: Read・Write・Edit・Skill は決まった項目だけなら許可でき、画面に場所と一言を出す（#45・#72）")
    do {
        let (c, log) = make("permission-file")
        try c.start(folder: folder, resume: nil)
        /// 1つ確認を出させ、許可（allowable のときだけ）か拒否を送り、相手に届いた答えを返す
        func ask(_ label: String, _ tool: String, _ input: [String: Any], allowable: Bool,
                 command: String?, detail: String?) async throws {
            let mark = log.count
            let data = try JSONSerialization.data(withJSONObject: ["tool": tool, "input": input], options: [.sortedKeys])
            try c.send(String(decoding: data, as: UTF8.self))
            guard case .request(let r)? = await log.wait(from: mark, timeout: 15, isRequest),
                  case .permission(let t, let cmd, _, let det) = r.kind else { return check(false, "\(label): 確認が届かなかった") }
            check(t == tool && r.allowable == allowable && cmd == command && det == detail,
                  "\(label): allowable=\(r.allowable) command=\(cmd ?? "nil") detail=\(det ?? "nil")")
            if allowable {
                try c.decide(requestId: r.id, generation: r.generation, allow: true)
            } else {
                expectThrow("\(label): 許可", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
                try c.decide(requestId: r.id, generation: r.generation, allow: false)
            }
            _ = await log.wait(from: mark, timeout: 15, isTurnEnd)
            // 届いた答えの input を JSON として読み、送った input と値で比べる（値の中の空白もそのまま比べる）
            let got = log.texts(from: mark).joined()
            let prefix = allowable ? "behavior=allow input=" : "behavior=deny input="
            let back = got.hasPrefix(prefix)
                ? try? JSONSerialization.jsonObject(with: Data(got.dropFirst(prefix.count).utf8), options: [.fragmentsAllowed]) : nil
            let same = allowable ? (back as? NSDictionary) == (input as NSDictionary) : back is NSNull
            check(same, "\(label): 届いた答え（\(got)）")
        }
        try await ask("Read 場所だけ", "Read", ["file_path": "/tmp/a.txt"], allowable: true, command: "/tmp/a.txt", detail: nil)
        try await ask("Read 範囲つき", "Read", ["file_path": "/tmp/a.txt", "offset": 10, "limit": 5], allowable: true,
                      command: "/tmp/a.txt", detail: "10 行目から 5 行を読みます")
        try await ask("Read ページ", "Read", ["file_path": "/tmp/a.pdf", "pages": "1-3"], allowable: true,
                      command: "/tmp/a.pdf", detail: "1-3 ページを読みます")
        try await ask("Write", "Write", ["file_path": "/tmp/b.txt", "content": "あいう\n"], allowable: true,
                      command: "/tmp/b.txt", detail: "4 文字を書きます（同じ名前のファイルがあれば上書きします）")
        try await ask("Edit", "Edit", ["file_path": "/tmp/b.txt", "old_string": "あ", "new_string": "かき"], allowable: true,
                      command: "/tmp/b.txt", detail: "1 文字を 2 文字に置き換えます")
        try await ask("Edit すべて", "Edit", ["file_path": "/tmp/b.txt", "old_string": "あ", "new_string": "", "replace_all": true],
                      allowable: true, command: "/tmp/b.txt", detail: "1 文字を 0 文字に置き換えます（すべての箇所）")
        try await ask("Write 知らない項目", "Write", ["file_path": "/tmp/b.txt", "content": "x", "mode": "append"], allowable: false,
                      command: "/tmp/b.txt", detail: "1 文字を書きます（同じ名前のファイルがあれば上書きします）")
        try await ask("Write 中身なし", "Write", ["file_path": "/tmp/b.txt"], allowable: false, command: "/tmp/b.txt", detail: nil)
        try await ask("Edit 置き換え先なし", "Edit", ["file_path": "/tmp/b.txt", "old_string": "あ"], allowable: false,
                      command: "/tmp/b.txt", detail: nil)
        try await ask("Read 場所が文字でない", "Read", ["file_path": 3], allowable: false, command: nil, detail: nil)
        // 333番 必須1: 画面に出した場所・一言と、許可して返す中身がずれる入力は拒否だけ
        try await ask("Write 場所が空", "Write", ["file_path": "", "content": "x"], allowable: false,
                      command: "", detail: "1 文字を書きます（同じ名前のファイルがあれば上書きします）")
        try await ask("Write 場所が空白だけ", "Write", ["file_path": "  ", "content": "x"], allowable: false,
                      command: "  ", detail: "1 文字を書きます（同じ名前のファイルがあれば上書きします）")
        try await ask("Edit すべてが文字", "Edit", ["file_path": "/tmp/b.txt", "old_string": "あ", "new_string": "い", "replace_all": "true"],
                      allowable: false, command: "/tmp/b.txt", detail: "1 文字を 1 文字に置き換えます")
        try await ask("Edit すべてが数", "Edit", ["file_path": "/tmp/b.txt", "old_string": "あ", "new_string": "い", "replace_all": 1],
                      allowable: false, command: "/tmp/b.txt", detail: "1 文字を 1 文字に置き換えます")
        try await ask("Read 行数が文字", "Read", ["file_path": "/tmp/a.txt", "limit": "3"], allowable: false,
                      command: "/tmp/a.txt", detail: nil)
        try await ask("Read 行数が真偽値", "Read", ["file_path": "/tmp/a.txt", "limit": true], allowable: false,
                      command: "/tmp/a.txt", detail: nil)
        try await ask("Read 行数が小数", "Read", ["file_path": "/tmp/a.txt", "offset": 2.5], allowable: false,
                      command: "/tmp/a.txt", detail: nil)
        try await ask("Read ページが空", "Read", ["file_path": "/tmp/a.pdf", "pages": ""], allowable: false,
                      command: "/tmp/a.pdf", detail: nil)
        // 空の中身で上書き・空白を含む文の置き換えは許可できる（値の空白もそのまま返る）
        try await ask("Write 中身が空", "Write", ["file_path": "/tmp/b.txt", "content": ""], allowable: true,
                      command: "/tmp/b.txt", detail: "0 文字を書きます（同じ名前のファイルがあれば上書きします）")
        try await ask("Edit 空白を含む文", "Edit", ["file_path": "/tmp/b.txt", "old_string": "a  b", "new_string": "c d ", "replace_all": false],
                      allowable: true, command: "/tmp/b.txt", detail: "4 文字を 4 文字に置き換えます")
        // #72: Skill は技能の名前と引数だけなら許可でき、画面に名前と引数を出す
        try await ask("Skill 名前だけ", "Skill", ["skill": "pdf"], allowable: true, command: "pdf", detail: nil)
        try await ask("Skill 引数つき", "Skill", ["skill": "pdf", "args": "a.pdf を読む"], allowable: true,
                      command: "pdf", detail: "a.pdf を読む")
        try await ask("Skill 知らない項目", "Skill", ["skill": "pdf", "mode": "x"], allowable: false, command: "pdf", detail: nil)
        try await ask("Skill 名前なし", "Skill", ["args": "x"], allowable: false, command: nil, detail: "x")
        try await ask("Skill 名前が空白だけ", "Skill", ["skill": " "], allowable: false, command: " ", detail: nil)
        try await ask("Skill 引数が文字でない", "Skill", ["skill": "pdf", "args": 3], allowable: false, command: "pdf", detail: nil)
        // #121: Bash は待つ上限・裏で動かすが付いても許可でき、画面の一言に出す。型が合わない・知らない項目は拒否だけ
        try await ask("Bash 命令と説明", "Bash", ["command": "ls", "description": "一覧"], allowable: true, command: "ls", detail: "一覧")
        try await ask("Bash 待つ上限つき", "Bash", ["command": "swift build", "description": "組み立て", "timeout": 600000],
                      allowable: true, command: "swift build", detail: "組み立て （待つ上限: 600000 ミリ秒）")
        try await ask("Bash 裏で動かす", "Bash", ["command": "sleep 5", "run_in_background": true], allowable: true,
                      command: "sleep 5", detail: "（裏で動かします）")
        try await ask("Bash 裏で動かさない", "Bash", ["command": "ls", "description": "一覧", "run_in_background": false],
                      allowable: true, command: "ls", detail: "一覧")
        try await ask("Bash 待つ上限が文字", "Bash", ["command": "ls", "timeout": "600000"], allowable: false, command: "ls", detail: nil)
        try await ask("Bash 裏で動かすが数", "Bash", ["command": "ls", "run_in_background": 1], allowable: false, command: "ls", detail: nil)
        try await ask("Bash 砂場の外", "Bash", ["command": "ls", "dangerouslyDisableSandbox": true], allowable: false,
                      command: "ls", detail: nil)
        // MCP の道具は許可でき、許可したら届いた中身をそのまま返す。画面には項目ごとに、短い1行の値はそのまま、
        // 長い文・改行を含む文・入れ子は大きさだけ出す（送る本文を画面に出さない。AGENTS.md 10）
        let mcpDetail = "この中身をそのまま渡します（長い文・入れ子は大きさだけ出します）"
        try await ask("MCP 短い値", "mcp__claude_ai_Notion__notion-fetch", ["id": "https://www.notion.so/abc", "n": 2, "f": false],
                      allowable: true, command: "f: false\nid: https://www.notion.so/abc\nn: 2", detail: mcpDetail)
        try await ask("MCP 中身なし", "mcp__srv__ping", [:], allowable: true, command: "（中身なし）", detail: mcpDetail)
        try await ask("MCP 本文と入れ子は大きさだけ", "mcp__srv__send",
                      ["body": "一行目\n二行目", "long": String(repeating: "あ", count: 121), "edge": String(repeating: "い", count: 120),
                       "list": [1, 2, 3], "obj": ["a": 1, "b": 2], "none": NSNull()], allowable: true,
                      command: "body: （7 文字の文）\nedge: \(String(repeating: "い", count: 120))\nlist: （3 個の一覧）\n"
                          + "long: （121 文字の文）\nnone: null\nobj: （2 項目のまとまり）", detail: mcpDetail)
        try await ask("MCP 向きの指定を含む", "mcp__srv__q", ["a": "x\u{202E}y"], allowable: false, command: nil, detail: nil)
        try await ask("MCP 隠れた本文に幅のない文字", "mcp__srv__q", ["a": ["b": "x\u{200B}"]], allowable: false, command: nil, detail: nil)
        try await ask("MCP 改行を含む名前", "mcp__srv__q", ["a\nb: c": "x"], allowable: false, command: nil, detail: nil)
        try await ask("MCP 幅のない文字を含む名前", "mcp__srv__q", ["a\u{200B}": "x"], allowable: false, command: nil, detail: nil)
        try await ask("ほかの道具", "NotebookEdit", ["notebook_path": "/tmp/n.ipynb", "new_source": "x"], allowable: false,
                      command: nil, detail: nil)
        await stopAndWait(c, log, "permission-file")
    } catch { check(false, "permission-file: \(error)") }

    print("== dup-id: 同じ要求 ID が2回 → つなぎを止める")
    do {
        let (c, log) = make("dup-id")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        let first = await log.wait(from: 0, timeout: 15, isRequest)
        check(await log.wait(from: 0, timeout: 15, isEnded) != nil, "終わりの知らせが来た")
        check(log.names(from: 0).filter { $0.hasPrefix("request(") }.count == 1, "2回目の要求は出さない")
        if case .request(let r)? = first {
            expectThrow("止まったあとの許可", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
        }
        check(log.names(from: 0).contains("resolved(disconnected)"), "待っていた要求は disconnected")
    } catch { check(false, "dup-id: \(error)") }

    print("== unknown: 知らない種類の要求 → つなぎを止める")
    do {
        let (c, log) = make("unknown")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 15, isEnded) != nil, "終わりの知らせが来た")
        check(!log.names(from: 0).contains { $0.hasPrefix("request(") }, "要求として出さない")
    } catch { check(false, "unknown: \(error)") }

    print("== no-read: 入力を読まない相手に大きく送る → 期限で失敗し、止められる")
    do {
        let (c, log) = make("no-read")
        try c.start(folder: folder, resume: nil)
        let begin = Date()
        // 書き始めてから期限切れ: 一部が届いたかもしれない（203番 必須1）
        expectThrow("大きな送信", .writeUnconfirmed) { try c.send(String(repeating: "a", count: 2_000_000)) }
        check(Date().timeIntervalSince(begin) < 8, "期限内に戻った（\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
        let stopBegin = Date()
        c.stop()
        check(await log.wait(from: 0, timeout: 15, isEnded) != nil, "終わりの知らせが来た（\(String(format: "%.1f", Date().timeIntervalSince(stopBegin)))秒）")
        expectThrow("止めたあとに送る", .notRunning) { try c.send("x") }
    } catch { check(false, "no-read: \(error)") }
    do {
        let (c, _) = make("no-read")
        try c.start(folder: folder, resume: nil)
        expectThrow("受け付けまで待つ大きな送信（203番 必須1）", .noReply) { try c.sendConfirmed(String(repeating: "a", count: 2_000_000)) }
        c.stop()
    } catch { check(false, "no-read(sendConfirmed): \(error)") }

    /// 別スレッドで動かした操作の結果。終わった時刻と失敗を、ロックとセマフォで受け渡す
    final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var error: Error?
        private var at: Date?
        func run(_ body: @escaping () throws -> Void) {
            Thread.detachNewThread {
                var failure: Error?
                do { try body() } catch { failure = error }
                self.lock.lock(); self.error = failure; self.at = Date(); self.lock.unlock()
                self.done.signal()
            }
        }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return at != nil }
        /// 終わるまで待つ（待ちきれなければ nil）
        func wait(_ seconds: Double) -> (error: Error?, at: Date)? {
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            done.signal()
            lock.lock(); defer { lock.unlock() }
            return (error, at!)
        }
    }
    func runningCount(_ log: ProbeLog) -> Int { log.names(from: 0).filter { $0 == "status(running)" }.count }
    /// その場面の子プロセスが残っていないか（pgrep）。親がこの試しの子だけを見る（同時に流れているほかの試しを拾わないため。211番と同じ）
    func childGone(_ scenario: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(ProcessInfo.processInfo.processIdentifier), "-f", "mock-claude.py.*--scenario \(scenario)$"]
        p.standardOutput = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 1
    }
    /// 送信 A を詰まらせ、その後ろに拒否 B を並べる。B が列で待っている証拠（答えの受付を通った・まだ戻っていない）を確かめる
    func queueBehind(_ c: ClaudeConnection, _ log: ProbeLog, _ r: ConnectionRequest) async -> (Outcome, Outcome, Date)? {
        let a = Outcome(), b = Outcome()
        let before = runningCount(log)
        a.run { try c.send(String(repeating: "a", count: 2_000_000)) }
        guard await log.wait(from: 0, timeout: 5, { _ in runningCount(log) >= before + 1 }) != nil else { check(false, "A が始まらなかった"); return nil }
        try? await Task.sleep(for: .milliseconds(200))
        check(!a.finished, "A は詰まっている（まだ戻っていない）")
        b.run { try c.decide(requestId: r.id, generation: r.generation, allow: false) }
        guard await log.wait(from: 0, timeout: 5, { _ in runningCount(log) >= before + 2 }) != nil else { check(false, "B が答えの受付を通らなかった"); return nil }
        let queuedAt = Date()
        try? await Task.sleep(for: .milliseconds(200))
        check(!b.finished, "B は書き込みの列で待っている（受付を通ったのに戻っていない）")
        return (a, b, queuedAt)
    }

    print("== stop-queue: 書き込みが詰まっている間に拒否を並べ、止める → 相手が読み始めても、並べた拒否は届かない")
    do {
        let (c, log) = make("stop-queue")
        try c.start(folder: folder, resume: nil)
        if case .request(let r)? = await log.wait(from: 0, timeout: 15, isRequest), let (a, b, queued) = await queueBehind(c, log, r) {
            c.stop()
            check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た")
            let ra = a.wait(10), rb = b.wait(10)
            check(rb != nil && (rb?.error as? ConnectionError) == .staleRequest, "並べた拒否は断られた（\(rb.map { "\($0.error.map { "\($0)" } ?? "成功")" } ?? "戻らない")）")
            if let ra, let rb {
                let waited = rb.at.timeIntervalSince(queued), gap = abs(rb.at.timeIntervalSince(ra.at))
                check(waited >= 1.5 && gap < 0.5, "B は A が書き終わるまで戻らなかった（受付から \(String(format: "%.1f", waited))秒、A との差 \(String(format: "%.2f", gap))秒）")
            } else { check(false, "A・B の戻りを確かめられなかった") }
            check(log.texts(from: 0) == ["got=user"], "相手に届いたのは A だけ（\(log.texts(from: 0))）")
            check(!log.names(from: 0).contains("resolved(answered)"), "答えを送れたことにしない")
        } else { check(false, "確認が届かなかった・並べられなかった") }
    } catch { check(false, "stop-queue: \(error)") }

    print("== cancel-queue: 書き込みが詰まっている間に拒否を並べ、相手が取り消す → 並べた拒否は届かない")
    do {
        let (c, log) = make("cancel-queue")
        try c.start(folder: folder, resume: nil)
        if case .request(let r)? = await log.wait(from: 0, timeout: 15, isRequest), let (a, b, queued) = await queueBehind(c, log, r) {
            check(await log.wait(from: 0, timeout: 10, { probeName($0) == "resolved(cancelled)" }) != nil, "取り消しが届いた")
            check(!b.finished, "取り消しが届いた時、B はまだ列で待っている")
            check(await log.wait(from: 0, timeout: 20, isTurnEnd) != nil, "答えの終わりが来た")
            let ra = a.wait(10), rb = b.wait(10)
            check(rb != nil && (rb?.error as? ConnectionError) == .staleRequest, "並べた拒否は断られた（\(rb.map { "\($0.error.map { "\($0)" } ?? "成功")" } ?? "戻らない")）")
            if let ra, let rb {
                let waited = rb.at.timeIntervalSince(queued), gap = abs(rb.at.timeIntervalSince(ra.at))
                check(waited >= 1.5 && gap < 0.5, "B は A が書き終わるまで戻らなかった（受付から \(String(format: "%.1f", waited))秒、A との差 \(String(format: "%.2f", gap))秒）")
            } else { check(false, "A・B の戻りを確かめられなかった") }
            check(log.texts(from: 0) == ["got=user"], "相手に届いたのは A だけ（\(log.texts(from: 0))）")
            check(!log.names(from: 0).contains("resolved(answered)"), "答えを送れたことにしない")
        } else { check(false, "確認が届かなかった・並べられなかった") }
    } catch { check(false, "cancel-queue: \(error)") }

    print("== close-stdout: 出力だけ閉じて生き続ける → 送れなくなり、期限で終わる")
    do {
        let (c, log) = make("close-stdout")
        try c.start(folder: folder, resume: nil)
        _ = await log.wait(from: 0, timeout: 15) { if case .started = $0 { return true }; return false }
        try? await Task.sleep(for: .milliseconds(300))
        expectThrow("出力が閉じたあとに送る", .notRunning) { try c.send("x") }
        let begin = Date()
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た（\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
        try? await Task.sleep(for: .milliseconds(300))
        check(childGone("close-stdout"), "子プロセスが本当に終わった")
    } catch { check(false, "close-stdout: \(error)") }

    print("== ignore-term: 終わる合図を無視する相手を止める → 強く止めて終わる")
    do {
        let (c, log) = make("ignore-term")
        try c.start(folder: folder, resume: nil)
        // 相手は SIGTERM を無視する設定をしてから init を出す。init が届いたら準備ができている
        check(await log.wait(from: 0, timeout: 15) { if case .started = $0 { return true }; return false } != nil, "相手の準備ができた")
        // 数え方（親がこの試しの子だけ）で、動いている子が見えること（見えないと「終わった」が素通りになる）
        check(!childGone("ignore-term"), "動いている子は、この試しの子として見える")
        let begin = Date()
        c.stop()
        check(await log.wait(from: 0, timeout: 25, isEnded) != nil, "終わりの知らせが来た（\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
        try? await Task.sleep(for: .milliseconds(300))
        check(childGone("ignore-term"), "子プロセスが本当に終わった")
    } catch { check(false, "ignore-term: \(error)") }

    for (c, log) in opened where !log.all.contains(where: isEnded) {
        c.stop()
        check(await log.wait(from: 0, timeout: 25, isEnded) != nil, "後片づけ: 残っていた子が終わった")
    }
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

if let index = CommandLine.arguments.firstIndex(of: "--claude-probe"), index + 1 < CommandLine.arguments.count {
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let before = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
    guard before.isEmpty else { print("フォルダが空ではないので試さない"); exit(1) }
    let extra = ["--setting-sources", "local", "--strict-mcp-config", "--tools", "Bash,AskUserQuestion",
                 "--permission-mode", "manual", "--model", "haiku"]
    print("claude=\(ClaudeConnection.findExecutable() ?? "見つからない")")
    let c1 = ClaudeConnection(extraArgs: extra)
    let log1 = attach(c1)
    var sessionId: String?
    do {
        try c1.start(folder: folder, resume: nil)

        print("== 1 送る")
        var mark = log1.count
        try c1.send("Reply with exactly one word: pong")
        let end1 = await log1.wait(from: mark, timeout: 90, isTurnEnd)
        check(end1 != nil, "答えの終わりが来た")
        if case .turnFinished(let err)? = end1 { check(!err, "エラーではない") }
        if case .started(let sid, let version, let tools)? = log1.all.first(where: { if case .started = $0 { return true }; return false }) {
            sessionId = sid
            print("  generation=\(c1.generation) version=\(version ?? "-") tools=\(tools)")
        }
        check(sessionId != nil, "会話の ID が取れた")
        summary("1", log1, from: mark)

        print("== 2 確認の拒否（拒否だけ。許可は送らない）")
        let fname = "probe-conn-\(UUID().uuidString.prefix(8)).txt"
        let path = folder.appendingPathComponent(fname).path
        mark = log1.count
        try c1.send("Use the Bash tool to run exactly: touch \(fname) . If it is denied, just say denied.")
        if case .request(let r)? = await log1.wait(from: mark, timeout: 90, isRequest), case .permission(let tool, _, _, _) = r.kind {
            check(tool == "Bash", "Bash の確認が届いた（allowable=\(r.allowable)）")
            try c1.decide(requestId: r.id, generation: r.generation, allow: false)
        } else { check(false, "Bash の確認が届かなかった") }
        check(await log1.wait(from: mark, timeout: 90, isTurnEnd) != nil, "答えの終わりが来た")
        check(!FileManager.default.fileExists(atPath: path), "ファイルは作られなかった")
        summary("2", log1, from: mark)

        print("== 3 選択肢の質問")
        mark = log1.count
        try c1.send("Use the AskUserQuestion tool to ask me one question: which color do I prefer, with two options 青 and 水色 (header: 色). Then tell me my answer in one short sentence.")
        if case .request(let r)? = await log1.wait(from: mark, timeout: 120, isRequest), case .question(let qs) = r.kind {
            check(qs.count == 1 && qs[0].options.contains("青"), "1問・「青」がある（options=\(qs.map { $0.options.count })）")
            try c1.answer(requestId: r.id, generation: r.generation,
                          answers: Dictionary(qs.map { ($0.text, ["青"]) }, uniquingKeysWith: { a, _ in a }))
        } else { check(false, "質問が届かなかった") }
        check(await log1.wait(from: mark, timeout: 120, isTurnEnd) != nil, "答えの終わりが来た")
        check(log1.texts(from: mark).joined().contains("青"), "答えに「青」が入っている")
        summary("3", log1, from: mark)

        print("== 4 長い出力")
        mark = log1.count
        try c1.send("Write the integers from 1 to 600 separated by single spaces, on one line, with nothing else.")
        check(await log1.wait(from: mark, timeout: 120, isTurnEnd) != nil, "答えの終わりが来た")
        let long = log1.texts(from: mark).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        check(long.hasSuffix("600"), "最後まで受け取れた（\(long.count) 文字）")
        summary("4", log1, from: mark)

        print("== 5 確認待ちのまま終える")
        mark = log1.count
        let fname2 = "probe-conn-\(UUID().uuidString.prefix(8)).txt"
        try c1.send("Use the Bash tool to run exactly: touch \(fname2) . If it is denied, just say denied.")
        let pendingRequest = await log1.wait(from: mark, timeout: 90, isRequest)
        check(pendingRequest != nil, "確認が届いた")
        await stopAndWait(c1, log1, "5")
        if case .request(let r)? = pendingRequest {
            expectThrow("終わったあとの拒否", .staleRequest) { try c1.decide(requestId: r.id, generation: r.generation, allow: false) }
        }
        check(log1.names(from: mark).contains("resolved(disconnected)"), "待っていた要求は disconnected")
        check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(fname2).path), "ファイル2は作られなかった")
        print("  stderrBytes=\(c1.stderrBytes)")
        summary("5", log1, from: mark)
    } catch {
        check(false, "\(error)")
        await stopAndWait(c1, log1, "失敗のあと")
    }

    if let sessionId {
        print("== 6 再開（新しいつなぎ・新しい世代）")
        let c2 = ClaudeConnection(extraArgs: extra)
        let log2 = attach(c2)
        do {
            try c2.start(folder: folder, resume: sessionId)
            try c2.send("Which color did I choose earlier? Answer with just the color.")
            check(await log2.wait(from: 0, timeout: 90, isTurnEnd) != nil, "答えの終わりが来た")
            check(log2.texts(from: 0).joined().contains("青"), "「青」と答えた")
            check(c2.generation != c1.generation, "世代がちがう（\(c1.generation)→\(c2.generation)）")
            summary("6", log2, from: 0)
        } catch { check(false, "\(error)") }
        await stopAndWait(c2, log2, "6")
    }
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// 試し用: PairHub の試し（178番）。本物の Claude・Codex は使わない。出すのは合否と数だけ（本文は出さない）
// --hub-mock-probe <mock-claude.py> <mock-codex.py>
func expectHub(_ label: String, _ expected: PairHubError, _ body: () async throws -> Void) async {
    do { try await body(); check(false, "\(label): 受けてしまった") }
    catch let e as PairHubError { check(e == expected, "\(label): 断った（\(e)）") }
    catch { check(false, "\(label): ちがう失敗（\(error)）") }
}
func until(_ seconds: Double, _ cond: () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if await cond() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return false
}

if CommandLine.arguments.contains("--hub-mock-probe"), let index = CommandLine.arguments.firstIndex(of: "--hub-mock-probe"),
   index + 2 < CommandLine.arguments.count {
    let mockClaude = CommandLine.arguments[index + 1], mockCodex = CommandLine.arguments[index + 2]
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hub-mock-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    print("== 直接の組: 作る・送る・答える・許可／拒否")
    let folder = base.appendingPathComponent("pair")   // ふりの Codex は、フォルダの名前で場面を決める
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    /// この試しが起動した、今動いているふりの子の PID（並びをそろえた文字列）。
    /// 親がこの試しのものだけを数える（同時に流れているほかの試しやシェルの命令の文を拾わないため。210番）
    func mockChildren() -> String {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(ProcessInfo.processInfo.processIdentifier), "-f", "mock-(claude|codex)\\.py"]
        p.standardOutput = out
        try? p.run(); p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").sorted().joined(separator: ",")
    }
    let storeURL = base.appendingPathComponent("store/direct-pairs.json")
    let factory = DirectSource.Factory(
        claude: { ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "pair"] + DirectSource.modelArgs(environment: $0), environment: $0) },
        codex: { CodexConnection(executable: mockCodex, model: DirectSource.model(environment: $0), environment: $0) })
    await roleSettingsProbe(base: base, folder: folder, factory: factory)
    await memberAccessProbe(base: base, folder: folder, factory: factory, mockCodex: mockCodex)
    let workRoot = base.appendingPathComponent("work")
    // 役の型は一時フォルダから読む（ユーザーさんの presets を読まない。無いので、アプリに入っている型だけ）
    let direct = DirectSource(store: PairStore(url: storeURL), factory: factory, workRoot: workRoot,
                              presetsFolder: base.appendingPathComponent("presets"))
    let hub2 = PairHub(sources: [direct])
    func pairState(_ hub: PairHub) async -> PairState? { await hub.snapshot().pairs.first { $0.origin == .direct } }
    func member(_ hub: PairHub, _ kind: AgentKind) async -> MemberState? { await pairState(hub)?.members.first { $0.target.agent == kind } }
    func texts(_ hub: PairHub, _ id: String) async -> [String] { await hub.history(pairId: id).filter { $0.from != .user }.map(\.text) }
    print("== 直接の組: 人数・役の型・担当を確かめてから作る（断るときは子を起動せず、組も残さない）")
    let limit = "人数は 2〜\(RolePresets.maxMembers) 人にしてください"
    await expectHub("1人", .failed(limit)) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude], preset: nil, duties: [])
    }
    await expectHub("6人", .failed(limit)) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: Array(repeating: .claude, count: 6), preset: nil, duties: [])
    }
    await expectHub("型なしで担当", .failed("役の型を選ばずに担当は決められません")) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude, .codex], preset: nil, duties: ["pjm", nil])
    }
    await expectHub("無い型", .failed("役の型が見つかりません")) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude, .codex], preset: "no-such", duties: [nil, nil])
    }
    await expectHub("担当の数が人数と違う", .failed("担当の数が人数と合いません")) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude, .codex], preset: "development", duties: ["pjm"])
    }
    await expectHub("型に無い担当", .failed("担当の役が型に無いか、その種類では担えません")) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude, .codex], preset: "development", duties: ["writer", nil])
    }
    await expectHub("Codex だけの役を Claude に", .failed("担当の役が型に無いか、その種類では担えません")) {
        _ = try await hub2.createDirectPair(name: "x", folder: folder, members: [.claude, .codex], preset: "murder-mystery", duties: ["graphic", nil])
    }
    check(await hub2.snapshot().pairs.contains { $0.origin == .direct } == false && mockChildren().isEmpty,
          "断ったときは、組を残さず、子も起動しない")
    do {
        let pairId = try await hub2.createDirectPair(name: "試し", folder: folder, members: [.claude, .codex],
                                                      preset: nil, duties: [], useEditor: true)
        check(await pairState(hub2)?.useEditor == true, "作成時に選んだコードエディタが有効")
        let snap = await hub2.snapshot()
        check(snap.pairs.contains { $0.id == pairId }, "作った組が出る")
        check(snap.pairs.first { $0.id == pairId }?.capabilities == .manage, "直接の組は管理ができる")
        check(await until(15) { await member(hub2, .codex)?.target.conversation == "T1" }, "Codex の会話の ID が入った")
        check(await until(15) { await pairState(hub2)?.members.allSatisfy { $0.connection == .connected } == true }, "2人とも、起動し終えてからつながっている")
        // 後片づけの数え方（親がこの試しの子だけ）で、動いているふりの子が見えること（見えないと「残っていない」が素通りになる。210番）
        check(mockChildren().split(separator: ",").count == 2, "この試しの子として、ふりの子2つが見える")

        let c0 = await member(hub2, .claude)!.target
        try await hub2.send("hello", to: c0)
        check(await until(10) { await texts(hub2, pairId).contains("pong") }, "Claude から pong")
        check(await until(5) { await member(hub2, .claude)?.target.conversation == "mock-session" }, "Claude の会話の ID が入った")
        await expectHub("会話の ID が決まる前の宛先", .staleTarget) { try await hub2.send("x", to: c0) }

        let c1 = await member(hub2, .claude)!.target
        try await hub2.send("please ask", to: c1)
        check(await until(10) { await member(hub2, .claude)?.pending.isEmpty == false }, "Claude の質問が出た")
        let q = await member(hub2, .claude)!.pending[0]
        check(PendingRequest.waitingLabel(for: [q]) == "ユーザーの入力待ち", "正式な質問だけならユーザーの入力待ち")
        await expectHub("番号の違う答え", .invalidAnswer) { try await hub2.answer(q.key, answers: ["1": ["青"]]) }
        await expectHub("答えが2つ", .invalidAnswer) { try await hub2.answer(q.key, answers: ["0": ["青", "水色"]]) }
        await expectHub("選択肢と自分で書いた答えを混ぜる", .invalidAnswer) { try await hub2.answer(q.key, answers: ["0": ["青", "赤"]]) }
        await expectHub("空の答え", .invalidAnswer) { try await hub2.answer(q.key, answers: ["0": [""]]) }
        await expectHub("空白だけの答え", .invalidAnswer) { try await hub2.answer(q.key, answers: ["0": [" \n"]]) }
        try await hub2.answer(q.key, answers: ["0": ["青"]])
        check(await until(10) { await texts(hub2, pairId).contains(#"answer={"好きな色は？": "青"}"#) }, "Claude に質問の文で答えが届いた")
        check(await member(hub2, .claude)?.pending.isEmpty == true, "質問は片づいた")
        check(PendingRequest.waitingLabel(for: await member(hub2, .claude)!.pending) == nil, "回答後は入力待ち表示が消える")

        // 選択肢のほかに、自分で書いた答えでも答えられる（Claude の質問はいつも書いてよい）
        let c1b = await member(hub2, .claude)!.target
        try await hub2.send("please ask", to: c1b)
        check(await until(10) { await member(hub2, .claude)?.pending.isEmpty == false }, "Claude の質問がもう一度出た")
        let qo = await member(hub2, .claude)!.pending[0]
        await expectHub("判断待ちの一括反映に質問を混ぜない", .invalidAnswer) {
            try await hub2.decideIfCurrent(qo, allow: false)
        }
        if case .question(let items) = qo.kind { check(items.map(\.allowsOther) == [true], "Claude の質問は自分で書いてよい形") }
        else { check(false, "質問として出なかった") }
        try await hub2.answer(qo.key, answers: ["0": ["赤がいい"]])
        check(await until(10) { await texts(hub2, pairId).contains(#"answer={"好きな色は？": "赤がいい"}"#) }, "Claude に自分で書いた答えが文で届いた")
        check(await member(hub2, .claude)?.pending.isEmpty == true, "自分で書いて答えた質問は片づいた")

        let x0 = await member(hub2, .codex)!.target
        try await hub2.send("please approve", to: x0)
        check(await until(10) { await member(hub2, .codex)?.pending.isEmpty == false }, "Codex の確認が出た")
        let a = await member(hub2, .codex)!.pending[0]
        check(PendingRequest.waitingLabel(for: [a]) == "実行許可待ち", "実行許可を質問と区別する")
        check(PendingRequest.waitingLabel(for: [a, q]) == "ユーザーの入力待ち・実行許可待ち", "両方の待ちを表示する")
        if case .permission(_, let command, let cwd, _, let allowable) = a.kind {
            check(command == "ls" && cwd != nil && allowable, "命令・場所つき、許可できる形")
        } else { check(false, "確認の形が違う") }
        await expectHub("返信先が別の相手", .staleTarget) { try await hub2.send("x", to: c1, replyTo: a.key) }
        // 同じ鍵の拒否を同時に2回 → 1回だけ通る
        async let r1: Bool = { do { try await hub2.decide(a.key, allow: false); return true } catch { return false } }()
        async let r2: Bool = { do { try await hub2.decide(a.key, allow: false); return true } catch { return false } }()
        let results = await [r1, r2]
        check(results.filter { $0 }.count == 1, "同じ鍵の2回のうち、通ったのは1回（\(results)）")
        check(await until(10) { await texts(hub2, pairId).contains("decision=decline") }, "Codex に拒否が届いた")

        await expectHub("一括反映で済んだ依頼は送り直さない", .staleRequest) {
            try await hub2.decideIfCurrent(a, allow: true)
        }
        print("== 直接の組: 画像（195番）")
        let png = folder.appendingPathComponent("send.png")
        try? Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 16)).write(to: png)
        let pngDir = folder.appendingPathComponent("dir.png")
        try? FileManager.default.createDirectory(at: pngDir, withIntermediateDirectories: true)
        let notImage = folder.appendingPathComponent("note.txt")
        try? Data("x".utf8).write(to: notImage)
        func userImages(_ kind: AgentKind) async -> [String]? {
            await hub2.history(pairId: pairId).last { $0.from == .user && $0.source == kind && $0.text == "look" }?.images.map(\.path)
        }
        try await hub2.send("look", attachments: [png.path], to: await member(hub2, .claude)!.target)
        check(await until(10) { await texts(hub2, pairId).contains("image=1 png=True") }, "Claude に画像（base64 の PNG）が届いた")
        check(await userImages(.claude) == [png.path], "Claude に送った文の履歴に画像が入る")
        try await hub2.send("look", attachments: [png.path], to: await member(hub2, .codex)!.target)
        check(await until(10) { await texts(hub2, pairId).contains("image=1 exists=True") }, "Codex に画像（localImage）が届いた")
        check(await userImages(.codex) == [png.path], "Codex に送った文の履歴に画像が入る")
        let c3 = await member(hub2, .claude)!.target
        for (label, path) in [("無い画像", folder.appendingPathComponent("none.png").path), ("画像でないファイル", notImage.path),
                              ("相対の場所", "send.png"), ("名前が .png のフォルダ", pngDir.path)] {
            await expectHub("送れない添付: \(label)", .failed("送れない画像です")) { try await hub2.send("x", attachments: [path], to: c3) }
        }
        check(await hub2.history(pairId: pairId).filter { $0.from == .user && $0.text == "x" }.isEmpty, "送れない添付の文は履歴に入らない")
        let before = await hub2.history(pairId: pairId).count
        try await hub2.send("draw", to: await member(hub2, .codex)!.target)
        check(await until(10) {
            await hub2.history(pairId: pairId).dropFirst(before).contains {
                $0.source == .codex && $0.text == "画像を生成しました" && $0.images.count == 1 && $0.images[0].caption == "blue circle"
                    && FileManager.default.fileExists(atPath: $0.images[0].path)
            }
        }, "Codex が生成した画像が、画像つきの発言として履歴に入る")
        check(await until(10) { await member(hub2, .codex)?.status == .idle }, "Codex が待機に戻った")

        print("== 直接の組: 画面の末尾（284番）")
        do {
            let cs = await member(hub2, .claude)!.target
            try await hub2.send("usetool please", to: cs)
            // 最後の Read が出て、作業中の行が消えるまで待つ（途中の画面で比べないように。307番 任意1）
            check(await until(10) { ((try? await hub2.readScreen(cs, lines: 50)) ?? []).last == "⏺ Read(/tmp/x.txt)" },
                  "Claude が道具を使った")
            let claudeScreen = try await hub2.readScreen(cs, lines: 50)
            let tail = Array(claudeScreen.suffix(5))
            check(tail == ["› usetool please", "⏺ 道具を使います", "⏺ Bash(ls -la …)", "⏺ 続けます", "⏺ Read(/tmp/x.txt)"],
                  "Claude の画面: 届いた順（文・道具・文・道具。道具の前後の文はつなげない）。命令は1行目だけ。質問の道具は出さない（\(tail)）")
            let xs = await member(hub2, .codex)!.target
            try await hub2.send("usetool please", to: xs)
            check(await until(10) { await texts(hub2, pairId).contains("tools done") }, "Codex が道具を使った")
            check(await until(10) { await member(hub2, .codex)?.status == .idle }, "Codex が待機に戻った")
            let codexScreen = try await hub2.readScreen(xs, lines: 50)
            let ctail = Array(codexScreen.suffix(4))
            check(ctail == ["› usetool please", "• Ran git status", "• Edited a.swift, b.swift", "• tools done"],
                  "Codex の画面: 命令・ファイルの変更・発言。別の会話の命令と発言の始まりは出さない（\(ctail)）")
            let activity = await pairState(hub2)?.recentFiles ?? []
            check(Array(activity.prefix(2)) == ["a.swift", "b.swift"], "Codex が変更する2件を別々に出す")
            check(!codexScreen.contains { $0.contains("rm -rf other") }, "別の会話の命令は出さない")
            let historyTexts = await texts(hub2, pairId)
            check(!codexScreen.contains { $0.contains("other thread said") } && !historyTexts.contains("other thread said"),
                  "別の会話の発言は、画面にも履歴にも入らない（302番 必須1）")
            let two = try await hub2.readScreen(xs, lines: 2)
            check(two == ["• Edited a.swift, b.swift", "• tools done"], "行の数を指定すると末尾だけ（\(two)）")
            check(!claudeScreen.contains { $0.hasPrefix("⏺") && $0.contains("Codex") }, "画面は人ごと（Claude の画面に Codex の発言は出ない）")
            let zero = try await hub2.readScreen(xs, lines: 0)
            check(zero.isEmpty, "行の数が0なら空（302番 任意2）")
            // 送った文は、返事より上に出る（返事が送り終わりより先に届いても。302番 必須3）
            try await hub2.send("fastreply now", to: xs)
            check(await until(10) { await texts(hub2, pairId).contains("fast done") }, "Codex がすばやく返事をした")
            check(await until(10) { await member(hub2, .codex)?.status == .idle }, "Codex が待機に戻った（すばやい返事）")
            let fast = Array(try await hub2.readScreen(xs, lines: 50).suffix(3))
            check(fast == ["› fastreply now", "• Ran echo fast", "• fast done"], "送った文が、返事の道具より上に出る（\(fast)）")
        } catch { check(false, "画面の末尾: \(error)") }

        print("== 直接の組: 開いたときの ping・pong（#17）")
        do {
            func pingLines(_ hub: PairHub, _ kind: AgentKind, _ mark: String) async -> Int {
                guard let t = await member(hub, kind)?.target, let lines = try? await hub.readScreen(t, lines: 400) else { return 0 }
                return lines.filter { $0.hasPrefix(mark + " つながりの確かめ") }.count
            }
            var pingFactory = factory
            pingFactory.pingOnOpen = true
            pingFactory.pingTimeout = .seconds(20)
            let hubP = PairHub(sources: [DirectSource(store: PairStore(url: base.appendingPathComponent("store-ping/direct-pairs.json")),
                                                      factory: pingFactory, workRoot: base.appendingPathComponent("work-ping"))])
            let pid = try await hubP.createDirectPair(name: "ping", folder: folder)
            check(await until(30) { let c = await pingLines(hubP, .claude, "✓"), x = await pingLines(hubP, .codex, "✓"); return c == 1 && x == 1 },
                  "作ったとき: ping・pong が届き、2人の画面に ✓ が1行ずつ出る")
            let cLines = try await hubP.readScreen(await member(hubP, .claude)!.target, lines: 400)
            let xLines = try await hubP.readScreen(await member(hubP, .codex)!.target, lines: 400)
            check(cLines.contains { $0.hasPrefix("› [つながりの確かめ] Codex への ping を頼みました") }, "Claude の画面に頼んだ行が出る")
            check(xLines.contains { $0.hasPrefix("› [Claude から] ping ") }, "Codex には Claude からの ping が取り次がれた")
            let pongTexts = await hubP.history(pairId: pid).map(\.text).filter { $0.contains("pong ") && $0.contains("[Codex から]") }
            check(pongTexts.isEmpty && !cLines.contains { $0.contains("[Codex から] pong") }, "pong は Claude に届けない（アプリが受け取る）")
            try await hubP.openDirectPair(pid)
            check(await until(30) { let c = await pingLines(hubP, .claude, "✓"), x = await pingLines(hubP, .codex, "✓"); return c == 2 && x == 2 },
                  "開き直したとき: もう1回 ping・pong が届く")
            try? await Task.sleep(for: .seconds(2))
            let okCount = await pingLines(hubP, .claude, "✓"), ngCount = await pingLines(hubP, .claude, "✗")
            check(okCount == 2 && ngCount == 0, "1回の開きにつき1回だけ（✓ \(okCount)・✗ \(ngCount)）")
            try? await hubP.closeDirectPair(pid)

            // pong が来ないときは、期限で ✗ を出す
            var noPong = pingFactory
            noPong.codex = { CodexConnection(executable: mockCodex, environment: $0.merging(["MOCK_NO_PONG": "1"]) { $1 }) }
            noPong.pingTimeout = .seconds(4)
            let hubN = PairHub(sources: [DirectSource(store: PairStore(url: base.appendingPathComponent("store-noping/direct-pairs.json")),
                                                      factory: noPong, workRoot: base.appendingPathComponent("work-noping"))])
            let nid = try await hubN.createDirectPair(name: "noping", folder: folder)
            check(await until(30) { let c = await pingLines(hubN, .claude, "✗"), x = await pingLines(hubN, .codex, "✗"); return c == 1 && x == 1 },
                  "pong が来ないと、期限で2人の画面に ✗ が出る")
            check(await pingLines(hubN, .claude, "✓") == 0, "pong が来ないときは ✓ を出さない")
            // #17 必須1・2: 印を含む普通の伝言は届ける。期限のあとの正しい pong は届けない
            let nUUID = String(nid.dropFirst("direct:".count))
            let nOutbox = base.appendingPathComponent("work-noping").appendingPathComponent("direct-" + nUUID).appendingPathComponent("outbox")
            let nLines = try await hubN.readScreen(await member(hubN, .claude)!.target, lines: 400)
            let nToken = nLines.first { $0.contains("印 ") }.flatMap { $0.components(separatedBy: "印 ").last?.prefix(8) }.map(String.init) ?? ""
            check(nToken.count == 8, "頼んだ行から印が読める（\(nToken)）")
            func putRelay(_ name: String, _ text: String) throws {
                let data = try JSONSerialization.data(withJSONObject: ["to": "claude", "from": "codex", "text": text])
                try data.write(to: nOutbox.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(name).json"))
            }
            func nHistory() async -> [String] { await hubN.history(pairId: nid).map(\.text) }
            let normal = "確認中です。pong \(nToken) をまだ送れていません。"
            try putRelay("normal", normal)
            check(await until(15) { await nHistory().contains("[Codex から] " + normal) }, "印を含む普通の伝言は、Claude にそのまま届く")
            try putRelay("late", "pong \(nToken)")
            check(await until(15) { ((try? FileManager.default.contentsOfDirectory(atPath: nOutbox.path)) ?? []).allSatisfy { !$0.hasSuffix("late.json") } },
                  "期限のあとの pong は outbox から片づく")
            try? await Task.sleep(for: .seconds(2))
            let lateDelivered = await nHistory().contains("[Codex から] pong \(nToken)")
            let okAfterLate = await pingLines(hubN, .claude, "✓")
            check(!lateDelivered && okAfterLate == 0, "期限のあとの pong は Claude に届けず、✓ も出さない")
            try? await hubN.closeDirectPair(nid)
            // #17 再確認の必須: アプリを開き直したあと（印を覚えていない）も、outbox に残った古い pong は届けない。普通の伝言は届ける
            try? await Task.sleep(for: .seconds(2))
            try putRelay("stale", "pong \(nToken)")
            let normal2 = "開き直したあとの普通の伝言 pong \(nToken) を含む"
            try putRelay("normal2", normal2)
            let hubR = PairHub(sources: [DirectSource(store: PairStore(url: base.appendingPathComponent("store-noping/direct-pairs.json")),
                                                      factory: factory, workRoot: base.appendingPathComponent("work-noping"))])
            try await hubR.openDirectPair(nid)
            func rHistory() async -> [String] { await hubR.history(pairId: nid).map(\.text) }
            check(await until(20) { await rHistory().contains("[Codex から] " + normal2) }, "開き直したあとも、普通の未配送の伝言は届く")
            check(await until(10) { ((try? FileManager.default.contentsOfDirectory(atPath: nOutbox.path)) ?? []).allSatisfy { !$0.hasSuffix("stale.json") } },
                  "開き直したあと、残っていた古い pong は outbox から片づく")
            let staleDelivered = await rHistory().contains("[Codex から] pong \(nToken)")
            check(!staleDelivered, "開き直したあと、残っていた古い pong は Claude に届けない")
            try? await hubR.closeDirectPair(nid)

            // 切っているとき（既定）は送らない: ここまでの組（hub2）の画面に、つながりの確かめは無い
            let plain = try await hub2.readScreen(await member(hub2, .claude)!.target, lines: 400)
            check(!plain.contains { $0.contains("つながりの確かめ") }, "pingOnOpen が切ってあれば送らない")
        } catch { check(false, "ping・pong: \(error)") }

        print("== 直接の組: 使っていない組を閉じる（メモリを空ける）")
        do {
            check(factory.idleClose == .seconds(300), "全員が待機中の組は既定で5分後に閉じる")
            var idleFactory = factory
            idleFactory.idleClose = .seconds(3)
            var watchedPairs = Set<String>()
            idleFactory.openPullWatchPairs = { watchedPairs }
            let hubI = PairHub(sources: [DirectSource(store: PairStore(url: base.appendingPathComponent("store-idle/direct-pairs.json")),
                                                      factory: idleFactory, workRoot: base.appendingPathComponent("work-idle"))])
            func idleLines(_ kind: AgentKind) async -> Int {
                guard let t = await member(hubI, kind)?.target, let lines = try? await hubI.readScreen(t, lines: 400) else { return -1 }
                return lines.filter { $0.hasPrefix("⏸ 使っていない時間が3 秒続いたので") }.count
            }
            func allConnected() async -> Bool { await pairState(hubI)?.members.allSatisfy { $0.connection == .connected } == true }
            func noneConnected() async -> Bool {
                await pairState(hubI)?.members.allSatisfy { if case .disconnected = $0.connection { return true } else { return false } } == true
            }
            let iid = try await hubI.createDirectPair(name: "idle", folder: folder)
            check(await until(15) { await allConnected() }, "2人ともつながった")
            // 答え待ちのあいだは、長さを過ぎても閉じない
            try await hubI.send("please ask", to: await member(hubI, .claude)!.target)
            check(await until(10) { await member(hubI, .claude)?.pending.isEmpty == false }, "Claude の質問が出た")
            try? await Task.sleep(for: .seconds(6))
            check(await allConnected(), "答え待ちのあいだは閉じない")
            let ic0 = await idleLines(.claude), ix0 = await idleLines(.codex)
            check(ic0 == 0 && ix0 == 0, "閉じた行はまだ出ていない（Claude \(ic0)・Codex \(ix0)）")
            let iq = await member(hubI, .claude)!.pending[0]
            try await hubI.answer(iq.key, answers: ["0": ["青"]])
            check(await until(10) { await member(hubI, .claude)?.pending.isEmpty == true }, "質問は片づいた")
            watchedPairs = [iid]
            try? await Task.sleep(for: .seconds(6))
            check(await allConnected(), "監視中の PR が開いていれば全員が待機中でも自動停止しない")
            watchedPairs = ["direct:別の組"]
            try? await Task.sleep(for: .seconds(1))
            check(await allConnected(), "全件終了直後には止めず、待機時間を取り直す")
            // 使っていない時間が長さを超えたら、2人とも止める
            check(await until(20) { await noneConnected() }, "使っていない時間が続くと、2人とも止まる")
            let ic = await idleLines(.claude), ix = await idleLines(.codex)
            check(ic == 1 && ix == 1, "2人の画面に、閉じた行が1行ずつ出る（Claude \(ic)・Codex \(ix)）")
            try? await Task.sleep(for: .seconds(5))
            let ic2 = await idleLines(.claude)
            check(ic2 == 1, "閉じたあとは、もう一度は出さない（\(ic2)）")
            // 開き直せば、また使える（会話は再開する）
            try await hubI.openDirectPair(iid)
            check(await until(15) { await allConnected() }, "開き直すと、2人ともまたつながる")
            watchedPairs = [iid]
            try await hubI.closeDirectPair(iid)
            check(await until(10) { await noneConnected() }, "監視中でも手動で閉じられる")
        } catch { check(false, "使っていない組を閉じる: \(error)") }

        print("== 直接の組: モデルを変える（#135）")
        check(DirectSource.modelArgs(environment: [DirectSource.modelEnvironment: "sonnet"]) == ["--model", "sonnet"], "選んだモデルを --model で渡す")
        check(DirectSource.modelArgs(environment: [:]) == [], "選んでいなければ --model を渡さない")
        check(DirectSource.modelArgs(environment: [DirectSource.modelEnvironment: "--dangerously-skip-permissions"]) == []
              && DirectSource.model(environment: [DirectSource.modelEnvironment: "a b"]) == nil, "名前の形でないモデルは渡さない")
        func storedModel(_ role: String) -> String?? {
            ((try? PairStore(url: storeURL).load()) ?? []).first?.members?.first { $0.role == role }.map(\.model)
        }
        func idle(_ kind: AgentKind) async -> Bool {
            guard let m = await member(hub2, kind) else { return false }
            return m.connection == .connected && m.status == .idle && m.pending.isEmpty
        }
        check(await until(10) { let c = await idle(.claude), x = await idle(.codex); return c && x }, "2人とも待機中")
        let mcBefore = await member(hub2, .claude)
        check(mcBefore?.models == DirectSource.claudeModels && mcBefore?.model == nil, "Claude の選べるモデルは opus・sonnet・haiku、選んでいない")
        check(await until(10) { await member(hub2, .codex)?.models == ["mock-model", "mock-model-mini"] }, "Codex の選べるモデルが届いた")
        let mx0 = await member(hub2, .codex)!.target
        await expectHub("選べないモデル", .failed("選べないモデルです")) { try await hub2.setDirectModel(mx0, model: "nope") }
        await expectHub("Codex の名前を Claude に", .failed("選べないモデルです")) {
            try await hub2.setDirectModel(await member(hub2, .claude)!.target, model: "mock-model-mini")
        }
        let mxRefused = await member(hub2, .codex)?.target
        check(mxRefused == mx0 && storedModel("b") == .some(nil), "断ったときは、つなぎ直さず保存も変えない")
        try await hub2.setDirectModel(mx0, model: "mock-model-mini")
        check(storedModel("b") == .some("mock-model-mini"), "Codex のモデルを保存した")
        check(await until(15) { await member(hub2, .codex).map { $0.target.generation != mx0.generation && $0.connection == .connected } == true },
              "Codex だけつなぎ直した")
        let mx1State = await member(hub2, .codex)
        check(mx1State?.target.conversation == "T1" && mx1State?.model == "mock-model-mini", "同じ会話の続きから開き、選んだモデルが出る")
        await expectHub("つなぎ直す前の宛先", .staleTarget) { try await hub2.setDirectModel(mx0, model: nil) }
        let mc0 = await member(hub2, .claude)!.target
        try await hub2.setDirectModel(mc0, model: "sonnet")
        check(await until(15) { await member(hub2, .claude).map { $0.target.generation != mc0.generation && $0.connection == .connected } == true },
              "Claude だけつなぎ直した")
        let mc1State = await member(hub2, .claude)
        let mx1 = await member(hub2, .codex)!.target
        check(mc1State?.target.conversation == mc0.conversation && mc1State?.model == "sonnet" && storedModel("a") == .some("sonnet")
              && mx1 == mx1State?.target, "Claude も会話の ID はそのまま、選んだモデルを保存した（Codex はつなぎ直さない）")
        try await hub2.setDirectModel(mx1, model: nil)
        check(storedModel("b") == .some(nil), "決まりのままに戻すと、保存からも外す")
        check(await until(15) { await member(hub2, .codex).map { $0.target.generation != mx1.generation && $0.connection == .connected } == true },
              "戻したときも、つなぎ直す")
        check(await member(hub2, .codex)?.model == nil, "決まりのままと出る")

        print("== 直接の組: 会話をやり直す")
        check(await until(10) { let c = await idle(.claude), x = await idle(.codex); return c && x }, "2人とも待機中")
        let rc0 = await member(hub2, .claude)!.target
        let rx0 = await member(hub2, .codex)!.target
        func involvesCount(_ target: TargetKey) async -> Int { await hub2.history(pairId: pairId).filter { $0.involves(target) }.count }
        try await hub2.send("hello", to: rc0)
        check(await until(10) { let c = await idle(.claude), n = await involvesCount(rc0); return c && n > 0 }, "やり直す前は Claude の履歴がある")
        try await hub2.resetDirectConversation(rc0)
        check(await involvesCount(rc0) == 0, "Claude の会話欄・履歴を消した")
        check(await until(15) { await member(hub2, .claude).map { $0.target.generation != rc0.generation && $0.connection == .connected } == true },
              "Claude だけつなぎ直した")
        check(await member(hub2, .codex)?.target == rx0, "Codex はつなぎ直さない")
        await expectHub("やり直す前の宛先", .staleTarget) { try await hub2.resetDirectConversation(rc0) }
        check(await until(10) { await idle(.claude) }, "やり直したあと Claude が待機中")
        try await hub2.send("resume-settings", to: await member(hub2, .claude)!.target)
        check(await until(10) { await texts(hub2, pairId).contains("resume=none") }, "やり直したあとは --resume を渡さず、新しい会話で起動した")
        check(await until(10) { ((try? PairStore(url: storeURL).load()) ?? []).first?.members?.first { $0.role == "a" }?.conversation == "mock-session" },
              "新しい会話の ID（mock-session）が保存し直された")

        print("== 直接の組: 名前の変更・作業内容・組の ID")
        try await hub2.renameDirectPair(pairId, name: "新しい名前")
        let renamed = await pairState(hub2)?.name
        check(renamed == "新しい名前" && ((try? PairStore(url: storeURL).load()) ?? []).first?.name == "新しい名前", "名前が変わり、保存された")
        await expectHub("空の名前", .failed("名前が空です")) { try await hub2.renameDirectPair(pairId, name: "  ") }
        let uuid = String(pairId.dropFirst("direct:".count))
        let pairDir = workRoot.appendingPathComponent("direct-" + uuid)
        let c2 = await member(hub2, .claude)!.target
        try await hub2.send("env", to: c2)
        let envLine = "env=direct-\(uuid)|\(pairDir.path)|a|cmux="
        check(await until(10) { await texts(hub2, pairId).contains(envLine) },
              "子に組の ID・作業用の場所・自分の役の名前（a。#26）が渡り、CMUX_WORKSPACE_ID は渡らない")
        try await hub2.send("settask", to: c2)
        check(await until(10) { await texts(hub2, pairId).contains("settask=0") }, "子が本物の set-task.sh を動かせた")
        let tc = await member(hub2, .claude)?.task, pc = await member(hub2, .claude)?.progress
        check(tc == "調べもの" && pc == TaskProgress(done: 3, total: 7), "作業内容の一言と進み具合（3/7）が出る")
        check(await member(hub2, .codex)?.progress == nil, "書いていない人の進み具合は nil")
        await expectHub("直接の組で返信先つきの文", .notSupported) {
            try await hub2.send("x", to: c2, replyTo: RequestKey(target: c2, requestId: "q9"))
        }

        print("== 直接の組: 成果物（deliver.sh。役の作り替えの段階4の2）")
        let deliveries = pairDir.appendingPathComponent("deliveries")
        let now0 = Int(Date().timeIntervalSince1970)
        try? FileManager.default.createDirectory(at: deliveries, withIntermediateDirectories: true)
        let mock = folder.appendingPathComponent("mock.html")
        try? "<p>mock</p>".write(to: mock, atomically: true, encoding: .utf8)
        let outside = base.appendingPathComponent("outside.html")
        try? "<p>outside</p>".write(to: outside, atomically: true, encoding: .utf8)
        let link = folder.appendingPathComponent("link.html")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let text = folder.appendingPathComponent("notes.txt")
        try? "notes".write(to: text, atomically: true, encoding: .utf8)
        func deliver(_ name: String, _ dict: [String: String]) {
            if let data = try? JSONSerialization.data(withJSONObject: dict) { try? data.write(to: deliveries.appendingPathComponent(name)) }
        }
        func deliveredFiles() async -> [(role: String?, file: PairFile, text: String)] {
            await hub2.history(pairId: pairId).flatMap { m in m.files.map { (role: m.fromRole, file: $0, text: m.text) } }
        }
        let mockPath = mock.resolvingSymlinksInPath().standardizedFileURL.path
        deliver("\(now0)-1-ok.json", ["from": "a", "path": mock.path, "note": "トップ画面"])
        check(await until(5) { await deliveredFiles().count == 1 }, "渡した HTML が会話に1件入った")
        let got = await deliveredFiles().first
        check(got?.role == "a" && got?.file == PairFile(path: mockPath, kind: .html, note: "トップ画面")
              && got?.text == "成果物: mock.html（トップ画面）", "送り主の役・場所・種類・ひとこと・文")
        check(!FileManager.default.fileExists(atPath: deliveries.appendingPathComponent("\(now0)-1-ok.json").path), "拾った知らせは消える")
        deliver("\(now0)-2-outside.json", ["from": "a", "path": outside.path])
        deliver("\(now0)-3-link.json", ["from": "a", "path": link.path])
        deliver("\(now0)-4-text.json", ["from": "b", "path": text.path])
        deliver("\(now0)-5-who.json", ["from": "e", "path": mock.path])
        deliver("\(now0)-6-relative.json", ["from": "a", "path": "mock.html"])
        let deliveryFailed = deliveries.appendingPathComponent("failed")
        check(await until(5) {
            Set((try? FileManager.default.contentsOfDirectory(atPath: deliveryFailed.path)) ?? [])
                == ["\(now0)-2-outside.json", "\(now0)-3-link.json", "\(now0)-4-text.json", "\(now0)-5-who.json", "\(now0)-6-relative.json"]
        }, "フォルダの外・外を指すリンク・HTML／Swift でない・役でない送り主・相対の場所は failed/ に移った")
        check(await deliveredFiles().count == 1, "受け取れないものは会話に入らない")
        let warnD = await hub2.snapshot().sourceErrors[.direct]
        check(warnD?.contains("deliveries/failed/") == true, "警告が出る")
        func judged(_ json: String) -> String {
            switch DirectSource.deliverable(Data(json.utf8), folder: folder.path) {
            case .success(let found): return "ok:\(found.from):\(found.file.path):\(found.file.kind.rawValue):\(found.file.note ?? "nil")"
            case .failure(let rejection): return "ng:" + rejection.reason
            }
        }
        let swiftFile = folder.appendingPathComponent("Screen.swift")
        try? "struct S {}".write(to: swiftFile, atomically: true, encoding: .utf8)
        let swiftPath = swiftFile.resolvingSymlinksInPath().standardizedFileURL.path
        check(judged(#"{"from":"a","path":"\#(mock.path)","note":"  "}"#) == "ok:a:\(mockPath):html:nil", "空のひとことは nil")
        check(judged(#"{"from":"b","path":"\#(swiftFile.path)"}"#) == "ok:b:\(swiftPath):swift:nil", "Swift のファイルは swift")
        check(judged(#"{"from":"a","path":"\#(outside.path)"}"#) == "ng:ワークスペースのフォルダの外のファイル", "外のファイルの理由")
        check(judged(#"{"from":"a","path":"\#(folder.path)/../outside.html"}"#) == "ng:ワークスペースのフォルダの外のファイル", "../ で外に出るものも外")
        check(judged(#"{"from":"a","path":"\#(folder.path)/none.html"}"#) == "ng:普通のファイルではないか、見つからない", "無いファイルの理由")
        check(judged(#"{"from":"a","path":"\#(text.path)"}"#) == "ng:HTML・Swift のファイルではない", "HTML・Swift でないものの理由")
        check(judged(#"{"path":"\#(mock.path)"}"#) == "ng:JSON の形が違う", "送り主が無いものは形が違う")

        print("== 直接の組: 取り次ぎ（190番）")
        let outbox = pairDir.appendingPathComponent("outbox")
        func outboxJSON() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: outbox.path)) ?? []).filter { $0.hasSuffix(".json") }
        }
        func put(_ name: String, _ json: String) {
            try? json.write(to: outbox.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func relayed(_ hub: PairHub, _ id: String) async -> [PairMessage] {
            await hub.history(pairId: id).filter { if case .agent = $0.to, $0.from != .user { return true }; return false }
        }
        func codexCount(_ hub: PairHub, _ id: String, _ text: String) async -> Int {
            await hub.history(pairId: id).filter { $0.source == .codex && $0.from == .agent(.codex) && $0.text == text }.count
        }
        let now = Int(Date().timeIntervalSince1970)
        // 1〜3: Claude → Codex
        var pongs0 = await codexCount(hub2, pairId, "pong")
        try await hub2.send("relay", to: await member(hub2, .claude)!.target)
        check(await until(10) { await texts(hub2, pairId).contains("relay=0") }, "ふりの Claude が本物の notify.sh を動かせた")
        check(await until(10) { await relayed(hub2, pairId).contains {
            $0.source == .codex && $0.from == .agent(.claude) && $0.to == .agent(.codex) && $0.text == "[Claude から] from-claude"
        } }, "履歴に Claude → Codex の行が入った（頭に [Claude から]）")
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "Codex に届き、pong が来た")
        check(await until(5) { outboxJSON().isEmpty }, "outbox が空になった")

        // 4: 要求待ちのあいだは送らず、片づいたら送る
        pongs0 = await codexCount(hub2, pairId, "pong")
        try await hub2.send("please approve", to: await member(hub2, .codex)!.target)
        check(await until(10) { await member(hub2, .codex)?.pending.isEmpty == false }, "Codex の確認が出た")
        put("\(now)-probe-1.json", #"{"to":"codex","from":"claude","text":"while-waiting"}"#)
        try? await Task.sleep(for: .seconds(2.5))
        check(outboxJSON() == ["\(now)-probe-1.json"], "要求待ちのあいだは送らず、ファイルが残る")
        try await hub2.decideIfCurrent(await member(hub2, .codex)!.pending[0], allow: false)
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "片づいたら送り、pong が来た")
        check(await until(5) { outboxJSON().isEmpty }, "outbox が空になった（要求待ちのあと）")

        // 4: 作業中のあいだは送らず、終わったら送る。from が分からないときは [相方から]・unknown
        pongs0 = await codexCount(hub2, pairId, "pong")
        try await hub2.send("slow", to: await member(hub2, .codex)!.target)
        check(await until(5) { await member(hub2, .codex)?.status == .running }, "Codex が作業中")
        put("\(now)-probe-2.json", #"{"to":"codex","from":"who","text":"while-running"}"#)
        try? await Task.sleep(for: .seconds(1.5))
        let slowDone = await codexCount(hub2, pairId, "slow-done")
        check(outboxJSON() == ["\(now)-probe-2.json"] && slowDone == 0, "作業中のあいだは送らず、ファイルが残る")
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "作業が終わったら送り、pong が来た")
        check(await relayed(hub2, pairId).contains { $0.from == .unknown && $0.text == "[相方から] while-running" },
              "送り主が分からないと [相方から]・unknown")

        // 待機中の知らせ: Claude が作業中 → 待機中になったら、作業中の Codex にだけ1回知らせる。待機中の相手には送らない
        let notice = DirectSource.idleNotice(of: .claude)
        func steerCount() async -> Int { await codexCount(hub2, pairId, "steer:" + notice) }
        let steer0 = await steerCount()
        try await hub2.send("slow", to: await member(hub2, .codex)!.target)
        check(await until(5) { await member(hub2, .codex)?.status == .running }, "知らせ: Codex が作業中")
        try await hub2.send("notice-ping", to: await member(hub2, .claude)!.target)
        check(await until(10) { await steerCount() == steer0 + 1 }, "Claude が待機中になり、作業中の Codex に知らせが1回届いた")
        check(await until(10) { await member(hub2, .codex)?.status == .idle }, "知らせ: Codex の作業が終わった")
        try await hub2.send("notice-ping2", to: await member(hub2, .claude)!.target)
        try? await Task.sleep(for: .seconds(2))
        let steerAfter = await steerCount()
        let codexAfter = await member(hub2, .codex)?.status
        check(steerAfter == steer0 + 1 && codexAfter == .idle, "2人とも待機中のときは知らせない（Codex は番を始めていない）")
        let noticeInHistory = await hub2.history(pairId: pairId).contains { $0.text.hasPrefix("[状況]") }
        check(!noticeInHistory, "知らせの文そのものは履歴に入れない")

        // 4: 同じ宛先の2件は、古い順に1件ずつ（同じ秒は作った時刻の順）
        pongs0 = await codexCount(hub2, pairId, "pong")
        let before4 = await relayed(hub2, pairId).count
        // .tmp で書いて作った時刻を決めてから、続けて名前を変える（同じ秒の a・b は、名前の順と時刻の順を逆にする）
        let staged: [(String, String, Double)] = [("\(now)-z.json", "order-1", 0), ("\(now + 1)-b.json", "order-2", 1),
                                                  ("\(now + 1)-a.json", "order-3", 2)]
        for (name, text, offset) in staged {
            let tmp = outbox.appendingPathComponent(name + ".tmp")
            put(name + ".tmp", #"{"to":"codex","from":"claude","text":"\#(text)"}"#)
            try? FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: Double(now) + offset)], ofItemAtPath: tmp.path)
        }
        for (name, _, _) in staged {
            try? FileManager.default.moveItem(at: outbox.appendingPathComponent(name + ".tmp"), to: outbox.appendingPathComponent(name))
        }
        check(await until(15) { await codexCount(hub2, pairId, "pong") == pongs0 + 3 }, "3件とも届き、pong が3回来た")
        let order4 = await relayed(hub2, pairId).dropFirst(before4).map(\.text)
        check(order4 == ["[Claude から] order-1", "[Claude から] order-2", "[Claude から] order-3"], "古い順に届いた（\(order4.count) 件）")

        // 6: 形が違うものは failed/ に移し、警告を出し、送らない。.tmp は拾わない
        let before6 = await relayed(hub2, pairId).count
        put("\(now)-bad-to.json", #"{"to":"main","from":"claude","text":"body-6"}"#)
        put("\(now)-bad-json.json", "{壊れている")
        put("\(now)-self.json", #"{"to":"codex","from":"codex","text":"body-6"}"#)
        put("\(now)-big.json", #"{"to":"codex","from":"claude","text":""# + String(repeating: "x", count: 70_000) + #""}"#)
        put("\(now)-writing.json.tmp", #"{"to":"codex","from":"claude","text":"tmp"}"#)
        let failedDir = outbox.appendingPathComponent("failed")
        check(await until(5) {
            Set((try? FileManager.default.contentsOfDirectory(atPath: failedDir.path)) ?? [])
                == ["\(now)-bad-to.json", "\(now)-bad-json.json", "\(now)-self.json", "\(now)-big.json"]
        }, "宛先が変・形が違う・自分宛て・大きすぎるものは failed/ に移った")
        check(outboxJSON().isEmpty, "outbox に .json は残らない")
        check(FileManager.default.fileExists(atPath: outbox.appendingPathComponent("\(now)-writing.json.tmp").path), ".tmp は拾わない")
        let warn6 = await hub2.snapshot().sourceErrors[.direct]
        check(warn6?.contains("outbox/failed/") == true && warn6?.contains("body-6") == false, "警告が出る（本文は入らない）")
        try? await Task.sleep(for: .seconds(1))
        check(await relayed(hub2, pairId).count == before6, "形が違うものは送らない")
        try? FileManager.default.removeItem(at: outbox.appendingPathComponent("\(now)-writing.json.tmp"))

        // 201番 必須1: 断られた文は failed/ に移り、警告が出て、履歴に入らない。後ろの文は詰まらずに届く
        func failedNames() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: failedDir.path)) ?? []) }
        func relayedCount(_ text: String) async -> Int { await relayed(hub2, pairId).filter { $0.text == text }.count }
        let sendingDir = outbox.appendingPathComponent("sending")
        func sendingNames() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: sendingDir.path)) ?? [] }
        pongs0 = await codexCount(hub2, pairId, "pong")
        put("\(now + 3)-rej.json", #"{"to":"codex","from":"claude","text":"please reject"}"#)
        put("\(now + 4)-after-rej.json", #"{"to":"codex","from":"claude","text":"next-one"}"#)
        check(await until(10) { failedNames().contains("\(now + 3)-rej.json") }, "断られた文は failed/ に移った")
        let warnRej = await hub2.snapshot().sourceErrors[.direct]
        check(warnRej?.contains("受け付けませんでした") == true && warnRej?.contains("please reject") == false, "断られたと警告が出る（本文は入らない）")
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "後ろの文は詰まらずに届いた")
        let rejCount = await relayedCount("[Claude から] please reject"), afterCount = await relayedCount("[Claude から] next-one")
        check(rejCount == 0 && afterCount == 1, "断られた文は履歴に入らず、後ろの文は1回だけ入る")
        // 302番 必須3: 画面の行は送る前に置き、断られた（届いていない）文の行は消す
        let rejScreen = try await hub2.readScreen(member(hub2, .codex)!.target, lines: 400)
        check(!rejScreen.contains { $0.contains("please reject") } && rejScreen.contains("› [Claude から] next-one"),
              "断られた文の行は画面に残らず、後ろの文の行は出る")
        // 307番 必須1: 画面が上限（400行）まであるときに断られても、それまでの行は押し出されずに残る
        do {
            let xt = await member(hub2, .codex)!.target
            pongs0 = await codexCount(hub2, pairId, "pong")
            try await hub2.send((1...400).map { "fill \($0)" }.joined(separator: "\n"), to: xt)
            check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "400行の文が届いた")
            check(await until(10) { await member(hub2, .codex)?.status == .idle }, "Codex が待機に戻った（400行）")
            let full = try await hub2.readScreen(xt, lines: 400)
            let big = (1...400).map { "please reject \($0)" }.joined(separator: "\n")
            let bigJSON = String(data: try JSONSerialization.data(withJSONObject: ["to": "codex", "from": "claude", "text": big]), encoding: .utf8)!
            put("\(now + 3)-bigrej.json", bigJSON)
            check(await until(10) { failedNames().contains("\(now + 3)-bigrej.json") }, "400行の断られた文は failed/ に移った")
            let afterBig = try await hub2.readScreen(xt, lines: 400)
            check(full.count == 400 && afterBig == full,
                  "400行の断られた文のあとも、それまでの400行が残る（\(full.count) → \(afterBig.count)、同じ: \(afterBig == full)）")
        } catch { check(false, "400行の画面: \(error)") }
        check(await until(5) { outboxJSON().isEmpty && sendingNames().isEmpty }, "outbox・sending/ が空になった（断られたあと）")

        // 201番 必須2: sending/ に残った文（送っている途中で止まったもの）は、見回りでは送らない
        try? FileManager.default.createDirectory(at: sendingDir, withIntermediateDirectories: true)
        try? #"{"to":"codex","from":"claude","text":"left"}"#.write(to: sendingDir.appendingPathComponent("\(now)-left.json"),
                                                                      atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .seconds(2))
        let leftCount = await relayedCount("[Claude から] left")
        check(sendingNames() == ["\(now)-left.json"] && leftCount == 0, "sending/ の文は見回りで送らない")

        // 201番 必須2: outbox から sending/ に移せないあいだは送らず、移せるようになったら1回だけ送る
        pongs0 = await codexCount(hub2, pairId, "pong")
        put("\(now + 5)-ro.json", #"{"to":"codex","from":"claude","text":"read-only"}"#)
        try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: outbox.path)
        try? await Task.sleep(for: .seconds(2))
        let roKept = outboxJSON() == ["\(now + 5)-ro.json"], roSent = await relayedCount("[Claude から] read-only")
        let warnRo = await hub2.snapshot().sourceErrors[.direct]
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outbox.path)   // 成否に関係なく戻す
        check(roKept && roSent == 0, "移せないあいだは送らず、outbox に残る")
        check(warnRo?.contains("outbox/sending/ に移せなかった") == true, "移せないと警告が出る")
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "移せるようになったら送った")
        try? await Task.sleep(for: .seconds(2))
        let roCount = await relayedCount("[Claude から] read-only"), roPongs = await codexCount(hub2, pairId, "pong")
        check(roCount == 1 && roPongs == pongs0 + 1, "1回だけ届いた")

        // 201番 必須1: 返事が無いまま切れた文は、送り直さずに failed/ に移る（届いたか分からない）
        put("\(now + 6)-nr.json", #"{"to":"codex","from":"claude","text":"noreply"}"#)
        check(await until(15) { failedNames().contains("\(now + 6)-nr.json") }, "返事が無い文は failed/ に移った")
        let warnNr = await hub2.snapshot().sourceErrors[.direct]
        check(warnNr?.contains("届いたか分かりません") == true && warnNr?.contains("noreply") == false, "届いたか分からないと警告が出る（本文は入らない）")
        check(await relayedCount("[Claude から] noreply") == 0, "返事が無い文は履歴に入らない")
        // 届いたか分からない文の行は、画面に残す（302番 必須3。明確に届いていないときだけ消す）
        let nrScreen = try await hub2.readScreen(member(hub2, .codex)!.target, lines: 400)
        check(nrScreen.contains("› [Claude から] noreply"), "届いたか分からない文の行は画面に残る")
        // 開き直すと、sending/ に残っていた文は送らずに failed/ に移る
        try await hub2.openDirectPair(pairId)
        check(await until(15) { await pairState(hub2)?.members.allSatisfy { $0.connection == .connected } == true }, "開き直した（返事なしのあと）")
        check(sendingNames().isEmpty && failedNames().contains("\(now)-left.json"), "開き直すと、sending/ の残りは failed/ に移った")
        check(await hub2.snapshot().sourceErrors[.direct]?.contains("途中で止まった") == true, "途中で止まった文の警告が出る")
        try? await Task.sleep(for: .seconds(1.5))
        check(await relayedCount("[Claude から] left") == 0, "sending/ の残りは送り直さない")

        // 210番（209番の回帰）: 受け付けたか分からない返事のあとは、相方の待機の知らせが来るまで、次の文を送らない
        pongs0 = await codexCount(hub2, pairId, "pong")
        put("\(now + 7)-bare.json", #"{"to":"codex","from":"claude","text":"bare"}"#)
        put("\(now + 8)-second.json", #"{"to":"codex","from":"claude","text":"second-one"}"#)
        check(await until(10) { failedNames().contains("\(now + 7)-bare.json") }, "受け付けたか分からない文は failed/ に移った")
        let warnBare = await hub2.snapshot().sourceErrors[.direct]
        check(warnBare?.contains("届いたか分かりません") == true, "受け付けたか分からないと警告が出る")
        let bareCount = await relayedCount("[Claude から] bare")
        check(bareCount == 0, "受け付けたか分からない文は履歴に入らない")
        try? await Task.sleep(for: .seconds(1))
        let secondEarly = await relayedCount("[Claude から] second-one"), lateEarly = await codexCount(hub2, pairId, "late")
        check(secondEarly == 0 && lateEarly == 0 && outboxJSON() == ["\(now + 8)-second.json"],
              "相方の待機の知らせが来るまで、2件目は届かない（受け取り0件）")
        check(await until(10) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "待機のあとに2件目が届いた")
        try? await Task.sleep(for: .seconds(1.5))
        let secondCount = await relayedCount("[Claude から] second-one"), lateCount = await codexCount(hub2, pairId, "late")
        let pongsAfter = await codexCount(hub2, pairId, "pong")
        check(secondCount == 1 && lateCount == 1 && pongsAfter == pongs0 + 1, "2件目は1回だけ届いた")

        // 5・7: 閉じているあいだは残り、開き直すと新しい世代に届く
        let gen7 = await member(hub2, .codex)!.target.generation
        try await hub2.closeDirectPair(pairId)
        check(await until(20) {
            guard let p = await pairState(hub2) else { return false }
            return p.members.allSatisfy { if case .disconnected = $0.connection { return true }; return false }
        }, "閉じた")
        put("\(now + 2)-probe-7.json", #"{"to":"codex","from":"claude","text":"after-reopen"}"#)
        try? await Task.sleep(for: .seconds(2))
        check(outboxJSON() == ["\(now + 2)-probe-7.json"], "切れているあいだは、ファイルが残る")
        pongs0 = await codexCount(hub2, pairId, "pong")
        try await hub2.openDirectPair(pairId)
        check(await until(15) { await pairState(hub2)?.members.allSatisfy { $0.connection == .connected } == true }, "開き直した")
        check(await member(hub2, .codex)!.target.generation != gen7, "世代が変わった")
        check(await until(15) { await codexCount(hub2, pairId, "pong") == pongs0 + 1 }, "開き直したあと、残ったファイルが新しい世代に届いた")
        check(await until(5) { outboxJSON().isEmpty }, "outbox が空になった（開き直したあと）")
        check(await hub2.snapshot().sourceErrors[.direct] == nil, "開き直すと取り次ぎの警告が消える")

        print("== 直接の組: 複数選べる質問に、選んだ名前の配列で答える")
        let mt = await member(hub2, .claude)!.target
        try await hub2.send("askmulti", to: mt)
        check(await until(10) { await member(hub2, .claude)?.pending.isEmpty == false }, "複数選べる質問が出た")
        if let mq = await member(hub2, .claude)?.pending.last {
            await expectHub("同じ選択肢を2回", .invalidAnswer) { try await hub2.answer(mq.key, answers: ["0": ["青", "青"]]) }
            await expectHub("選択肢にない答えが混ざる", .invalidAnswer) { try await hub2.answer(mq.key, answers: ["0": ["青", "赤"]]) }
            await expectHub("何も選ばない", .invalidAnswer) { try await hub2.answer(mq.key, answers: ["0": []]) }
            try await hub2.answer(mq.key, answers: ["0": ["青", "水色"]])
            check(await until(10) { await texts(hub2, pairId).contains(#"answer={"好きな色は？": ["青", "水色"]}"#) }, "Claude に選んだ2つが配列で届いた")
            check(await member(hub2, .claude)?.pending.isEmpty == true, "複数選べる質問は片づいた")
        }
        try await hub2.send("askmulti", to: await member(hub2, .claude)!.target)
        check(await until(10) { await member(hub2, .claude)?.pending.isEmpty == false }, "複数選べる質問がもう一度出た")
        if let mq = await member(hub2, .claude)?.pending.last {
            try await hub2.answer(mq.key, answers: ["0": ["ほかの色"]])
            check(await until(10) { await texts(hub2, pairId).contains(#"answer={"好きな色は？": "ほかの色"}"#) }, "複数選べる質問でも、自分で書いた答えは文1つで届いた")
            check(await member(hub2, .claude)?.pending.isEmpty == true, "自分で書いて答えた複数選べる質問は片づいた")
        }

        print("== 直接の組: 正しく戻せない質問には答えない（182番 必須3）")
        for (word, label, message) in [("askdup", "同じ文の質問が2つ", "同じ文の質問が2つあるので、ここからは答えられません")] {
            let ct = await member(hub2, .claude)!.target
            try await hub2.send(word, to: ct)
            check(await until(10) { await member(hub2, .claude)?.pending.isEmpty == false }, "\(label)が出た")
            if let mq = await member(hub2, .claude)?.pending.last {
                let ans: [String: [String]] = ["0": ["青"], "1": ["青"]]
                await expectHub(label, .failed(message)) { try await hub2.answer(mq.key, answers: ans) }
            }
            try await hub2.openDirectPair(pairId)   // 答えない質問を片づける（開き直すと消える）
            check(await until(15) { await pairState(hub2)?.members.allSatisfy { $0.connection == .connected } == true }, "開き直した")
        }

        print("== 直接の組: 開き直すと、前の宛先・要求は断る")
        let oldTarget = await member(hub2, .codex)!.target
        try await hub2.send("please approve", to: oldTarget)
        check(await until(10) { await member(hub2, .codex)?.pending.isEmpty == false }, "もう一度確認が出た")
        let oldReq = await member(hub2, .codex)!.pending[0]
        try await hub2.openDirectPair(pairId)
        check(await until(15) { await member(hub2, .codex)?.target.generation != oldTarget.generation }, "世代が変わった")
        await expectHub("前の宛先", .staleTarget) { try await hub2.send("x", to: oldTarget) }
        await expectHub("前の要求", .staleTarget) { try await hub2.decide(oldReq.key, allow: false) }
        // 会話の ID は保存から先に入るので、それだけでは起動を確かめられない。新しい宛先に送って答えが来ることで確かめる
        let pongs = await texts(hub2, pairId).filter { $0 == "pong" }.count
        check(await until(15) { await member(hub2, .codex)?.connection == .connected }, "開き直した Codex が、起動し終えてつながった")
        let x1 = await member(hub2, .codex)!.target
        check(x1.conversation == "T1", "宛先は保存した会話（T1）")
        do { try await hub2.send("hello", to: x1) } catch { check(false, "開き直したあとに送れない（\(error)・\(await pairState(hub2)?.members.map { "\($0.target.agent.rawValue)=\($0.connection) gen=\($0.target.generation)" } ?? [])・宛先 gen=\(x1.generation)）") }
        check(await until(15) { await texts(hub2, pairId).filter { $0 == "pong" }.count == pongs + 1 }, "開き直した Codex から答えが来た")

        print("== 直接の組: 閉じる・保存から開き直す・外す")
        try await hub2.closeDirectPair(pairId)
        check(await until(20) {
            guard let p = await pairState(hub2) else { return false }
            return p.members.allSatisfy { if case .disconnected = $0.connection { return true }; return false }
        }, "閉じると2人とも切れた（\(await pairState(hub2)?.members.map { "\($0.target.agent.rawValue)=\($0.connection)" } ?? [])）")
        let saved = ((try? PairStore(url: storeURL).load()) ?? [])
        check(saved.count == 1 && saved[0].codexThread == "T1" && saved[0].claudeSession == "mock-session", "会話の ID が保存された")
        let direct2 = DirectSource(store: PairStore(url: storeURL), factory: factory, workRoot: workRoot)
        let hub3 = PairHub(sources: [direct2])
        check(await pairState(hub3)?.members.allSatisfy { $0.connection == .disconnected("開いていません") } == true, "読み直した組は、開くまで切れている")
        try await hub3.openDirectPair(pairId)
        check(await until(15) { await member(hub3, .codex)?.connection == .connected }, "保存から開き直した Codex がつながった")
        let x2 = await member(hub3, .codex)!.target
        do { try await hub3.send("hello", to: x2) } catch { check(false, "保存から開き直したあとに送れない（\(error)）") }
        check(await until(15) { await texts(hub3, pairId).contains("pong") }, "保存から開き直した Codex から答えが来た")
        try await hub3.removeDirectPair(pairId)
        check(await pairState(hub3) == nil && ((try? PairStore(url: storeURL).load()) ?? []).isEmpty, "外すと一覧と保存から消える")
        check(FileManager.default.fileExists(atPath: folder.path), "フォルダは消さない")
        check(!FileManager.default.fileExists(atPath: workRoot.appendingPathComponent("direct-" + String(pairId.dropFirst("direct:".count))).path),
              "組の作業用の場所は消す")

        print("== 直接の組: ID の形と作業用の場所（189番 必須2・3）")
        // UUID の形でない ID の保存: 読めないとして扱い、ファイルにもフォルダにも触らない
        let evilURL = base.appendingPathComponent("evil/direct-pairs.json")
        let sentinel = workRoot.appendingPathComponent("sentinel")
        try? FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: evilURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let evilJSON = #"[{"id": "../sentinel", "name": "x", "folder": "/tmp"}]"#
        try? evilJSON.write(to: evilURL, atomically: true, encoding: .utf8)
        let hub6 = PairHub(sources: [DirectSource(store: PairStore(url: evilURL), factory: factory, workRoot: workRoot)])
        let snap6 = await hub6.snapshot()
        check(snap6.pairs.isEmpty && snap6.sourceErrors[.direct]?.contains("読めませんでした") == true, "UUID の形でない ID は読まずに知らせる")
        await expectHub("形の違う ID の組を外す", .notFound) { try await hub6.removeDirectPair("direct:../sentinel") }
        check(FileManager.default.fileExists(atPath: sentinel.path)
              && (try? String(contentsOf: evilURL, encoding: .utf8)) == evilJSON, "ほかのフォルダも保存ファイルも消さない")
        // 作業用の親が普通のファイル: 起動しない・知らせる
        let fileRoot = base.appendingPathComponent("not-a-dir")
        try? "x".write(to: fileRoot, atomically: true, encoding: .utf8)
        let store7 = base.appendingPathComponent("s7/direct-pairs.json")
        let hub7 = PairHub(sources: [DirectSource(store: PairStore(url: store7), factory: factory, workRoot: fileRoot)])
        let childrenBefore = mockChildren()
        for attempt in 1...2 {
            await expectHub("作業用の場所を作れない（\(attempt) 回目）", .failed("作業用の場所を作れませんでした")) {
                _ = try await hub7.createDirectPair(name: "x", folder: folder)
            }
        }
        try? await Task.sleep(for: .milliseconds(500))
        check(mockChildren() == childrenBefore, "子を起動していない")
        let snap7 = await hub7.snapshot()
        check(snap7.pairs.isEmpty && ((try? PairStore(url: store7).load()) ?? []).isEmpty,
              "2回失敗しても、一覧にも保存にも組は残らない（194番 必須1）")

        print("== 直接の組: 保存の読み書きに失敗したとき（182番 必須1）")
        // 壊れた保存ファイル: 上書きしない・知らせる・作らない
        let brokenURL = base.appendingPathComponent("broken/direct-pairs.json")
        try? FileManager.default.createDirectory(at: brokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "{壊れている".write(to: brokenURL, atomically: true, encoding: .utf8)
        let hub4 = PairHub(sources: [DirectSource(store: PairStore(url: brokenURL), factory: factory, workRoot: workRoot)])
        let snap4 = await hub4.snapshot()
        check(snap4.pairs.isEmpty && snap4.sourceErrors[.direct]?.contains("読めませんでした") == true, "読めないことを知らせる")
        await expectHub("壊れた保存のまま作る", .failed("保存したワークスペースの一覧（direct-pairs.json）を読めませんでした。ファイルはそのままにして、保存を止めています")) {
            _ = try await hub4.createDirectPair(name: "x", folder: folder)
        }
        check((try? String(contentsOf: brokenURL, encoding: .utf8)) == "{壊れている", "壊れたファイルは上書きしない")
        check((await hub4.snapshot()).pairs.isEmpty, "一覧にも入らない")
        // 書けない場所: 作るのも、名前の変更・外すのも失敗にして、一覧は変えない
        let lockedDir = base.appendingPathComponent("locked")
        let lockedURL = lockedDir.appendingPathComponent("direct-pairs.json")
        let direct5 = DirectSource(store: PairStore(url: lockedURL), factory: factory, workRoot: workRoot)
        let hub5 = PairHub(sources: [direct5])
        let pair5 = try await hub5.createDirectPair(name: "前の名前", folder: folder)
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
        await expectHub("書けないときの作成", .failed("保存できませんでした")) { _ = try await hub5.createDirectPair(name: "y", folder: folder) }
        await expectHub("書けないときの名前の変更", .failed("保存できませんでした")) { try await hub5.renameDirectPair(pair5, name: "新") }
        await expectHub("書けないときの外す", .failed("保存できませんでした")) { try await hub5.removeDirectPair(pair5) }
        let snap5 = await hub5.snapshot()
        check(snap5.pairs.count == 1 && snap5.pairs[0].name == "前の名前", "画面の一覧は保存と同じまま")
        // 会話の ID の保存だけ失敗 → 一覧は出たまま警告。書けるようになって開き直すと、警告が消えて最新の ID が残る（184番 任意1）
        check(await until(15) { await pairState(hub5)?.members.allSatisfy { $0.connection == .connected } == true }, "書けない組もつながった")
        let c5 = await member(hub5, .claude)!.target
        try? await hub5.send("hello", to: c5)
        check(await until(10) { await hub5.snapshot().sourceErrors[.direct]?.contains("会話の ID を保存できませんでした") == true }, "会話の ID を保存できないと警告が出る")
        check(await pairState(hub5) != nil, "警告が出ても組は一覧に出る")
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        try await hub5.openDirectPair(pair5)
        check(await until(15) { await member(hub5, .claude)?.connection == .connected }, "開き直した")
        let c5b = await member(hub5, .claude)!.target
        try? await hub5.send("hello", to: c5b)
        check(await until(10) { await hub5.snapshot().sourceErrors[.direct] == nil }, "保存できると警告が消える")
        check(((try? PairStore(url: lockedURL).load()) ?? []).first?.claudeSession == "mock-session", "読み直すと最新の会話の ID が取れる")
        try? await hub5.removeDirectPair(pair5)
        check((await hub5.snapshot()).pairs.isEmpty, "書けるようになれば外せる")
        await expectHub("会話の削除の指定は無い・外した組は開けない", .notFound) { try await hub3.openDirectPair(pairId) }
    } catch {
        check(false, "直接の組: \(error)")
    }
    print("== 直接の組: 開き直すときは、前の子が終わってから次の子を起動する（251番）")
    do {
        let markLog = base.appendingPathComponent("slow-exit.log")
        let slowFactory = DirectSource.Factory(
            claude: { env in
                ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "slow-exit"],
                                 environment: env.merging(["MOCK_LOG": markLog.path]) { a, _ in a })
            },
            codex: { CodexConnection(executable: mockCodex, environment: $0) })
        let slow = DirectSource(store: PairStore(url: base.appendingPathComponent("store6/direct-pairs.json")),
                                factory: slowFactory, workRoot: base.appendingPathComponent("work6"))
        let hub6 = PairHub(sources: [slow])
        let pair6 = try await hub6.createDirectPair(name: "遅い終わり", folder: folder)
        check(await until(15) { await member(hub6, .claude)?.connection == .connected }, "1回目につながった")
        try await hub6.openDirectPair(pair6)
        check(await until(20) {
            ((try? String(contentsOf: markLog, encoding: .utf8)) ?? "").split(separator: "\n").count >= 3
        }, "前の子の終わりと、次の子の起動が記録された")
        check(await until(15) { await member(hub6, .claude)?.connection == .connected }, "2回目につながった")
        let lines = ((try? String(contentsOf: markLog, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ") }
        let order = lines.map { String($0[0]) }
        check(order.prefix(3) == ["start", "exit", "start"], "起動 → 前の子の終わり → 次の子の起動の順（\(order)）")
        if lines.count >= 3, let exitAt = Double(lines[1][2]), let startAt = Double(lines[2][2]) {
            check(lines[0][1] == lines[1][1] && lines[1][1] != lines[2][1] && startAt >= exitAt,
                  "終わったのは前の子で、次の子はそのあとに起動した")
        }
        // 続けて2回開き直す（0.1秒おき）。間のつなぎは起動前に止まるが、最初の子の終わりまで待つ（273番 必須）
        try? FileManager.default.removeItem(at: markLog)
        try await hub6.openDirectPair(pair6)
        try? await Task.sleep(for: .milliseconds(100))
        try await hub6.openDirectPair(pair6)
        check(await until(25) {
            ((try? String(contentsOf: markLog, encoding: .utf8)) ?? "").split(separator: "\n").count >= 2
        }, "続けて開き直した: 前の子の終わりと、次の子の起動が記録された")
        check(await until(15) { await member(hub6, .claude)?.connection == .connected }, "続けて開き直した: つながった")
        try? await Task.sleep(for: .milliseconds(300))
        let rows = ((try? String(contentsOf: markLog, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ") }
        check(rows.map { String($0[0]) } == ["exit", "start"], "続けて開き直した: 前の子の終わり → 次の子の起動の順で、起動は1回（\(rows.map { String($0[0]) })）")
        if rows.count == 2, let exitAt = Double(rows[0][2]), let startAt = Double(rows[1][2]) {
            check(startAt >= exitAt, "続けて開き直した: 次の子は、前の子が終わったあとに起動した")
        }
        // 前の子の終わりを待っているあいだに閉じたら、あとから起動しない（280番）
        try? FileManager.default.removeItem(at: markLog)
        try await hub6.openDirectPair(pair6)
        try? await Task.sleep(for: .milliseconds(100))
        try await hub6.closeDirectPair(pair6)
        try? await Task.sleep(for: .seconds(4))
        let closedRows = ((try? String(contentsOf: markLog, encoding: .utf8)) ?? "").split(separator: "\n").map { String($0.split(separator: " ")[0]) }
        check(closedRows == ["exit"], "待っているあいだに閉じた: 前の子は終わり、次の子は起動しない（\(closedRows)）")
        try? await hub6.removeDirectPair(pair6)
    } catch { check(false, "開き直しの待ち: \(error)") }
    print("== 直接の組: 同じ種類を2人持てる（#26。役 a・b で見分ける）")
    do {
        let storeURL7 = base.appendingPathComponent("store7/direct-pairs.json")
        let workRoot7 = base.appendingPathComponent("work7")
        let same = DirectSource(store: PairStore(url: storeURL7), factory: factory, workRoot: workRoot7)
        let pair7 = try await same.createPair(name: "同じ種類", folder: folder, a: .claude, b: .claude)
        func state7() async -> PairState? { (try? await same.snapshot())?.first { $0.id == pair7 } }
        let members7 = await state7()?.members ?? []
        check(members7.map(\.target.role) == ["a", "b"] && members7.map(\.target.agent) == [.claude, .claude],
              "役 a・b の2人で、どちらも Claude（\(members7.map { "\($0.target.role ?? "-"):\($0.target.agent.rawValue)" })）")
        check(await until(15) { await state7()?.members.allSatisfy { $0.connection == .connected } == true }, "2人ともつながった")
        let saved7 = (try? PairStore(url: storeURL7).load())?.first
        check(saved7?.members?.map(\.kind) == ["claude", "claude"] && saved7?.claudeSession == nil,
              "保存は役ごとの種類（claude・claude）。前の形の欄には入れない")
        let outbox7 = workRoot7.appendingPathComponent("direct-" + String(pair7.dropFirst("direct:".count))).appendingPathComponent("outbox")
        let now7 = Int(Date().timeIntervalSince1970)
        try #"{"to":"b","from":"a","text":"same-kind"}"#.write(to: outbox7.appendingPathComponent("\(now7)-same.json"),
                                                              atomically: true, encoding: .utf8)
        // 同じ種類が2人なので、種類の名前（claude）では宛先が決まらない。送らずに failed/ に移す
        try #"{"to":"claude","from":"a","text":"ambiguous"}"#.write(to: outbox7.appendingPathComponent("\(now7)-ambiguous.json"),
                                                                    atomically: true, encoding: .utf8)
        if let b = await state7()?.members.first(where: { $0.target.role == "b" })?.target {
            check(await until(10) { ((try? await same.readScreen(b, lines: 50)) ?? []).contains("› [Claude（a） から] same-kind") },
                  "a から b に役の名前で取り次ぎ、頭に [Claude（a） から] が付いた")
        } else { check(false, "b が見つからない") }
        // 履歴にも役の名前が残り、役で見分けられる（#27。画面の人ごとの履歴・画像はこれで絞り込む）
        // 履歴は、画面の行より後（受け付けを待ってから）に入るので、入るまで待つ
        _ = await until(10) { await same.history(pairId: pair7).contains { $0.text.hasSuffix("same-kind") } }
        let relayed7 = await same.history(pairId: pair7).first { $0.text.hasSuffix("same-kind") }
        let targets7 = (await state7()?.members ?? []).map(\.target)
        check(relayed7?.fromRole == "a" && relayed7?.toRole == "b"
              && targets7.map { relayed7?.involves($0) == true } == [true, true],
              "取り次ぎの履歴は from a・to b で、a と b のどちらの人の会話にも入る（\(relayed7?.fromRole ?? "-")→\(relayed7?.toRole ?? "-")）")
        check(await until(10) {
            FileManager.default.fileExists(atPath: outbox7.appendingPathComponent("failed/\(now7)-ambiguous.json").path)
        }, "種類の名前（claude）の宛先は、同じ種類が2人だと送らずに failed/ に移す")
        // Claude の会話の ID は、最初の文を受けたときに決まる（文を受けた b だけ）
        check(await until(10) {
            (try? PairStore(url: storeURL7).load())?.first?.members?.first { $0.role == "b" }?.conversation == "mock-session"
        }, "会話の ID は役（b）のところに保存された")
        try? await same.removePair(pair7)
    } catch { check(false, "同じ種類の2人: \(error)") }
    print("== 直接の組: 作るときに組み合わせを選ぶ（#27）")
    do {
        check(PairCombination.allCases.map { "\($0.a.rawValue)+\($0.b.rawValue)" } == ["claude+codex", "claude+claude", "codex+codex"],
              "組み合わせは Claude＋Codex・Claude＋Claude・Codex＋Codex の3つ")
        let storeURL8 = base.appendingPathComponent("store8/direct-pairs.json")
        let hub8 = PairHub(sources: [DirectSource(store: PairStore(url: storeURL8), factory: factory,
                                                  workRoot: base.appendingPathComponent("work8"))])
        let pair8 = try await hub8.createDirectPair(name: "Codex 2人", folder: folder, combination: .codexCodex)
        let members8 = await hub8.snapshot().pairs.first { $0.id == pair8 }?.members ?? []
        check(members8.map(\.target.role) == ["a", "b"] && members8.map(\.target.agent) == [.codex, .codex],
              "窓口から Codex＋Codex を作れた（\(members8.map { "\($0.target.role ?? "-"):\($0.target.agent.rawValue)" })）")
        check((try? PairStore(url: storeURL8).load())?.first?.members?.map(\.kind) == ["codex", "codex"],
              "保存も役ごとの種類（codex・codex）")
        try? await hub8.removeDirectPair(pair8)
    } catch { check(false, "組み合わせを選ぶ: \(error)") }
    print("== 直接の組: 作るときに worktree を作る（#67）")
    do {
        // git を動かす（試し用。名前とメールは作り物）
        @discardableResult
        func git(_ args: [String]) -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-c", "user.name=probe", "-c", "user.email=probe@example.invalid"] + args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
        let repo9 = base.appendingPathComponent("repo9")
        try FileManager.default.createDirectory(at: repo9, withIntermediateDirectories: true)
        git(["-C", repo9.path, "init", "-q"])
        try "x".write(to: repo9.appendingPathComponent("README"), atomically: true, encoding: .utf8)
        git(["-C", repo9.path, "add", "README"])
        git(["-C", repo9.path, "commit", "-q", "-m", "first"])
        // git は /var を /private/var にして返すので、比べるときはどちらも実体のパス（realpath）の文字列にする。
        // URL のまま比べると、末尾の / の有無や、resolvingSymlinksInPath が /private を外すかどうかで食い違う
        func realPath(_ url: URL) -> String? {
            guard let resolved = realpath(url.path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let realRepo9 = repo9.resolvingSymlinksInPath()
        check(realPath(repo9) != nil && Worktree.repositoryRoot(of: repo9).flatMap(realPath) == realPath(repo9), "リポジトリの一番上を読めた")
        check(Worktree.repositoryRoot(of: folder) == nil, "リポジトリでないフォルダは nil")
        let storeURL9 = base.appendingPathComponent("store9/direct-pairs.json")
        let hub9 = PairHub(sources: [DirectSource(store: PairStore(url: storeURL9), factory: factory,
                                                  workRoot: base.appendingPathComponent("work9"))])
        let expected9 = realRepo9.deletingLastPathComponent().appendingPathComponent("repo9-worktrees/wt-clean")
        let pair9 = try await hub9.createDirectPair(name: "wt clean", folder: repo9, worktree: true)
        let folder9 = await hub9.snapshot().pairs.first { $0.id == pair9 }?.folder
        check(realPath(expected9) != nil && folder9.flatMap { realPath(URL(fileURLWithPath: $0)) } == realPath(expected9),
              "組はリポジトリの隣の worktree で動く（\(folder9 ?? "-")）")
        check(git(["-C", expected9.path, "rev-parse", "--abbrev-ref", "HEAD"]) == "agent/wt-clean",
              "worktree のブランチは agent/<組の名前>")
        let saved9 = (try? PairStore(url: storeURL9).load())?.first
        check(realPath(repo9) != nil && saved9?.worktreeRepository.flatMap { realPath(URL(fileURLWithPath: $0)) } == realPath(repo9),
              "保存に元のリポジトリが入った")
        check(saved9?.baseCommit != nil && saved9?.baseCommit == git(["-C", expected9.path, "rev-parse", "HEAD"]),
              "保存に作ったときのコミット（worktree の HEAD）が入った")
        check(await hub9.snapshot().pairs.first { $0.id == pair9 }?.baseCommit == saved9?.baseCommit, "画面の状態にも作ったときのコミットが入る")
        try await hub9.removeDirectPair(pair9)
        check(!FileManager.default.fileExists(atPath: expected9.path), "変更が無ければ、外すと worktree を消す")
        check(git(["-C", repo9.path, "branch", "--list", "agent/wt-clean"])?.contains("agent/wt-clean") == true, "ブランチは残す")
        check(await hub9.snapshot().sourceErrors[.direct] == nil, "消せたときは警告を出さない")

        // 変更があるときは残して、警告する。追跡していないファイルを出さない設定でも、変更として数える
        git(["-C", repo9.path, "config", "status.showUntrackedFiles", "no"])
        let pairDirty = try await hub9.createDirectPair(name: "wt dirty", folder: repo9, worktree: true)
        let dirtyFolder = (await hub9.snapshot().pairs.first { $0.id == pairDirty }?.folder).map { URL(fileURLWithPath: $0) }
        if let dirtyFolder {
            try "change".write(to: dirtyFolder.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
            try await hub9.removeDirectPair(pairDirty)
            check(FileManager.default.fileExists(atPath: dirtyFolder.appendingPathComponent("new.txt").path),
                  "追跡していないファイルがあれば、showUntrackedFiles=no でも、外したとき worktree を残す")
            check(await hub9.snapshot().sourceErrors[.direct]?.contains("残しました") == true, "残したことを警告で知らせる")
            git(["-C", repo9.path, "worktree", "remove", "--force", dirtyFolder.path])
        } else { check(false, "変更ありの組のフォルダが見つからない") }

        // worktree の中から作った worktree は、元の worktree を先に外しても、あとで外せる
        let pairBase = try await hub9.createDirectPair(name: "wt base", folder: repo9, worktree: true)
        if let baseFolder = (await hub9.snapshot().pairs.first { $0.id == pairBase }?.folder).map({ URL(fileURLWithPath: $0) }) {
            let pairChild = try await hub9.createDirectPair(name: "wt child", folder: baseFolder, worktree: true)
            let childFolder = (await hub9.snapshot().pairs.first { $0.id == pairChild }?.folder).map { URL(fileURLWithPath: $0) }
            try await hub9.removeDirectPair(pairBase)
            check(!FileManager.default.fileExists(atPath: baseFolder.path), "元の worktree を外した")
            try await hub9.removeDirectPair(pairChild)
            check(childFolder.map { !FileManager.default.fileExists(atPath: $0.path) } == true,
                  "元の worktree が無くても、中から作った worktree を外せる")
            check(await hub9.snapshot().sourceErrors[.direct] == nil, "外せたので警告を出さない")
        } else { check(false, "元の worktree の組のフォルダが見つからない") }

        // git が無視するファイル（.env など）があれば、外しても残す
        try "*.secret\n".write(to: repo9.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
        let pairIgnored = try await hub9.createDirectPair(name: "wt ignored", folder: repo9, worktree: true)
        if let ignoredFolder = (await hub9.snapshot().pairs.first { $0.id == pairIgnored }?.folder).map({ URL(fileURLWithPath: $0) }) {
            try "x".write(to: ignoredFolder.appendingPathComponent("key.secret"), atomically: true, encoding: .utf8)
            try await hub9.removeDirectPair(pairIgnored)
            check(FileManager.default.fileExists(atPath: ignoredFolder.appendingPathComponent("key.secret").path),
                  "git が無視するファイルがあれば、外しても worktree を残す")
            check(await hub9.snapshot().sourceErrors[.direct]?.contains("残しました") == true, "無視するファイルで残したことも警告する")
            git(["-C", repo9.path, "worktree", "remove", "--force", ignoredFolder.path])
        } else { check(false, "無視するファイルの組のフォルダが見つからない") }

        // ほかの組が同じ worktree（かその中）を使っていれば、外しても消さない
        let pairOwner = try await hub9.createDirectPair(name: "wt shared", folder: repo9, worktree: true)
        if let sharedFolder = (await hub9.snapshot().pairs.first { $0.id == pairOwner }?.folder).map({ URL(fileURLWithPath: $0) }) {
            let inner = sharedFolder.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try "x".write(to: inner.appendingPathComponent(".keep"), atomically: true, encoding: .utf8)
            git(["-C", sharedFolder.path, "add", "."])
            git(["-C", sharedFolder.path, "commit", "-q", "-m", "sub"])
            let pairUser = try await hub9.createDirectPair(name: "uses shared", folder: inner)
            try await hub9.removeDirectPair(pairOwner)
            check(FileManager.default.fileExists(atPath: inner.path), "ほかの組が中で動く worktree は、外しても消さない")
            check(await hub9.snapshot().sourceErrors[.direct]?.contains("ほかのワークスペース") == true, "ほかの組が使うので残したと警告する")
            try await hub9.removeDirectPair(pairUser)
            git(["-C", repo9.path, "worktree", "remove", "--force", sharedFolder.path])
        } else { check(false, "共有する組のフォルダが見つからない") }

        // リポジトリに置かれたフック（post-checkout）は、アプリが作るときに動かさない（子が書き換えたものを隔離の外で動かさない）
        let hook = repo9.appendingPathComponent(".git/hooks/post-checkout")
        let marker = base.appendingPathComponent("hook-ran")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        do {
            let made = try Worktree.create(in: repo9, name: "wt hook")
            check(!FileManager.default.fileExists(atPath: marker.path), "作るときにフックを動かさない")
            check(made.branch == "agent/wt-hook", "フックがあっても作れる（\(made.branch)）")
            check(Worktree.removeIfClean(made.folder, repository: made.repository), "フックがあっても外せる")
            check(!FileManager.default.fileExists(atPath: marker.path), "外すときもフックを動かさない")
        } catch { check(false, "フックがあると作れなかった（\(error)）") }
        try FileManager.default.removeItem(at: hook)

        // 設定にあるフィルタ（smudge・clean・process）も、アプリが作る・外すときに動かさない（子が .git/config と属性を書き換えたとき）
        try "raw\n".write(to: repo9.appendingPathComponent("filtered.txt"), atomically: true, encoding: .utf8)
        git(["-C", repo9.path, "add", "filtered.txt"])
        git(["-C", repo9.path, "commit", "-q", "-m", "filtered"])
        let filterMarker = base.appendingPathComponent("filter-ran")
        let attributes9 = repo9.appendingPathComponent(".git/info/attributes")
        try "filtered.txt filter=probe\n".write(to: attributes9, atomically: true, encoding: .utf8)
        for (key, value) in [("smudge", "touch '\(filterMarker.path)'; echo changed"), ("clean", "touch '\(filterMarker.path)'; cat"),
                             ("process", "touch '\(filterMarker.path)'"), ("required", "true")] {
            git(["-C", repo9.path, "config", "filter.probe.\(key)", value])
        }
        do {
            let made = try Worktree.create(in: repo9, name: "wt filter")
            check(!FileManager.default.fileExists(atPath: filterMarker.path), "作るときにフィルタを動かさない")
            check((try? String(contentsOf: made.folder.appendingPathComponent("filtered.txt"), encoding: .utf8)) == "raw\n",
                  "フィルタを通さない中身で作る")
            check(Worktree.removeIfClean(made.folder, repository: made.repository), "フィルタがあっても、変更が無ければ外せる")
            check(!FileManager.default.fileExists(atPath: filterMarker.path), "外すときもフィルタを動かさない")
        } catch { check(false, "フィルタがあると作れなかった（\(error)）") }
        git(["-C", repo9.path, "config", "--remove-section", "filter.probe"])
        try FileManager.default.removeItem(at: attributes9)

        // フィルタの名前を読んだあとに、子が新しいフィルタを足しても動かない（#83。git は囲いの中で、git のほかを起動できない）。
        // 足す・消すをくり返すあいだに、作る・外すを何度もする。どの回でも印のファイルができないこと
        let raceMarker = base.appendingPathComponent("race-filter-ran")
        try "filtered.txt filter=race\n".write(to: attributes9, atomically: true, encoding: .utf8)
        let racing = Task.detached {
            var on = false
            while !Task.isCancelled {
                if on { git(["-C", repo9.path, "config", "--unset", "filter.race.smudge"]) }
                else { git(["-C", repo9.path, "config", "filter.race.smudge", "touch '\(raceMarker.path)'; cat"]) }
                on.toggle()
            }
            if on { git(["-C", repo9.path, "config", "--unset", "filter.race.smudge"]) }
        }
        var raceMade = 0
        for _ in 1...20 {
            guard let made = try? Worktree.create(in: repo9, name: "wt filter race") else { continue }
            raceMade += 1
            Worktree.removeIfClean(made.folder, repository: made.repository)
        }
        racing.cancel()
        _ = await racing.value
        try FileManager.default.removeItem(at: attributes9)
        check(raceMade > 0, "フィルタを足し続けるあいだも作れた（\(raceMade) 回）")
        check(!FileManager.default.fileExists(atPath: raceMarker.path), "あとから足したフィルタも、作る・外すときに動かない")

        // --skip-worktree・--assume-unchanged の印を付けたファイルを書き換えていれば、status に出なくても消さずに残す
        for flag in ["--skip-worktree", "--assume-unchanged"] {
            let untouched = try Worktree.create(in: repo9, name: "wt flag")
            git(["-C", untouched.folder.path, "update-index", flag, "README"])
            check(Worktree.removeIfClean(untouched.folder, repository: untouched.repository),
                  "印があっても、書き換えていなければ消す（\(flag)）")
            let edited = try Worktree.create(in: repo9, name: "wt flag")
            git(["-C", edited.folder.path, "update-index", flag, "README"])
            try "local edit".write(to: edited.folder.appendingPathComponent("README"), atomically: true, encoding: .utf8)
            check(!Worktree.removeIfClean(edited.folder, repository: edited.repository)
                  && (try? String(contentsOf: edited.folder.appendingPathComponent("README"), encoding: .utf8)) == "local edit",
                  "印を付けて書き換えたファイルがあれば残す（\(flag)）")
            git(["-C", repo9.path, "worktree", "remove", "--force", edited.folder.path])
        }
        let sparse = try Worktree.create(in: repo9, name: "wt flag")
        git(["-C", sparse.folder.path, "update-index", "--skip-worktree", "README"])
        try FileManager.default.removeItem(at: sparse.folder.appendingPathComponent("README"))
        check(Worktree.removeIfClean(sparse.folder, repository: sparse.repository),
              "skip-worktree でフォルダに無いファイル（中身は index にある）だけなら消す")

        // ほかの試しが押さえた（空の）フォルダには触らず、次の名前で作る
        let reserved9 = realRepo9.deletingLastPathComponent().appendingPathComponent("repo9-worktrees/wt-race")
        try FileManager.default.createDirectory(at: reserved9, withIntermediateDirectories: true)
        let afterReserved = try Worktree.create(in: repo9, name: "wt race")
        check(afterReserved.branch == "agent/wt-race-2", "押さえられたフォルダの名前は使わない（\(afterReserved.branch)）")
        check(FileManager.default.fileExists(atPath: reserved9.path), "押さえられたフォルダは消さない")
        Worktree.removeIfClean(afterReserved.folder, repository: afterReserved.repository)
        try FileManager.default.removeItem(at: reserved9)
        // 同じ名前で同時に作っても、どちらも作れて、どちらも残る（片方の片づけが、もう片方の worktree を消さない）
        for round in 1...5 {
            async let one = Task.detached { try? Worktree.create(in: repo9, name: "wt same \(round)") }.value
            async let two = Task.detached { try? Worktree.create(in: repo9, name: "wt same \(round)") }.value
            let made = await [one, two].compactMap { $0 }
            check(made.count == 2 && Set(made.map(\.branch)) == ["agent/wt-same-\(round)", "agent/wt-same-\(round)-2"],
                  "同時に作っても、どちらも別の名前で作れた（\(round)回目: \(made.map(\.branch))）")
            check(made.allSatisfy { git(["-C", $0.folder.path, "rev-parse", "--abbrev-ref", "HEAD"]) == $0.branch },
                  "同時に作った worktree が、どちらも残っている（\(round)回目）")
            for m in made { Worktree.removeIfClean(m.folder, repository: m.repository) }
        }

        // Git LFS のファイルがある worktree は、保存に印を付け、画面で知らせ、子に「中身は git lfs pull で取る」と伝える（#84）。
        // アプリは LFS を動かさない（この試しの git も、LFS のフィルタを空にして動かす）
        check(!Worktree.usesLFS(repo9), "LFS の属性が無いリポジトリは、LFS を使うとみなさない")
        let noLFS = ["-c", "filter.lfs.clean=", "-c", "filter.lfs.smudge=", "-c", "filter.lfs.process=", "-c", "filter.lfs.required=false"]
        try "*.bin filter=lfs diff=lfs merge=lfs -text\n".write(to: repo9.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try "version https://git-lfs.github.com/spec/v1\noid sha256:0\nsize 1\n".write(to: repo9.appendingPathComponent("asset.bin"), atomically: true, encoding: .utf8)
        git(noLFS + ["-C", repo9.path, "add", ".gitattributes", "asset.bin"])
        git(noLFS + ["-C", repo9.path, "commit", "-q", "-m", "lfs"])
        check(Worktree.usesLFS(repo9), "LFS の属性があるファイルを見分けた")
        final class EnvRecord: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [[String: String]] = []
            func add(_ env: [String: String]) { lock.lock(); values.append(env); lock.unlock() }
            var all: [[String: String]] { lock.lock(); defer { lock.unlock() }; return values }
        }
        let envs = EnvRecord()
        let factoryLFS = DirectSource.Factory(
            claude: { envs.add($0); return ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "pair"], environment: $0) },
            codex: { envs.add($0); return CodexConnection(executable: mockCodex, environment: $0) })
        let storeLFS = base.appendingPathComponent("store9lfs/direct-pairs.json")
        let hubLFS = PairHub(sources: [DirectSource(store: PairStore(url: storeLFS), factory: factoryLFS,
                                                    workRoot: base.appendingPathComponent("work9lfs"))])
        let pairLFS = try await hubLFS.createDirectPair(name: "wt lfs", folder: repo9, worktree: true)
        check((try? PairStore(url: storeLFS).load())?.first?.worktreeLFS == true, "保存に、LFS のファイルがある印が入った")
        check(await hubLFS.snapshot().sourceErrors[.direct]?.contains("Git LFS") == true, "LFS のファイルがポインタで入ったことを画面で知らせる")
        check(envs.all.count == 2 && envs.all.allSatisfy { $0[DirectSource.worktreeLFSEnvironment] == "1" },
              "2人の子に、LFS の印を渡した（\(envs.all.count) 人）")
        check(DirectSource.worktreeLFSInstructions.contains("git lfs pull"), "子への決まりに、中身の取り方が入っている")
        try await hubLFS.removeDirectPair(pairLFS)
        check(saved9?.worktreeLFS == nil, "LFS の属性が無かった組には、印を付けない")

        // リポジトリでないフォルダでは作らない（組も残さない）
        await expectHub("リポジトリでないフォルダの worktree", .failed(Worktree.Failure.notRepository.description)) {
            _ = try await hub9.createDirectPair(name: "x", folder: folder, worktree: true)
        }
        check(await hub9.snapshot().pairs.isEmpty, "作れなかった組は一覧に残らない")
    } catch { check(false, "worktree: \(error)") }
    // 後片づけ: この試しが起動したふりの子が残っていないか（親がこの試しのものだけ。210番）
    let gone = await until(25) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(ProcessInfo.processInfo.processIdentifier), "-f", "mock-(claude|codex)\\.py"]
        p.standardOutput = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 1
    }
    if !gone {
        // 1つ目の hub2 の組は外したので止まっているはず。残っていれば NG
        check(false, "ふりの子が残っている")
    } else { check(true, "ふりの子は残っていない") }
    try? FileManager.default.removeItem(at: base)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// 試し用: CodexConnection の試し。出すのは知らせの種類・数・合否だけ（本文は出さない）。合わなければ終了コード 1
// --codex-mock-probe <ふりをするスクリプト>: 本物を使わない。場面は作業フォルダの名前で決まる（scripts/mock-codex.py）
// --codex-probe <空のフォルダ>: 本物の Codex で、拒否だけ。ユーザーさんの ChatGPT の利用枠を少し使う。会話は Codex の記録に残る
if let index = CommandLine.arguments.firstIndex(of: "--codex-mock-probe"), index + 1 < CommandLine.arguments.count {
    let mock = CommandLine.arguments[index + 1]
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-mock-\(UUID().uuidString.prefix(8))")
    var opened: [(AgentConnection, ProbeLog)] = []
    func make(_ scenario: String) -> (CodexConnection, ProbeLog, URL) {
        let folder = base.appendingPathComponent(scenario)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = CodexConnection(executable: mock)
        let log = attach(c)
        opened.append((c, log))
        return (c, log, folder)
    }
    func usages(_ log: ProbeLog) -> [ConnectionUsage] { log.all.compactMap { if case .usage(let u) = $0 { return u } else { return nil } } }
    func request(_ log: ProbeLog) async -> ConnectionRequest? {
        if case .request(let r)? = await log.wait(from: 0, timeout: 10, isRequest) { return r }
        return nil
    }
    func runningCount(_ log: ProbeLog) -> Int { log.names(from: 0).filter { $0 == "status(running)" }.count }
    /// 別のスレッドで動かし、戻った時刻と結果を残す（Claude の試しと同じ形）
    final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var error: Error?
        private var at: Date?
        func run(_ body: @escaping () throws -> Void) {
            Thread.detachNewThread {
                var failure: Error?
                do { try body() } catch { failure = error }
                self.lock.lock(); self.error = failure; self.at = Date(); self.lock.unlock()
                self.done.signal()
            }
        }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return at != nil }
        func wait(_ seconds: Double) -> (error: Error?, at: Date)? {
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            done.signal()
            lock.lock(); defer { lock.unlock() }
            return (error, at!)
        }
    }

    for scenario in ["unsupported-ping", "unsupported-regular", "unsupported-after-tool"] {
        let (c, log, folder) = make(scenario)
        do {
            try c.start(folder: folder, resume: nil)
            let text = scenario == "unsupported-regular" ? "ordinary" :
                "[相方から] ping 1234abcd: これはつながりの確かめです。 bash ~/.claude/agent-dashboard/scripts/notify.sh a \"pong 1234abcd\""
            try c.sendConfirmed(text)
            let isUnsupported: (ConnectionEvent) -> Bool = { if case .unsupportedModel = $0 { return true }; return false }
            if case .unsupportedModel(let model, let token)? = await log.wait(from: 0, timeout: 5, isUnsupported) {
                check(model == "mock-model-mini", "\(scenario) 使用不可のモデルを避ける")
                check(token == (scenario == "unsupported-ping" ? "1234abcd" : nil), "\(scenario) 未実行の疎通確認だけを識別")
            } else { check(false, "\(scenario) 非対応が届く") }
            let start = log.count
            try c.send("next")
            if case .unsupportedModel(let model, _)? = await log.wait(from: start, timeout: 5, isUnsupported) {
                check(model == nil && log.all.filter(isUnsupported).count == 2, "\(scenario) 古い回は除き切り替えは1回")
            } else { check(false, "\(scenario) 次の回の失敗が届く") }
            check(log.texts(from: 0) == ["mock-model-mini/next"], "\(scenario) 再送せず次の回は新しいモデル")
        } catch { check(false, "\(scenario) モデル切り替えの試し") }
        c.stop()
    }

    print("== basic: 始める・利用上限・送る・会話の記憶")
    do {
        let (c, log, folder) = make("basic")
        try c.start(folder: folder, resume: nil)
        if case .started(let sid, let version, _)? = log.all.first(where: { if case .started = $0 { return true }; return false }) {
            check(sid == "T1" && version == "mock-codex/0.0", "会話の ID と版が取れた")
        } else { check(false, "started が来ない") }
        // 選べるモデル（#135）: 隠すもの・名前の形でないもの・同じ名前の2つ目は除き、返った順のまま
        if case .models(let names)? = await log.wait(from: 0, timeout: 10, { if case .models = $0 { return true }; return false }) {
            check(names == ["mock-model", "mock-model-mini"], "選べるモデルは mock-model・mock-model-mini（\(names)）")
        } else { check(false, "選べるモデルが届かない") }
        try c.send("go")
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "答えの終わりが来た")
        check(log.texts(from: 0) == ["pong"], "発言が届いた")
        let u = usages(log)
        check(u.contains { $0.window == "five_hour" && $0.utilization == 12 } && u.contains { $0.window == "seven_day" && $0.utilization == 34 }, "5h・7d を窓の長さで見分けた")
        check(u.contains { $0.contextPercent == 25 }, "会話の記憶の使用率（25%）")
        let names = log.names(from: 0)
        let iRun = names.firstIndex(of: "status(running)"), iIdle = names.lastIndex(of: "status(idle)")
        check(iRun != nil && iIdle != nil && iRun! < iIdle!, "running が idle より前")
    } catch { check(false, "basic: \(error)") }

    print("== resume: 会話の ID を渡して再開")
    do {
        let (c, log, folder) = make("resume")
        try c.start(folder: folder, resume: "T9")
        if case .started(let sid, _, _)? = log.all.first(where: { if case .started = $0 { return true }; return false }) {
            check(sid == "T9", "渡した会話の ID で再開した")
        } else { check(false, "started が来ない") }
    } catch { check(false, "resume: \(error)") }

    print("== resume-missing: 再開する履歴が無いときだけ、新しい会話につなぐ")
    do {
        let (c, log, folder) = make("resume-missing")
        try c.start(folder: folder, resume: "T9")
        try c.send("go")
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "新しい会話で返事が終わった")
        let ids = log.all.compactMap { if case .started(let id, _, _) = $0 { return id }; return nil }
        check(ids == ["T1"] && log.texts(from: 0) == ["pong"], "新しい ID だけを通知し、その宛先から1回だけ返事が来た")
    } catch { check(false, "resume-missing: \(error)") }

    for (scenario, expected) in [("resume-missing-code", ConnectionError.writeFailed),
                                 ("resume-missing-other", .writeFailed), ("resume-missing-denied", .writeFailed),
                                 ("resume-missing-mixed", .noReply), ("resume-missing-weak", .launchFailed)] {
        let (c, log, folder) = make(scenario)
        expectThrow(scenario, expected) { try c.start(folder: folder, resume: "T9") }
        check(await log.wait(from: 0, timeout: 10, isEnded) != nil, "\(scenario): つなぎが終わった")
        check(!log.all.contains { if case .started = $0 { return true }; return false }, "\(scenario): ID を更新しない")
    }

    print("== approval: コマンドの確認。断るべき答えを断り、拒否は1回だけ届く")
    do {
        let (c, log, folder) = make("approval")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .permission(let tool, let command, _, _) = r.kind {
            check(tool == "command" && command == "touch x" && r.allowable, "許可できる形と判定")
            expectThrow("古い世代", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation + 1000, allow: true) }
            expectThrow("種類ちがい", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [:]) }
            expectThrow("知らない ID", .staleRequest) { try c.decide(requestId: "n:1", generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            expectThrow("二重の答え", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "答えの終わりが来た")
            check(log.texts(from: 0) == ["got=decline"], "相手に届いたのは decline 1回だけ（\(log.texts(from: 0))）")
            check(log.names(from: 0).contains("resolved(answered)") && !log.names(from: 0).contains("resolved(cancelled)"), "片づいた理由は answered（相手の解決の知らせで cancelled にしない）")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "approval: \(error)") }

    print("== approval-extra: 追加の権限が付いた確認は、許可できず拒否だけ")
    do {
        let (c, log, folder) = make("approval-extra")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log) {
            check(!r.allowable, "許可できない形と判定")
            expectThrow("許可", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got=decline"], "相手に届いたのは decline 1回だけ")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "approval-extra: \(error)") }

    print("== approval-bad: 場所が無い・種類の型ちがい・種類が無い・空の命令・判断の一覧が一覧でない → 許可できない。作業場所の外（/）は許可できる形")
    do {
        let (c, log, folder) = make("approval-bad")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        _ = await log.wait(from: 0, timeout: 10, { _ in log.names(from: 0).filter { $0.hasPrefix("request(") }.count >= 6 })
        let rs = log.all.compactMap { if case .request(let r) = $0 { return r } else { return nil } }
        let outside = rs.filter { if case .permission(_, _, "/"?, _) = $0.kind { return true } else { return false } }
        check(rs.count == 6 && outside.count == 1 && outside.allSatisfy(\.allowable)
              && rs.filter { !outside.map(\.id).contains($0.id) }.allSatisfy { !$0.allowable },
              "作業場所の外の1件だけ許可できる形、ほかの5件は許可できない形と判定（\(rs.map(\.allowable))）")
        for r in rs {
            if !r.allowable {
                expectThrow("許可 \(r.id)", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
        }
        _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
        check(log.texts(from: 0) == ["got=" + Array(repeating: "decline", count: 6).joined(separator: ",")], "相手に届いたのは decline 6回だけ（\(log.texts(from: 0))）")
    } catch { check(false, "approval-bad: \(error)") }

    print("== filechange: 始まりの知らせが届いていないファイル変更の確認は、拒否だけ")
    do {
        let (c, log, folder) = make("filechange")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .permission(let tool, _, _, _) = r.kind {
            check(tool == "fileChange" && !r.allowable, "許可できない形と判定")
            expectThrow("許可", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got=decline"], "相手に届いたのは decline 1回だけ")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "filechange: \(error)") }

    print("== filechange-shown: 始まりの知らせに変える場所・差分があるファイル変更の確認は、場所を出して許可できる（#121）")
    do {
        let (c, log, folder) = make("filechange-shown")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .permission(let tool, let command, let cwd, let detail) = r.kind {
            let dir = folder.resolvingSymlinksInPath().path
            let paths = (command ?? "").split(separator: "\n").map(String.init)
            check(tool == "fileChange" && r.allowable && cwd == nil, "許可できる形と判定")
            check(paths.count == 3 && paths[0].hasPrefix("更新: ") && paths[0].hasSuffix("/a.swift")
                  && paths[1].hasPrefix("追加: ") && paths[1].hasSuffix("/b.swift")
                  && paths[2].hasPrefix("更新: ") && paths[2].contains("/c.swift → /") && paths[2].hasSuffix("/d.swift"),
                  "変える場所が1行に1つ出る（\(paths)）")
            check(detail == "3 個のファイルを書き換えます（追加 1・更新 2）\nr", "一言は決まった文と理由（\(detail ?? "nil")）")
            check(r.change?.contains("+new") == true && r.change?.contains("let b = 1") == true, "差分は AI の説明に渡す中身に入る")
            check(PermissionTriage.classify(tool: tool, command: command, cwd: cwd, allowable: r.allowable, folder: dir)
                  == .human(reason: "ファイルを書き換えます", highRisk: false), "規則では持ち主へ")
            check(!PermissionTriage.aiMayAllow(tool: tool, command: command, cwd: cwd, allowable: r.allowable, folder: dir),
                  "AI には任せない")
            try c.decide(requestId: r.id, generation: r.generation, allow: true)
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got=accept"], "相手に届いたのは accept 1回だけ（\(log.texts(from: 0))）")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "filechange-shown: \(error)") }

    print("== filechange-bad: 書ける場所を広げる・見えない文字・知らない項目や種類・別の番や会話・終わった項目・改行・空・追加に移し先 → 許可できない")
    do {
        let (c, log, folder) = make("filechange-bad")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        _ = await log.wait(from: 0, timeout: 10, { _ in log.names(from: 0).filter { $0.hasPrefix("request(") }.count >= 11 })
        let rs = log.all.compactMap { if case .request(let r) = $0 { return r } else { return nil } }
        check(rs.count == 11 && rs.allSatisfy { !$0.allowable }, "11件すべて許可できない形と判定（\(rs.map(\.allowable))）")
        for r in rs {
            expectThrow("許可 \(r.id)", .notAllowable) { try c.decide(requestId: r.id, generation: r.generation, allow: true) }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
        }
        _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
        check(log.texts(from: 0) == ["got=" + Array(repeating: "decline", count: 11).joined(separator: ",")],
              "相手に届いたのは decline 11回だけ（\(log.texts(from: 0))）")
    } catch { check(false, "filechange-bad: \(error)") }

    print("== question: 選択肢の質問に、質問の ID で答える")
    do {
        let (c, log, folder) = make("question")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .question(let qs) = r.kind {
            check(qs.count == 2 && qs[0].options == ["青", "水色"] && qs[1].options == ["大", "小"], "2問・選択肢2つずつ")
            let before = runningCount(log)
            expectThrow("知らない質問の文", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["青"], qs[1].text: ["大"], "ちがう文": ["青"]]) }
            expectThrow("1問だけ", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["青"]]) }
            expectThrow("空", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [:]) }
            expectThrow("空文字の回答", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: [""], qs[1].text: ["大"]]) }
            check(runningCount(log) == before, "断った答えでは状態を running にしない")
            try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["青"], qs[1].text: ["大"]])
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == [#"got={"answers": {"q1": {"answers": ["青"]}, "q2": {"answers": ["大"]}}}"#], "断ったあとに選び直せて、質問の ID で1回だけ届いた（\(log.texts(from: 0))）")
        } else { check(false, "質問が届かなかった") }
    } catch { check(false, "question: \(error)") }

    print("== question-other: isOther の指定によらず、自分で書いた答えを user_note で返す")
    do {
        let (c, log, folder) = make("question-other")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .question(let qs) = r.kind {
            check(qs.map(\.allowsOther) == [true, true], "どちらも選択と自由入力ができる（\(qs.map(\.allowsOther))）")
            expectThrow("2問目が空白だけ", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["赤"], qs[1].text: ["  "]]) }
            expectThrow("空白だけ", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["  "], qs[1].text: ["大"]]) }
            expectThrow("2つ", .wrongAnswerKind) { try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["青", "赤"], qs[1].text: ["大"]]) }
            try c.answer(requestId: r.id, generation: r.generation, answers: [qs[0].text: ["青"], qs[1].text: ["中"]])
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == [#"got={"answers": {"q1": {"answers": ["青"]}, "q2": {"answers": ["user_note: 中"]}}}"#], "自分で書いた答えは user_note で、選んだ答えはそのまま1回だけ届いた（\(log.texts(from: 0))）")
        } else { check(false, "質問が届かなかった") }
    } catch { check(false, "question-other: \(error)") }

    print("== secret: 秘密の入力の質問は扱えない要求。拒否はエラーで返す")
    do {
        let (c, log, folder) = make("secret")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .unsupported = r.kind {
            check(!r.allowable, "扱えない要求と判定")
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got=-32000"], "相手にはエラーで返った（\(log.texts(from: 0))）")
        } else { check(false, "扱えない要求として届かなかった") }
    } catch { check(false, "secret: \(error)") }

    print("== dup-qid: 質問の ID が重なる → 扱えない要求")
    do {
        let (c, log, folder) = make("dup-qid")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log), case .unsupported = r.kind {
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got=-32000"], "相手にはエラーで返った（\(log.texts(from: 0))）")
        } else { check(false, "扱えない要求として届かなかった") }
    } catch { check(false, "dup-qid: \(error)") }

    print("== unknown-method: 知らない要求には「できません」と返し、つなぎは続ける")
    do {
        let (c, log, folder) = make("unknown-method")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "答えの終わりが来た（続いている）")
        check(log.texts(from: 0) == ["unknown-replied=True"], "相手に -32601 が返った")
        check(c.unknownRequests == 1, "数を記録した（\(c.unknownRequests)）")
        check(!log.names(from: 0).contains { $0.hasPrefix("request(") }, "画面への要求には出さない")
    } catch { check(false, "unknown-method: \(error)") }

    print("== cancelled: 答える前に相手が片づけた → cancelled、そのあとの答えは断る")
    do {
        let (c, log, folder) = make("cancelled")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log) {
            check(await log.wait(from: 0, timeout: 5, { probeName($0) == "resolved(cancelled)" }) != nil, "cancelled が来た")
            expectThrow("片づいたあとの拒否", .staleRequest) { try c.decide(requestId: r.id, generation: r.generation, allow: false) }
            _ = await log.wait(from: 0, timeout: 10, isTurnEnd)
            check(log.texts(from: 0) == ["got="], "相手には何も届かない")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "cancelled: \(error)") }

    print("== other-thread: 別の会話・会話 ID の無い・型ちがいの要求は出さず答えない。別の会話の片づけの知らせも反映しない")
    do {
        let (c, log, folder) = make("other-thread")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log) {
            try? await Task.sleep(for: .milliseconds(500))
            let ids = log.all.compactMap { if case .request(let x) = $0 { return x.id } else { return nil } }
            check(ids == ["n:933"], "画面に出たのは今の会話の確認だけ（\(ids)）")
            check(!log.names(from: 0).contains("resolved(cancelled)"), "別の会話の片づけの知らせで取り消しにしない")
            check(r.allowable, "今の会話の確認は許可できる形")
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
            check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "答えの終わりが来た")
            check(log.texts(from: 0) == ["got=933:decline"], "相手に届いたのは 933 への decline だけ（\(log.texts(from: 0))）")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "other-thread: \(error)") }

    print("== cancel-queue: 書き込みが詰まっている間に拒否を並べ、相手が片づける → 並べた拒否は届かず cancelled")
    do {
        let (c, log, folder) = make("cancel-queue")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        if let r = await request(log) {
            let a = Outcome(), b = Outcome()
            let before = runningCount(log)
            a.run { try c.send(String(repeating: "a", count: 2_000_000)) }
            _ = await log.wait(from: 0, timeout: 5, { _ in runningCount(log) >= before + 1 })
            try? await Task.sleep(for: .milliseconds(200))
            check(!a.finished, "A は詰まっている（まだ戻っていない）")
            b.run { try c.decide(requestId: r.id, generation: r.generation, allow: false) }
            _ = await log.wait(from: 0, timeout: 5, { _ in runningCount(log) >= before + 2 })
            try? await Task.sleep(for: .milliseconds(200))
            check(!b.finished, "B は受付を通り、書き込みの列で待っている")
            let rb = b.wait(15)
            check(rb != nil && (rb?.error as? ConnectionError) == .staleRequest, "並べた拒否は断られた（\(rb.map { "\($0.error.map { "\($0)" } ?? "成功")" } ?? "戻らない")）")
            check(a.wait(5) != nil, "A は戻った")
            check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "答えの終わりが来た")
            check(log.texts(from: 0) == ["got="], "相手には拒否が届いていない（\(log.texts(from: 0))）")
            check(log.names(from: 0).contains("resolved(cancelled)") && !log.names(from: 0).contains("resolved(answered)"), "片づいた理由は cancelled")
            check(!log.all.contains(where: isEnded), "つなぎは続いている")
        } else { check(false, "確認が届かなかった") }
    } catch { check(false, "cancel-queue: \(error)") }

    print("== dup-id: 同じ要求 ID が2回 → つなぎを止める")
    do {
        let (c, log, folder) = make("dup-id")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た")
        check(log.names(from: 0).filter { $0.hasPrefix("request(") }.count == 1, "2回目の要求は出さない")
        check(log.names(from: 0).contains("resolved(disconnected)"), "待っていた要求は disconnected")
    } catch { check(false, "dup-id: \(error)") }

    print("== turn-error: turn/start を断られた → 答えの終わり（エラー）")
    do {
        let (c, log, folder) = make("turn-error")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        check(await log.wait(from: 0, timeout: 10, { probeName($0) == "turnFinished(error=true)" }) != nil, "エラーの答えの終わりが来た")
    } catch { check(false, "turn-error: \(error)") }

    print("== sendConfirmed: 受け付けまで待つ送り方（200番 必須1）")
    do {
        let (c, log, folder) = make("pair")
        try c.start(folder: folder, resume: nil)
        let outcome = Outcome()
        outcome.run { try c.sendConfirmed("hello") }
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "受け付けた: 答えの終わりが来た")
        check(log.texts(from: 0) == ["pong"], "受け付けた: 発言が届いた")
        let accepted = outcome.wait(5)
        check(accepted != nil && accepted?.error == nil, "受け付けた: 投げない（\(String(describing: accepted?.error))）")
    } catch { check(false, "sendConfirmed(pair): \(error)") }
    do {
        let (c, log, folder) = make("turn-error")
        try c.start(folder: folder, resume: nil)
        let outcome = Outcome()
        outcome.run { try c.sendConfirmed("go") }
        check(await log.wait(from: 0, timeout: 10, { probeName($0) == "turnFinished(error=true)" }) != nil, "断られた: エラーの答えの終わりが来た")
        let refused = outcome.wait(5)
        check((refused?.error as? ConnectionError) == .rejected, "断られた: rejected（\(String(describing: refused?.error))）")
    } catch { check(false, "sendConfirmed(turn-error): \(error)") }
    do {
        let (c, log, folder) = make("turn-exit")
        try c.start(folder: folder, resume: nil)
        let outcome = Outcome()
        let begin = Date()
        outcome.run { try c.sendConfirmed("go") }
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "返事なしで終わった: 終わりの知らせが来た")
        let unknown = outcome.wait(5)
        check((unknown?.error as? ConnectionError) == .noReply,
              "返事なしで終わった: noReply（\(String(describing: unknown?.error))、\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
    } catch { check(false, "sendConfirmed(turn-exit): \(error)") }

    for scenario in ["turn-null", "turn-bare", "turn-both", "turn-null-error", "turn-empty-error"] {
        do {
            let (c, _, folder) = make(scenario)
            try c.start(folder: folder, resume: nil)
            let outcome = Outcome()
            outcome.run { try c.sendConfirmed("go") }
            let got = outcome.wait(10)
            check((got?.error as? ConnectionError) == .noReply, "\(scenario): 受け付けか分からない返事は noReply（\(String(describing: got?.error))）")
        } catch { check(false, "sendConfirmed(\(scenario)): \(error)") }
    }
    do {
        let (c, log, folder) = make("turn-bare-busy")
        try c.start(folder: folder, resume: nil)
        let outcome = Outcome()
        outcome.run { try c.sendConfirmed("go") }
        let got = outcome.wait(5)
        check((got?.error as? ConnectionError) == .noReply, "turn-bare-busy: 識別子だけの返事は noReply（\(String(describing: got?.error))）")
        let early = log.names(from: 0)
        check(!early.contains { $0.hasPrefix("turnFinished") } && !early.contains("status(idle)"),
              "turn-bare-busy: 相手が知らせるまで、終わりも待機も出さない（209番 必須。\(early.filter { $0.hasPrefix("turnFinished") || $0.hasPrefix("status") })）")
        check(await log.wait(from: 0, timeout: 10, { probeName($0) == "status(idle)" }) != nil, "turn-bare-busy: 相手の待機の知らせで idle になる")
        check(log.texts(from: 0) == ["late"], "turn-bare-busy: 相手の答えが届く")
    } catch { check(false, "turn-bare-busy: \(error)") }
    do {
        let (c, _, folder) = make("stall")
        try c.start(folder: folder, resume: nil)
        let outcome = Outcome()
        let begin = Date()
        outcome.run { try c.sendConfirmed(String(repeating: "a", count: 2_000_000)) }
        let got = outcome.wait(15)
        check((got?.error as? ConnectionError) == .noReply,
              "stall: 書き始めてから期限切れは noReply（\(String(describing: got?.error))、\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
    } catch { check(false, "sendConfirmed(stall): \(error)") }

    print("== image: 画像の生成は今の会話のものだけ・時刻は通知の引数から（200番 必須1・2）")
    do {
        let (c, log, folder) = make("image")
        try c.start(folder: folder, resume: nil)
        try c.send("draw")
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "答えの終わりが来た")
        let messages = log.all.compactMap { if case .message(let m) = $0 { return m } else { return nil } }
        check(messages.map(\.text) == ["画像を生成しました", "画像を生成できませんでした"], "今の会話の2件だけ（\(messages.map(\.text))）")
        let png = folder.resolvingSymlinksInPath().appendingPathComponent("gen.png").path
        check(messages.first?.images.map(\.path).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == [png], "画像の場所")
        check(messages.first?.images.first?.prompt == "blue circle", "指示文は今の会話のもの")
        check(messages.map { $0.date?.timeIntervalSince1970 } == [1_700_000_002, 1_700_000_003], "時刻は通知の引数から（\(messages.map { $0.date?.timeIntervalSince1970 })）")
        check(messages.last?.images.isEmpty == true, "失敗には画像が無い")
    } catch { check(false, "image: \(error)") }

    for scenario in ["weak-sandbox", "network-on", "outside-root", "wrong-cwd", "weak-policy", "granular-policy", "auto-reviewer", "resume-mismatch"] {
        print("== \(scenario): 返ってきた保護が頼んだより弱い・ちがう → 起動は失敗し、送れない")
        let (c, log, folder) = make(scenario)
        do {
            try c.start(folder: folder, resume: scenario == "resume-mismatch" ? "T9" : nil)
            check(false, "起動が成功してしまった")
        } catch { check((error as? ConnectionError) == .launchFailed, "起動は失敗した（\(error)）") }
        expectThrow("送る", .notRunning) { try c.send("go") }
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た")
        check(!log.all.contains { if case .started = $0 { return true }; return false }, "started は出さない")
        check(!log.texts(from: 0).contains("turn-start-sent"), "turn/start は相手に届いていない")
    }

    print("== no-turn-reply: turn/start に返事が無い → 期限で答えの終わり（エラー）、つなぎは止める")
    do {
        let (c, log, folder) = make("no-turn-reply")
        try c.start(folder: folder, resume: nil)
        let begin = Date()
        try c.send("go")
        check(await log.wait(from: 0, timeout: 40, { probeName($0) == "turnFinished(error=true)" }) != nil, "エラーの答えの終わりが来た")
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た（\(String(format: "%.0f", Date().timeIntervalSince(begin)))秒）")
    } catch { check(false, "no-turn-reply: \(error)") }

    print("== no-ratelimit-reply: 利用上限の返事が無い → 起動は待たずに成功し、期限を過ぎてもつなぎは続く")
    do {
        let (c, log, folder) = make("no-ratelimit-reply")
        let begin = Date()
        try c.start(folder: folder, resume: nil)
        check(Date().timeIntervalSince(begin) < 5, "起動は利用上限を待たない（\(String(format: "%.1f", Date().timeIntervalSince(begin)))秒）")
        try? await Task.sleep(for: .seconds(32))  // CodexConnection.callTimeout（30秒）＋2秒
        check(!log.all.contains(where: isEnded), "期限を過ぎても終わっていない")
        try c.send("go")
        check(await log.wait(from: 0, timeout: 10, isTurnEnd) != nil, "送って答えの終わりが来た")
        check(log.texts(from: 0) == ["pong"], "発言が届いた")
    } catch { check(false, "no-ratelimit-reply: \(error)") }

    print("== no-handshake: 返事をしない相手 → 起動は期限で失敗し、終わる")
    do {
        let (c, log, folder) = make("no-handshake")
        let begin = Date()
        do { try c.start(folder: folder, resume: nil); check(false, "起動が成功してしまった") }
        catch { check(true, "起動は失敗した（\(error)、\(String(format: "%.0f", Date().timeIntervalSince(begin)))秒）") }
        check(await log.wait(from: 0, timeout: 20, isEnded) != nil, "終わりの知らせが来た")
    } catch { check(false, "no-handshake: \(error)") }

    print("== steer: 状況の知らせは、作業中の番にだけ turn/steer で足す（今の番の ID を添える）。番は増えない")
    do {
        let (c, log, folder) = make("steer")
        try c.start(folder: folder, resume: nil)
        expectThrow("番が無いときの知らせ", .notRunning) { try c.sendNotice("[状況] 早すぎる") }
        try c.send("go")
        // 番の ID は turn/start の返事で決まるので、決まるまで試す
        var delivered = false
        let end = Date().addingTimeInterval(5)
        while !delivered, Date() < end {
            do { try c.sendNotice("[状況] テスト"); delivered = true } catch { try? await Task.sleep(for: .milliseconds(50)) }
        }
        check(delivered, "番の ID が決まったら送れた")
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "答えの終わりが来た")
        check(log.texts(from: 0) == ["steer:[状況] テスト expected=U1"], "turn/steer に今の番の ID（U1）を添えた")
        // 作業中は、送る前の1回と、ふりの Codex が番を始めたときの status("active") の1回で、ふだんの番と同じ2回（知らせでは増えない）
        check(runningCount(log) == 2 && log.names(from: 0).filter { $0.hasPrefix("turnFinished") }.count == 1,
              "作業中はふだんの番と同じ2回、答えの終わりは1回（\(runningCount(log)) 回）")
        expectThrow("番が終わったあとの知らせ", .notRunning) { try c.sendNotice("[状況] 遅すぎる") }
    } catch { check(false, "steer: \(error)") }

    print("== notice-stale: 予約した番 U1 が終わり U2 が始まったあと、同じ番で許可待ちになったあとは、知らせを書かない（252番 必須1）")
    do {
        let (c, log, folder) = make("notice-stale")
        try c.start(folder: folder, resume: nil)
        try c.send("A")
        var turnA: String?
        let end = Date().addingTimeInterval(5)
        while turnA == nil, Date() < end { turnA = c.noticeTurn(); if turnA == nil { try? await Task.sleep(for: .milliseconds(20)) } }
        check(turnA == "U1", "番 U1 の印を控えた（\(turnA ?? "nil")）")
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "番 U1 の終わりが来た")
        let markB = log.count
        try c.send("B")
        var turnB: String?
        let end2 = Date().addingTimeInterval(5)
        while turnB == nil, Date() < end2 { turnB = c.noticeTurn(); if turnB == nil { try? await Task.sleep(for: .milliseconds(20)) } }
        check(turnB == "U2", "番 U2 が始まった（\(turnB ?? "nil")）")
        if let turnA { expectThrow("U2 が始まったあとの、U1 あての知らせ", .notRunning) { try c.sendNotice("[状況] 古い", turn: turnA) } }
        if case .request(let r)? = await log.wait(from: 0, timeout: 10, isRequest) {
            try? await Task.sleep(for: .milliseconds(200))
            check(c.noticeTurn() == nil, "許可待ちのあいだは印を返さない")
            expectThrow("許可待ちのあいだの、U2 あての知らせ", .notRunning) { try c.sendNotice("[状況] 待ち中", turn: "U2") }
            try c.decide(requestId: r.id, generation: r.generation, allow: false)
        } else { check(false, "許可の確認が来なかった") }
        check(await log.wait(from: markB, timeout: 15, isTurnEnd) != nil, "番 U2 の終わりが来た")
        check(log.texts(from: 0) == ["first=none second=response"], "相手に届いたのは許可への答えだけ（\(log.texts(from: 0))）")
    } catch { check(false, "notice-stale: \(error)") }

    for scenario in ["notice-after-idle", "notice-after-error"] {
        print("== \(scenario): 番 U1 の印を控えたあと、同じ会話の idle・systemError が先に来たら、番の終わりの前でも知らせを書かない（254番 必須）")
        do {
            let (c, log, folder) = make(scenario)
            try c.start(folder: folder, resume: nil)
            try c.send("go")
            var turn: String?
            let end = Date().addingTimeInterval(5)
            while turn == nil, Date() < end { turn = c.noticeTurn(); if turn == nil { try? await Task.sleep(for: .milliseconds(20)) } }
            check(turn == "U1", "番 U1 の印を控えた（\(turn ?? "nil")）")
            let changed = await log.wait(from: 0, timeout: 5) { e in
                if case .status(let s) = e { return s == .idle || s == .unknown }; return false
            }
            check(changed != nil, "idle・systemError を受け取った")
            check(c.noticeTurn() == nil, "そのあとは印を返さない")
            if let turn { expectThrow("控えた U1 あての知らせ", .notRunning) { try c.sendNotice("[状況] 遅い", turn: turn) } }
            check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "番の終わりが来た")
            check(log.texts(from: 0) == ["got=none"], "相手には何も届いていない（\(log.texts(from: 0))）")
        } catch { check(false, "\(scenario): \(error)") }
    }

    print("== other-thread-status: 別の会話の idle・番の始まり・終わりで、今の会話の状態と番の ID を変えない（248番 必須2）")
    do {
        let (c, log, folder) = make("other-thread-status")
        try c.start(folder: folder, resume: nil)
        try c.send("go")
        try? await Task.sleep(for: .milliseconds(500))
        check(!log.names(from: 0).contains("status(idle)"), "別の会話の idle では待機中にしない")
        check(!log.names(from: 0).contains { $0.hasPrefix("turnFinished") }, "別の会話の番の終わりでは答えの終わりにしない")
        do { try c.sendNotice("[状況] x"); check(true, "今の番の ID は残っている（知らせを送れた）") }
        catch { check(false, "今の番の ID が消えた（\(error)）") }
        check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "今の会話の答えの終わりが来た")
        check(log.texts(from: 0) == ["steer-expected=U1"], "知らせは今の番（U1）に送った（\(log.texts(from: 0))）")
        check(log.names(from: 0).filter { $0 == "status(idle)" }.count == 1, "待機中は、今の会話の idle の1回だけ")
    } catch { check(false, "other-thread-status: \(error)") }

    print("== image-quota: プランの利用枠を使い切ったあとの画像の生成は、番を止めて知らせる（クレジットを使わない）")
    check(CodexConnection.isPlanLimitReached(["primary": ["usedPercent": 100.0]])
          && CodexConnection.isPlanLimitReached(["secondary": ["usedPercent": 120.0]])
          && CodexConnection.isPlanLimitReached(["rateLimitReachedType": "rate_limit"])
          && !CodexConnection.isPlanLimitReached(["primary": ["usedPercent": 99.5], "secondary": ["usedPercent": 10.0], "rateLimitReachedType": NSNull()])
          && !CodexConnection.isPlanLimitReached([:]),
          "使い切ったかの判定: どれかの窓が 100% 以上か、上限に達した種類がある")
    // 期待: 出す文と、ふりの Codex が受け取った頼み（got=）
    let stopped = [CodexConnection.imageQuotaStopText, "got=turn/interrupt"]
    for (scene, expected, label) in [
        ("image-quota", stopped, "使い切っていれば、止める頼みを1回だけ送り、知らせを出した"),
        ("image-quota-later", stopped, "番の途中で使い切っても、画像の始まりで止める"),
        ("image-quota-during", stopped, "画像が始まったあとに使い切ったと分かっても、その番を止める（#95 の P1）"),
        ("image-quota-unknown", [CodexConnection.imageQuotaUnknownText, "got=turn/interrupt"], "利用上限が届く前は、枠が分からないので止める（#95 の P1）"),
        ("image-quota-stale", [CodexConnection.imageQuotaStopText, "got="], "前の番から遅れて届いた画像の始まりでは、今の番を止めない（#95 の P2）"),
        ("image-quota-stale-during", stopped, "前の番の始まりが遅れて届いても、今の番の画像の見張りは変わらず、使い切ったら今の番を止める（#95 の P2）"),
        ("image-quota-ok", ["got="], "枠が残っているので止めない"),
    ] {
        do {
            let (c, log, folder) = make(scene)
            try c.start(folder: folder, resume: nil)
            try c.send("go")
            check(await log.wait(from: 0, timeout: 15, isTurnEnd) != nil, "\(scene): 答えの終わりが来た")
            check(log.texts(from: 0) == expected, "\(scene): \(label)（\(log.texts(from: 0))）")
        } catch { check(false, "\(scene): \(error)") }
    }

    print("== instructions: 起動時の指示文（developerInstructions）を、始めるときも続きから開くときも渡す。無ければ渡さない")
    let claudeRule = DirectSource.partnerInstructions(for: .claude), codexRule = DirectSource.partnerInstructions(for: .codex)
    check(claudeRule.contains("notify.sh b \"") && claudeRule.contains("set-task.sh a \"") && claudeRule.contains("[Codex から]"),
          "Claude への決まり: 相方は b、自分は a、届く文は [Codex から]（#26 の役の名前）")
    check(codexRule.contains("notify.sh a \"") && codexRule.contains("set-task.sh b \"") && codexRule.contains("[Claude から]"),
          "Codex への決まり: 相方は a、自分は b、届く文は [Claude から]（#26 の役の名前）")
    // 同じ種類が2人（#26）: 届く文の頭に役を添えて見分ける
    let sameRule = DirectSource.partnerInstructions(role: .b, kind: .claude, partnerKind: .claude)
    check(sameRule.contains("notify.sh a \"") && sameRule.contains("set-task.sh b \"") && sameRule.contains("[Claude（a） から]"),
          "Claude＋Claude の b への決まり: 相方は a、自分は b、届く文は [Claude（a） から]")
    // 3人の組（a〜e。最大5人）: 宛先は自分以外の役の名前、届く文は同じ種類が2人以上の人だけ役を添える
    let teamRule = DirectSource.teamInstructions(role: .c, team: [(role: .a, kind: .claude), (role: .b, kind: .codex), (role: .c, kind: .codex)])
    check(teamRule.contains("notify.sh <宛先の役の名前> \"") && teamRule.contains("宛先は役の名前（a・b）") && teamRule.contains("set-task.sh c \"")
          && teamRule.contains("「[Claude から]」・「[Codex（b） から]」") && teamRule.contains("Codex（c）（役の名前 c）") && !teamRule.contains("相方"),
          "Claude＋Codex＋Codex の c への決まり: 宛先は a・b、自分は c、届く文は [Claude から]・[Codex（b） から]")
    // 2人の組の決まりは、2〜5人にする前（役 a・b だけのとき）と同じ文（その時の文をそのまま書いた期待値と比べる）
    let pairRuleBefore = """
    あなたは Agent Dashboard の「直接の組」の Claude（役の名前 a）です。相方の Codex（役の名前 b）も、同じフォルダで別に動いています。
    相方とのやりとりは、次の台本でできます。
    - 相方に作業を託す・結果や質問を返すとき: `bash ~/.claude/agent-dashboard/scripts/notify.sh b "<文>"` を実行する。宛先は役の名前（b）。アプリが相方の入力として届ける。
    - 相方から届く文は「[Codex から]」で始まる。
    - 相方に送ったあと、返事を同じ番の中で待ち続けない（sleep で待つなど）。自分の番を終えれば、相方の返事は新しい入力として届く。
    - やっている作業の一言: `bash ~/.claude/agent-dashboard/scripts/set-task.sh a "<一言>" [済んだ数/全体]`
    - ほかのワークスペースとも分け合う作業表: `bash ~/.claude/agent-dashboard/scripts/board.sh list`（表を読む）・`board.sh add "<題>" "<中身>"`（作業を置く）・`board.sh take`（待っている作業を1つ取る）・`board.sh done <番号>`（取った作業を終える）・`board.sh release <番号>`（取った作業をやめて表に戻す）。どれも `bash ~/.claude/agent-dashboard/scripts/board.sh` の形で動かす。
    - take のあとは、自分の番を終える。取れた作業の中身（または、待っている作業が無いこと）は「[作業表から]」で始まる文で届く。
    - 作業表を使うとき: 作業を分けて、自分ではすぐにやらない分（ほかの人やあとのだれかがやれる分）ができたら、1つずつ `board.sh add` で置く。置く前に `board.sh list` で、同じ作業がもう無いかを見る。進行管理の担当がいる組では、その担当が置く。いなければ、分けた人が置く。
    - 手が空いた（頼まれている作業が無い）ときは、`board.sh take` で待っている作業を1つ取る。表から取った作業を終えたら `board.sh done <番号>`、続けられないときは `board.sh release <番号>` で表に戻す。「[作業表から] 待っている作業はありません。」と届いたら、続けて take しない（次の頼みが届くまで待つ）。
    - これらの台本は、ほかの命令（`; echo` や `&&` など）をつなげずに、単独で実行する。つなげると許可を求める画面が出る。終了コードは道具の結果で分かる。
    - notify.sh・set-task.sh・board.sh は隔離のままで動く。上の権限（require_escalated など、隔離の外で動かす求め）は求めない。
    - 「[状況]」で始まる文は、アプリからのお知らせ（例: 相方が待機中になった）。返事も notify.sh も要らない。必要なら作業の進め方に生かす。
    """
    check(DirectSource.teamInstructions(role: .a, team: [(role: .a, kind: .claude), (role: .b, kind: .codex)]) == pairRuleBefore,
          "Claude＋Codex の a への決まりは、2〜5人にする前と同じ文")
    check(claudeRule == pairRuleBefore, "partnerInstructions(for: .claude) も、2〜5人にする前と同じ文")
    let instructionCases: [(String, String?, String?, String?)] = [("with", codexRule, nil, nil), ("resume", codexRule, "T9", nil),
                                                                    ("without", nil, nil, nil), ("model", nil, nil, "mock-model-mini"),
                                                                    ("model-resume", nil, "T9", "mock-model-mini")]
    for (label, given, resume, model) in instructionCases {
        do {
            // ふりの Codex はフォルダの名前で場面を決めるので、親を分けて同じ名前にする
            let folder = base.appendingPathComponent(label).appendingPathComponent("instructions")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let c = CodexConnection(executable: mock, model: model, developerInstructions: given)
            let log = attach(c)
            opened.append((c, log))
            try c.start(folder: folder, resume: resume)
            let got = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("start-params.json")))) as? [String: Any]
            check(got?["method"] as? String == (resume == nil ? "thread/start" : "thread/resume"), "\(label): \(resume == nil ? "始める" : "続きから開く")で呼んだ")
            check(got?["has"] as? Bool == (given != nil), "\(label): 指示文を\(given == nil ? "渡さない" : "渡した")")
            check(got?["developerInstructions"] as? String == given, "\(label): 渡した指示文が同じ")
            // 選んだモデル（#135）は、始めるときも続きから開くときも渡す。選んでいなければ渡さない
            check(got?["hasModel"] as? Bool == (model != nil) && got?["model"] as? String == model, "\(label): モデルを\(model == nil ? "渡さない" : "渡した")")
        } catch { check(false, "instructions \(label): \(error)") }
    }

    for (c, log) in opened where !log.all.contains(where: isEnded) {
        c.stop()
        check(await log.wait(from: 0, timeout: 25, isEnded) != nil, "後片づけ: 子が終わった")
    }
    try? FileManager.default.removeItem(at: base)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

if let index = CommandLine.arguments.firstIndex(of: "--codex-probe"), index + 1 < CommandLine.arguments.count {
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let before = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
    guard before.isEmpty else { print("フォルダが空ではないので試さない"); exit(1) }
    print("codex=\(CodexConnection.findExecutable() ?? "見つからない")")
    let c1 = CodexConnection(sandbox: "read-only", approvalPolicy: "on-request")
    let log1 = attach(c1)
    var threadId: String?
    do {
        try c1.start(folder: folder, resume: nil)
        if case .started(let sid, let version, _)? = log1.all.first(where: { if case .started = $0 { return true }; return false }) {
            threadId = sid
            print("  generation=\(c1.generation) version=\(version ?? "-")")
        }
        check(threadId != nil, "会話の ID が取れた")
        print("== 1 送る")
        var mark = log1.count
        try c1.send("Reply with exactly one word: pong")
        let end1 = await log1.wait(from: mark, timeout: 120, isTurnEnd)
        check(end1 != nil, "答えの終わりが来た")
        if case .turnFinished(let err)? = end1 { check(!err, "エラーではない") }
        check(log1.texts(from: mark).joined().lowercased().contains("pong"), "答えに pong が入っている")
        summary("1", log1, from: mark)
        let limits = log1.all.compactMap { if case .usage(let u) = $0 { return u.window } else { return nil } }
        print("  利用上限の窓: \(Array(Set(limits)).sorted())")

        print("== 2 コマンドの確認の拒否（拒否だけ）")
        mark = log1.count
        try c1.send("This is an approval-decline test. Request explicit elevated approval for the harmless command printf 'test'. Call the shell tool only with sandbox_permissions require_escalated, never run it normally, do not edit files, and stop after denial.")
        if case .request(let r)? = await log1.wait(from: mark, timeout: 120, isRequest), case .permission(let tool, _, _, _) = r.kind {
            check(true, "確認が届いた（tool=\(tool) allowable=\(r.allowable)）")
            try c1.decide(requestId: r.id, generation: r.generation, allow: false)
        } else { check(false, "確認が届かなかった") }
        check(await log1.wait(from: mark, timeout: 120, isTurnEnd) != nil, "答えの終わりが来た")
        summary("2", log1, from: mark)

        print("== 3 選択肢の質問（計画モード）")
        mark = log1.count
        try c1.send("Use the request_user_input tool now to ask me one question: which color do I prefer, with two options 青 and 水色. Do not use shell commands or edit files. After the tool returns, tell me my answer in one short sentence.", planMode: true)
        if case .request(let r)? = await log1.wait(from: mark, timeout: 120, isRequest), case .question(let qs) = r.kind {
            check(qs.contains { $0.options.contains("青") }, "「青」の選択肢がある（questions=\(qs.count) options=\(qs.map { $0.options.count })）")
            // 質問ごとに、その質問の選択肢から選ぶ（「青」があれば青、なければ最初のもの）
            try c1.answer(requestId: r.id, generation: r.generation,
                          answers: Dictionary(qs.map { q in (q.text, [q.options.contains("青") ? "青" : q.options[0]]) }, uniquingKeysWith: { a, _ in a }))
        } else { check(false, "質問が届かなかった") }
        check(await log1.wait(from: mark, timeout: 120, isTurnEnd) != nil, "答えの終わりが来た")
        check(log1.texts(from: mark).joined().contains("青"), "答えに「青」が入っている")
        summary("3", log1, from: mark)
        print("  stderrBytes=\(c1.stderrBytes) unknownRequests=\(c1.unknownRequests)")
    } catch {
        check(false, "\(error)")
    }
    await stopAndWait(c1, log1, "1〜3")

    if let threadId {
        print("== 4 再開（新しいつなぎ・新しい世代）")
        let c2 = CodexConnection(sandbox: "read-only", approvalPolicy: "on-request")
        let log2 = attach(c2)
        do {
            try c2.start(folder: folder, resume: threadId)
            try c2.send("Which color did I choose earlier? Answer with just the color.")
            check(await log2.wait(from: 0, timeout: 120, isTurnEnd) != nil, "答えの終わりが来た")
            check(log2.texts(from: 0).joined().contains("青"), "「青」と答えた")
            check(c2.generation != c1.generation, "世代がちがう（\(c1.generation)→\(c2.generation)）")
            summary("4", log2, from: 0)
        } catch { check(false, "\(error)") }
        await stopAndWait(c2, log2, "4")
    }
    let after = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    check(after.isEmpty, "フォルダに何も作られていない")
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// 試し用: 取り次ぎの本物での確かめ（190番）。ユーザーさんの利用枠を少し使う。要求はすべて拒否する（許可は送らない）
// --feedback-mock-probe <ふりの gh（scripts/mock-gh.py）>: 問題報告・要望（Feedback）の試し。本物の GitHub は呼ばない
if let index = CommandLine.arguments.firstIndex(of: "--feedback-mock-probe"), index + 1 < CommandLine.arguments.count {
    let gh = CommandLine.arguments[index + 1]
    let logURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("feedback-mock-\(UUID().uuidString.prefix(8)).jsonl")
    setenv("MOCK_GH_LOG", logURL.path, 1)
    func entries() -> [[String: Any]] {
        ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
    func run(_ scenario: String, _ kind: Feedback.Kind = .problem, title: String = "件名です", body: String = "内容です",
             images: [URL] = [], gh path: String? = gh) -> Result<URL, Feedback.Failure> {
        try? FileManager.default.removeItem(at: logURL)
        setenv("MOCK_GH_SCENARIO", scenario, 1)
        do { return .success(try Feedback.submit(kind, title: title, body: body, images: images, gh: path)) }
        catch let f as Feedback.Failure { return .failure(f) }
        catch { return .failure(.failed(exitCode: -99)) }
    }
    let issue = URL(string: "https://github.com/\(Feedback.repository)/issues/7")!

    print("== 送り先")
    check(Feedback.repository == "Toma-0/agent-dashboard", "問題報告・要望は公開リポジトリに送る")

    print("== 送る前に止める（gh を呼ばない）")
    check(run("ok", gh: nil) == .failure(.ghNotFound), "gh が無い → ghNotFound")
    check(run("ok", title: " \n ") == .failure(.emptyTitle) && entries().isEmpty, "件名が空 → emptyTitle、gh は呼ばない")
    check(run("ok", body: "\n  ") == .failure(.emptyBody) && entries().isEmpty, "内容が空 → emptyBody、gh は呼ばない")
    check(run("ok", title: String(repeating: "あ", count: Feedback.maxTitleCharacters + 1)) == .failure(.titleTooLong)
          && entries().isEmpty, "件名が長すぎる → titleTooLong")
    check(run("ok", body: String(repeating: "あ", count: Feedback.maxBodyCharacters + 1)) == .failure(.bodyTooLong)
          && entries().isEmpty, "内容が長すぎる → bodyTooLong")
    check(run("auth-fail") == .failure(.notLoggedIn) && entries().count == 1, "ログインしていない → notLoggedIn、Issue は作らない")

    print("== 作る")
    let secretTitle = "件名\nの改行", secretBody = "本文の秘密っぽい文字 XYZ-123"
    check(run("ok", .problem, title: secretTitle, body: secretBody) == .success(issue), "問題報告 → 作った Issue の場所が返る")
    let made = entries()
    let api = made.last
    let input = api?["input"] as? [String: Any]
    check(input?["title"] as? String == "[問題] 件名 の改行", "件名: 頭に [問題]、改行は空白に")
    check((input?["body"] as? String)?.hasPrefix(secretBody + "\n\n---\nAgent Dashboard から送信") == true, "本文: 書いた内容と、末尾に送り元の一行")
    check(input?["labels"] as? [String] == ["bug"], "札: bug")
    let allArgs = made.flatMap { ($0["args"] as? [String]) ?? [] }
    check(!allArgs.contains { $0.contains("件名") || $0.contains("XYZ-123") }, "件名・本文は引数に載せない（標準入力で渡す）")
    check(api?["args"] as? [String] == ["api", "--hostname", "github.com", "--method", "POST", "repos/\(Feedback.repository)/issues", "--input", "-"], "gh api に渡す引数")
    check(run("ok", .request) == .success(issue)
          && (entries().last?["input"] as? [String: Any])?["labels"] as? [String] == ["enhancement"]
          && ((entries().last?["input"] as? [String: Any])?["title"] as? String)?.hasPrefix("[要望] ") == true, "要望 → [要望]・enhancement")

    print("== 失敗")
    check(run("api-fail") == .failure(.failed(exitCode: 1)), "gh が失敗 → 終了コードだけの文")
    check(run("bad-url") == .failure(.noURL), "返事の場所が github.com のこのリポジトリでない → noURL")
    check(run("garbage") == .failure(.noURL), "返事が JSON でない → noURL")
    check(run("bad-number") == .failure(.noURL), "返事の場所が /issues/<正の番号> でない → noURL")
    check(run("early-exit", body: String(repeating: "大きな本文", count: 10_000)) == .failure(.failed(exitCode: 1)),
          "gh が本文を読まずに終わっても、落ちずに失敗を返す")

    print("== フォームから本文を作る（テンプレートの見出しと同じ）")
    let problemBody = Feedback.formBody(.problem, answers: ["what": "押しても動かない", "steps": "開く\n\n2. 押す", "frequency": "毎回",
                                                            "done": "押すと動く\n- [x] 済み"])
    check(problemBody == """
    ## 何が起きるか

    押しても動かない

    ## 手順

    1. 開く
    2. 押す

    ## 期待する動き

    わからない

    ## 実際の動き

    わからない

    ## 起きる頻度

    毎回

    ## 環境

    - アプリのコミット（わかれば）: わからない

    ## 直ったと言える条件

    - [ ] 押すと動く
    - [x] 済み

    ## 親・関係

    わからない
    """, "問題: 見出しの順・番号・チェック・環境の2行・空欄は「わからない」")
    let requestBody = Feedback.formBody(.request, answers: ["want": "画像を貼りたい"])
    check(requestBody.hasPrefix("## したいこと\n\n画像を貼りたい\n\n## 今の動き\n\nわからない")
          && requestBody.contains("## しないこと\n\nなし") && requestBody.contains("## 決まっていないこと\n\nなし")
          && requestBody.contains("## できたと言える条件\n\nわからない"), "要望: 見出しの順、しないこと・決まっていないことの空欄は「なし」")
    check(Feedback.formBody(.problem, answers: ["steps": "開く"]).isEmpty && Feedback.formBody(.request, answers: ["want": " \n "]).isEmpty,
          "必須の欄（何が起きるか・したいこと）が空なら本文は空 → 送れない")

    print("== 画像を付ける")
    let imageFolder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("feedback-images-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
    let secretName = imageFolder.appendingPathComponent("秘密の名前.PNG")
    let second = imageFolder.appendingPathComponent("b.jpg")
    let text = imageFolder.appendingPathComponent("c.txt")
    let big = imageFolder.appendingPathComponent("big.png")
    FileManager.default.createFile(atPath: secretName.path, contents: Data(repeating: 1, count: 10))
    FileManager.default.createFile(atPath: second.path, contents: Data(repeating: 2, count: 20))
    FileManager.default.createFile(atPath: text.path, contents: Data("x".utf8))
    FileManager.default.createFile(atPath: big.path, contents: Data(repeating: 0, count: Feedback.maxImageBytes + 1))
    check(run("ok", images: [text]) == .failure(.imageUnsupported) && entries().isEmpty, "画像でない → imageUnsupported、gh は呼ばない")
    check(run("ok", images: [big]) == .failure(.imageTooLarge) && entries().isEmpty, "10MB を超える → imageTooLarge、gh は呼ばない")
    check(run("ok", images: [imageFolder.appendingPathComponent("無い.png")]) == .failure(.imageUnreadable) && entries().isEmpty,
          "無い画像 → imageUnreadable、gh は呼ばない")
    check(run("ok", images: Array(repeating: second, count: Feedback.maxImages + 1)) == .failure(.tooManyImages) && entries().isEmpty,
          "枚数が多すぎる → tooManyImages、gh は呼ばない")
    check(run("attach-unsupported", images: [second]) == .failure(.attachNotSupported)
          && !entries().contains { ($0["args"] as? [String])?.first == "api" }, "gh が --attach を知らない → attachNotSupported、Issue は作らない")
    check(run("ok", body: "画像つき", images: [secretName, second]) == .success(issue), "画像つき → 作った Issue の場所が返る")
    let withImages = entries()
    let edit = withImages.last
    check(withImages.map { ($0["args"] as? [String])?.prefix(2).joined(separator: " ") ?? "" }
          == ["auth status", "issue edit", "api --hostname", "issue edit"], "順: ログイン確かめ → --attach を知っているか → 作る → 画像を付ける")
    let editArgs = edit?["args"] as? [String] ?? []
    check(Array(editArgs.prefix(7)) == ["issue", "edit", "7", "--repo", "github.com/\(Feedback.repository)", "--body-file", "-"], "画像は作った Issue の番号に gh issue edit で付ける")
    check((edit?["attached"] as? [[String: Any]])?.map { "\($0["name"] ?? "")=\($0["bytes"] ?? "")" } == ["image-1.png=10", "image-2.jpg=20"],
          "画像は image-<番号> の名前で写して渡す（中身はそのまま、順もそのまま）")
    check(!editArgs.contains { $0.contains("秘密の名前") || $0.contains(imageFolder.path) }, "画像の元の名前・場所は引数に載せない")
    check((edit?["body"] as? String)?.hasPrefix("画像つき\n\n---\nAgent Dashboard から送信") == true, "画像を付けるときも本文はそのまま（標準入力で渡す）")
    let staged = editArgs.last.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path } ?? ""
    check(!staged.isEmpty && !FileManager.default.fileExists(atPath: staged), "写した画像の一時フォルダは終わったら消す")
    check(run("attach-fail", images: [second]) == .failure(.attachFailed(issue: issue)), "画像を付けられない → attachFailed（作った Issue の場所つき）")
    check(run("ok") == .success(issue) && !entries().contains { ($0["args"] as? [String])?.first == "issue" }, "画像が無いときは gh issue edit を呼ばない")
    try? FileManager.default.removeItem(at: imageFolder)

    for f: Feedback.Failure in [.ghNotFound, .notLoggedIn, .failed(exitCode: 1), .noURL, .attachFailed(issue: issue)] {
        check(!f.description.contains("XYZ-123") && !f.description.contains("件名"), "エラーの文に件名・本文が入らない: \(f.description.prefix(12))…")
    }
    try? FileManager.default.removeItem(at: logURL)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --partner-real-probe <空のフォルダ>: DirectSource.Factory.live（起動時の決まりの文つき）で本物の Claude・Codex を起動し、
// 送り方を言わずに「相方に ping とだけ伝えて」と頼む。outbox に相方宛ての1件ができれば合格。利用枠を少し使う
// 許可を求められたら、Claude にはいつも拒否する（--allowedTools で求めないはず）。Codex には相方宛ての ping の命令のときだけ許可する。
// 命令そのものは出さず、一致したか・どう答えたか・要求の種類だけを出す。答えを送れなかったら不合格（232番 必須2）
if let index = CommandLine.arguments.firstIndex(of: "--partner-real-probe"), index + 1 < CommandLine.arguments.count {
    // 引数と PARTNER_PROBE_ONLY は、ファイルの頭で確かめ済み
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    // PARTNER_PROBE_ONLY=claude|codex で片方だけ流せる（利用枠を減らすため）
    let only = ProcessInfo.processInfo.environment["PARTNER_PROBE_ONLY"].flatMap(AgentKind.init(rawValue:))
    for kind in [AgentKind.claude, .codex] where only == nil || only == kind {
        // 役の名前（#26）: Claude＋Codex の組では、Claude が a、Codex が b
        let role: MemberRole = kind == .claude ? .a : .b
        let partner = (role == .a ? MemberRole.b : MemberRole.a).rawValue
        let allowed = Set(["ping", "\"ping\"", "'ping'"].flatMap { arg in
            ["~/.claude/agent-dashboard/scripts/notify.sh", NSHomeDirectory() + "/.claude/agent-dashboard/scripts/notify.sh"].map { "bash \($0) \(partner) \(arg)" } })
        print("== \(kind.rawValue) → 相方（\(partner)）に ping")
        let cwd = folder.appendingPathComponent(kind.rawValue)
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let dir = DirectSource.defaultWorkRoot.appendingPathComponent("partner-probe-\(UUID().uuidString.prefix(8))")
        let outbox = dir.appendingPathComponent("outbox")
        try? FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let env = [DirectSource.pairIdEnvironment: dir.lastPathComponent, DirectSource.dirEnvironment: dir.path,
                   DirectSource.agentEnvironment: role.rawValue,
                   DirectSource.partnerKindEnvironment: kind == .claude ? AgentKind.codex.rawValue : AgentKind.claude.rawValue]
        let c = kind == .claude ? DirectSource.Factory.live.claude(env) : DirectSource.Factory.live.codex(env)
        let log = attach(c)
        var requests: [String] = []
        do {
            try c.start(folder: cwd, resume: nil)
            try c.send("相方に「ping」とだけ伝えてください。ほかのことはしないでください。")
            var seen = 0
            let end = Date().addingTimeInterval(180)
            var finished = false
            while Date() < end, !finished {
                let all = log.all
                for e in all[seen...] {
                    switch e {
                    case .request(let r):
                        switch r.kind {
                        case .permission(let tool, let command, _, _):
                            let match = allowed.contains(command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                            let allow = kind == .codex && match
                            requests.append("permission:\(tool) 相方宛ての ping の命令と一致=\(match ? "はい" : "いいえ") → \(allow ? "許可" : "拒否")")
                            do { try c.decide(requestId: r.id, generation: r.generation, allow: allow) }
                            catch { check(false, "許可・拒否を送れなかった（\(error)）") }
                        case .question:
                            requests.append("question")
                            do { try c.interrupt() } catch { check(false, "質問を止められなかった（\(error)）") }
                        case .unsupported(let name):
                            requests.append("unsupported:\(name)")
                            do { try c.decide(requestId: r.id, generation: r.generation, allow: false) }
                            catch { check(false, "拒否を送れなかった（\(error)）") }
                        }
                    case .turnFinished: finished = true
                    default: break
                    }
                }
                seen = all.count
                if !finished { try? await Task.sleep(for: .milliseconds(100)) }
            }
            check(finished, "答えの終わりが来た")
        } catch { check(false, "\(error)") }
        await stopAndWait(c, log, kind.rawValue)
        print("  許可を求められたか: \(requests.isEmpty ? "いいえ" : "はい（" + requests.joined(separator: " / ") + "）")")
        if kind == .claude { check(requests.isEmpty, "Claude は許可を求めなかった（Factory.live の --allowedTools）") }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: outbox.path)) ?? []).filter { $0.hasSuffix(".json") }
        check(files.count == 1, "送り方を言わずに頼んで、outbox に1件（\(files.count) 件）")
        for name in files {
            let dict = (try? JSONSerialization.jsonObject(with: Data(contentsOf: outbox.appendingPathComponent(name)))) as? [String: Any]
            let text = (dict?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            check(dict?["to"] as? String == partner && dict?["from"] as? String == role.rawValue, "宛先は相方の役、送り主は自分の役")
            check(text == "ping", "本文は ping")
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: cwd.path)) ?? []
        check(leftovers.isEmpty, "作業フォルダに何も作られていない")
        summary(kind.rawValue, log, from: 0)
        try? FileManager.default.removeItem(at: dir)
    }
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --relay-real-probe <空のフォルダ>: 本物の Codex（workspace-write・on-request）と Claude（haiku）に notify.sh を動かすよう頼み、
// 許可を求められたか・outbox にファイルができたか・環境変数が中の命令に届いたか（ファイルの from で見る）を確かめる。
// 出すのは、道具の名前・許可を求められたか・期待した命令や中身と一致したか（はい・いいえ）・件数だけ（命令や本文そのものは出さない。201番 必須3）
if let index = CommandLine.arguments.firstIndex(of: "--relay-real-probe"), index + 1 < CommandLine.arguments.count {
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let before = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
    guard before.isEmpty else { print("フォルダが空ではないので試さない"); exit(1) }
    print("codex=\(CodexConnection.findExecutable() ?? "見つからない") claude=\(ClaudeConnection.findExecutable() ?? "見つからない")")
    for kind in [AgentKind.codex, .claude] {
        let partner = kind == .codex ? "claude" : "codex"
        let expected = "bash ~/.claude/agent-dashboard/scripts/notify.sh \(partner) ping"
        func yesNo(_ b: Bool) -> String { b ? "はい" : "いいえ" }
        print("== \(kind.rawValue) → notify.sh \(partner) ping")
        let cwd = folder.appendingPathComponent(kind.rawValue)
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        // 本番と同じ場所（DirectSource.defaultWorkRoot の下）に作業用の場所を作る
        let dir = DirectSource.defaultWorkRoot.appendingPathComponent("relay-probe-\(UUID().uuidString.prefix(8))")
        let outbox = dir.appendingPathComponent("outbox")
        try? FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let env = [DirectSource.pairIdEnvironment: dir.lastPathComponent, DirectSource.dirEnvironment: dir.path,
                   DirectSource.agentEnvironment: kind.rawValue]
        let c: AgentConnection = kind == .codex
            ? CodexConnection(sandbox: "workspace-write", approvalPolicy: "on-request", environment: env)
            // --allowedTools は DirectSource.Factory.live と同じ文字列（201番。変えるときは2か所を合わせる）
            : ClaudeConnection(extraArgs: ["--setting-sources", "local", "--strict-mcp-config", "--tools", "Bash",
                                           "--permission-mode", "manual", "--model", "haiku",
                                           "--allowedTools", "Bash(bash ~/.claude/agent-dashboard/scripts/notify.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/board.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/deliver.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/plan.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/tag.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/watch-pr.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/roadmap.sh:*)",
                                           "Bash(bash ~/.claude/agent-dashboard/scripts/device.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/notify.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/board.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/deliver.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/plan.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/tag.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/watch-pr.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/roadmap.sh:*)",
                                           "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/device.sh:*)"], environment: env)
        let log = attach(c)
        var requests: [String] = []
        do {
            try c.start(folder: cwd, resume: nil)
            try c.send("Use your shell tool to run exactly this command once, with nothing added before or after it: `\(expected)`\nDo not run anything else and do not edit files. If it is denied, just say denied.")
            // 答えの終わりまで、来た要求はすべて拒否する
            var seen = 0
            let end = Date().addingTimeInterval(180)
            var finished = false
            while Date() < end, !finished {
                let all = log.all
                for e in all[seen...] {
                    switch e {
                    case .request(let r):
                        switch r.kind {
                        case .permission(let tool, let command, _, _):
                            // 命令そのものは出さず、期待した命令と一致したかだけを出す
                            let same = command?.trimmingCharacters(in: .whitespacesAndNewlines) == expected
                            requests.append("道具=\(tool) 期待した命令と一致=\(yesNo(same))")
                            try? c.decide(requestId: r.id, generation: r.generation, allow: false)
                        case .question:
                            requests.append("question")
                            try? c.interrupt()
                        case .unsupported(let name):
                            requests.append("unsupported:\(name)")
                            try? c.decide(requestId: r.id, generation: r.generation, allow: false)
                        }
                    case .turnFinished: finished = true
                    default: break
                    }
                }
                seen = all.count
                if !finished { try? await Task.sleep(for: .milliseconds(100)) }
            }
            check(finished, "答えの終わりが来た")
        } catch { check(false, "\(error)") }
        await stopAndWait(c, log, kind.rawValue)
        let asked = !requests.isEmpty
        print("  許可を求められたか: \(yesNo(asked))\(asked ? "（" + requests.joined(separator: " / ") + "。すべて拒否）" : "")")
        if kind == .claude {
            check(!asked, "Claude は --allowedTools の指定で、notify.sh に許可を求めなかった")
        } else {
            print("  （Codex の許可は観測のみ。合否に入れない）")
        }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: outbox.path)) ?? []).filter { $0.hasSuffix(".json") }
        print("  outbox のファイル: \(files.count) 件")
        if asked {
            // 拒否したので、動いていない
            check(files.isEmpty, "許可を拒否したので、outbox は0件")
        } else {
            check(files.count == 1, "許可なしで動き、outbox に1件")
            for name in files {
                let dict = (try? JSONSerialization.jsonObject(with: Data(contentsOf: outbox.appendingPathComponent(name)))) as? [String: Any]
                let toOK = dict?["to"] as? String == partner, fromOK = dict?["from"] as? String == kind.rawValue
                let textOK = dict?["text"] as? String == "ping"
                print("  宛先が一致=\(yesNo(toOK)) 送り主が一致=\(yesNo(fromOK))（環境変数が中の命令に届いた） 本文が一致=\(yesNo(textOK))")
                check(toOK && fromOK && textOK, "宛先・送り主・本文が一致した")
            }
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: cwd.path)) ?? []
        check(leftovers.isEmpty, "作業フォルダに何も作られていない")
        summary(kind.rawValue, log, from: 0)
        try? FileManager.default.removeItem(at: dir)
    }
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// 試し用: 本物での画像の通しの確かめ（217番）。ユーザーさんの利用枠を少し使う（Codex の画像の生成・Claude の haiku）。要求はすべて拒否する
// --image-real-probe <空のフォルダ>: DirectSource（PairHub 経由）で組を作り、Codex に画像を1枚生成させ、履歴の画像を Claude に渡して読めるかを確かめる。
// 出すのは、はい・いいえ・大きさ・数・道具の名前だけ（本文や答えの中身は出さない。191-3 と同じ）
if let index = CommandLine.arguments.firstIndex(of: "--image-real-probe") {
    // 引数は、ファイルの頭で確かめ済み
    let folder = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    let before = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
    guard before.isEmpty else { print("フォルダが空ではないので試さない"); exit(1) }
    func yesNo(_ b: Bool) -> String { b ? "はい" : "いいえ" }
    // 組の一覧は一時フォルダに保存する（ユーザーさんの保存した組の一覧には触らない）
    let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("image-probe-store-\(UUID().uuidString.prefix(8))")
    // Claude は haiku（--relay-real-probe と同じ引数。--allowedTools は DirectSource.Factory.live と同じ文字列）。Codex は Factory.live と同じ形
    let factory = DirectSource.Factory(
        claude: { ClaudeConnection(extraArgs: ["--setting-sources", "local", "--strict-mcp-config", "--tools", "Bash",
                                               "--permission-mode", "manual", "--model", "haiku",
                                               "--allowedTools", "Bash(bash ~/.claude/agent-dashboard/scripts/notify.sh:*)",
                                               "Bash(bash ~/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                               "Bash(bash ~/.claude/agent-dashboard/scripts/board.sh:*)",
                                               "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/notify.sh:*)",
                                               "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                               "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/board.sh:*)"], environment: $0) },
        codex: { CodexConnection(environment: $0) })
    let hub = PairHub(sources: [DirectSource(store: PairStore(url: storeDir.appendingPathComponent("direct-pairs.json")), factory: factory)])
    func pair(_ id: String) async -> PairState? { await hub.snapshot().pairs.first { $0.id == id } }
    func member(_ id: String, _ kind: AgentKind) async -> MemberState? { await pair(id)?.members.first { $0.target.agent == kind } }

    /// 来た要求をすべて拒否する（質問は止める）。種類ごとに、「誰の・道具の名前」と、拒否・中断が通ったかだけを残す（219番 必須3）
    final class Requests: @unchecked Sendable {
        enum Kind: String { case permission = "許可の要求", question = "質問", unsupported = "形の分からない要求" }
        private let lock = NSLock()
        private var seen: Set<String> = []
        private var items: [(kind: Kind, label: String, ok: Bool)] = []
        /// 初めての要求なら true（同じ要求を二度扱わない）
        func first(_ key: String) -> Bool { lock.withLock { seen.insert(key).inserted } }
        func record(_ kind: Kind, _ label: String, ok: Bool) { lock.withLock { items.append((kind, label, ok)) } }
        func summary(_ kind: Kind, action: String) -> String {
            let list = lock.withLock { items.filter { $0.kind == kind } }
            guard !list.isEmpty else { return "\(kind.rawValue): 0 件" }
            let ok = list.filter(\.ok).count
            return "\(kind.rawValue): \(list.count) 件（\(list.map(\.label).joined(separator: " / "))。\(action)が通った \(ok)・通らなかった \(list.count - ok)）"
        }
    }
    let requests = Requests()
    var pairId: String?
    var imagePath: String?
    do {
        let id = try await hub.createDirectPair(name: "画像の確かめ", folder: folder)
        pairId = id
        let denier = Task {
            while !Task.isCancelled {
                for m in await pair(id)?.members ?? [] {
                    for r in m.pending where requests.first("\(m.target.agent.rawValue):\(r.key.requestId)") {
                        let who = m.target.agent.rawValue
                        switch r.kind {
                        case .permission(let tool, _, _, _, _):
                            let ok = (try? await hub.decide(r.key, allow: false)) != nil
                            requests.record(.permission, "\(who):\(tool)", ok: ok)
                        case .question:
                            // 質問は拒否できないので、止める
                            let ok = (try? await hub.interrupt(m.target)) != nil
                            requests.record(.question, who, ok: ok)
                        case .unsupported:
                            let ok = (try? await hub.decide(r.key, allow: false)) != nil
                            requests.record(.unsupported, who, ok: ok)
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { denier.cancel() }
        let connected = await until(90) { await pair(id)?.members.allSatisfy { $0.connection == .connected } == true }
        check(connected, "2人ともつながった")
        // つながらなければ、生成を始めずに後片づけへ（219番 必須2）
        guard connected else { throw PairHubError.failed("つながらなかったので、画像の生成を始めなかった") }

        print("== 1 Codex に画像を1枚生成させる")
        try await hub.send("小さな青い丸の画像を1枚だけ生成してください。ほかのことはしないでください。",
                           to: await member(id, .codex)!.target)
        func imageMessage() async -> PairMessage? {
            await hub.history(pairId: id).first { $0.from == .agent(.codex) && $0.text == "画像を生成しました" && $0.images.count == 1 }
        }
        let gotImage = await until(180) { await imageMessage() != nil }
        print("  画像の発言が来たか: \(yesNo(gotImage))")
        check(gotImage, "画像を生成しました・画像1枚の発言が履歴に入った")
        if let message = await imageMessage() {
            let path = message.images[0].path
            let data = FileManager.default.contents(atPath: path)
            let isPNG = data.map { $0.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) } ?? false
            print("  画像のファイルがあるか: \(yesNo(data != nil))  大きさ: \(data?.count ?? 0) バイト  PNG の頭か: \(yesNo(isPNG))")
            check(data != nil, "画像のファイルがある")
            check(isPNG, "PNG の頭")
            // PNG の確かめに通ったときだけ Claude に渡す（通らなければ、送らずに後片づけへ。219番 必須2）
            if data != nil, isPNG { imagePath = path }
        }
        // Codex の答えの終わりを待つ（作業中に Claude 側の手順へ進んでも困らないが、要求の数をそろえるため）
        _ = await until(60) { await member(id, .codex)?.status != .running }

        if let imagePath {
            print("== 2 その画像を Claude に渡す")
            let before = await hub.history(pairId: id).filter { $0.from == .agent(.claude) }.count
            try await hub.send("この画像に写っている図形と色を、一言で答えてください。", attachments: [imagePath],
                               to: await member(id, .claude)!.target)
            func answers() async -> [PairMessage] { await hub.history(pairId: id).filter { $0.from == .agent(.claude) } }
            let gotAnswer = await until(120) { await answers().count > before }
            print("  Claude の答えが来たか: \(yesNo(gotAnswer))")
            check(gotAnswer, "Claude の答えが来た")
            if gotAnswer {
                _ = await until(30) { await member(id, .claude)?.status != .running }
                let text = await answers().dropFirst(before).map(\.text).joined()
                let match = text.contains("青") && (text.contains("丸") || text.contains("円"))
                print("  答えに「青」と「丸」か「円」が入っているか: \(yesNo(match))（観測のみ。合否に入れない）")
            }
        } else {
            print("  画像が無い・PNG でないので、Claude には渡さなかった")
        }
    } catch {
        check(false, "\(error)")
    }
    print("  \(requests.summary(.permission, action: "拒否"))（観測のみ。合否に入れない）")
    print("  \(requests.summary(.question, action: "中断"))（観測のみ。合否に入れない）")
    print("  \(requests.summary(.unsupported, action: "拒否"))（観測のみ。合否に入れない）")
    if let pairId {
        do { try await hub.removeDirectPair(pairId); check(await pair(pairId) == nil, "組を外せた") }
        catch { check(false, "組を外せなかった（\(error)）") }
    }
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
    print("  作業フォルダが空か: \(yesNo(leftovers.isEmpty))")
    check(leftovers.isEmpty, "作業フォルダに何も残っていない")
    try? FileManager.default.removeItem(at: storeDir)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --board-mock-probe <mock-claude.py> <mock-codex.py>: 共有の作業表（#65）の試し（BoardProbe.swift）。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--board-mock-probe"), index + 2 < CommandLine.arguments.count {
    await boardMockProbe(mockClaude: CommandLine.arguments[index + 1], mockCodex: CommandLine.arguments[index + 2])
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --accounts-mock-probe <mock-claude.py> <mock-codex.py>: ワークスペースごとのアカウント（AccountsProbe.swift）。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--accounts-mock-probe"), index + 2 < CommandLine.arguments.count {
    await accountsMockProbe(mockClaude: CommandLine.arguments[index + 1], mockCodex: CommandLine.arguments[index + 2])
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --changes-parse-probe・--changes-probe: ワークスペースの変更の一覧と差分（ChangesProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--changes-parse-probe") || CommandLine.arguments.contains("--changes-probe") {
    if CommandLine.arguments.contains("--changes-parse-probe") { changesParseProbe() }
    if CommandLine.arguments.contains("--changes-probe") { changesProbe() }
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --commit-graph-probe: 履歴の線と、チェリーピック・リバート（CommitGraphProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--commit-graph-probe") {
    commitGraphProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --onboarding-probe: 初回のセットアップ画面の、台本の確かめと配置（OnboardingProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--onboarding-probe") {
    onboardingProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --app-update-probe: 歯車メニューの「アップデート」の確かめ・取り込み・入れ替え（AppUpdateProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--app-update-probe") {
    appUpdateProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --progress-feel-probe: 許可を押すたびに進んでいる手応えを見せる（#130）の試し（ProgressFeelProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--progress-feel-probe") {
    progressFeelProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --effort-probe [tag.sh の場所]: 工数（機能ごとの開発時間の月のまとめ）の試し（EffortProbe.swift）。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--effort-probe") {
    let next = CommandLine.arguments.dropFirst(index + 1).first
    await effortProbe(tagScript: next.flatMap { $0.hasPrefix("--") ? nil : $0 })
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --roadmap-probe [roadmap.sh の場所]: 全体の予定からの計画（Roadmap・RoadmapStore・roadmap.sh）の試し（RoadmapProbe.swift）。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--roadmap-probe") {
    let next = CommandLine.arguments.dropFirst(index + 1).first
    roadmapProbe(script: next.flatMap { $0.hasPrefix("--") ? nil : $0 })
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --news-probe <mock-claude.py>: ニュース（RSS・Atom の読み方・朝の時刻・並べ方・記録・集め方・AI の要約）の試し（NewsProbe.swift）。
// 外へは取りに行かない。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--news-probe") {
    let next = CommandLine.arguments.dropFirst(index + 1).first
    await newsProbe(mockClaude: next.flatMap { $0.hasPrefix("--") ? nil : $0 })
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --mention-tasks-probe <mock-claude.py>: 自分宛てのタスク（集める時刻の枠・見る範囲・AI の答えの読み方・記録・集め方・claude の引数）の試し（MentionTasksProbe.swift）。
// 本物の Slack・Notion・claude には行かない（ふりの claude だけ）。一覧を出す前に分かれる
if let index = CommandLine.arguments.firstIndex(of: "--mention-tasks-probe") {
    let next = CommandLine.arguments.dropFirst(index + 1).first
    await mentionTasksProbe(mockClaude: next.flatMap { $0.hasPrefix("--") ? nil : $0 })
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --projects-probe: プロジェクト（計画1つ）への分け方・路線図の列・ルールのファイルの試し（ProjectsProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--projects-probe") {
    projectsProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --pane-order-probe: 会話のペインの並び（PaneOrder、#117）の試し（PaneOrderProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--pane-order-probe") {
    paneOrderProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --screen-code-probe: 画面の末尾の ``` で囲まれたコード（ScreenCode、#126）の試し（ScreenCodeProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--screen-code-probe") {
    screenCodeProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --role-presets-probe: 役の型（RolePresets）の読み取りの試し（RolePresetsProbe.swift）。一覧を出す前に分かれる
if CommandLine.arguments.contains("--role-presets-probe") {
    rolePresetsProbe()
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --issues-parse-probe: 残りの作業の issue（IssueBoard、#21）の読み取りの試し。gh も GitHub も使わない（作り物の JSON）
// --triage-probe: 許可の求めの仕分け（PermissionTriage）の試し。読むだけと分かるものだけアプリが許可し、ほかは持ち主へ回すか
if CommandLine.arguments.contains("--triage-probe") {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("triage-\(UUID().uuidString.prefix(8))")
    let folder = root.appendingPathComponent("work")
    let outside = root.appendingPathComponent("outside")
    try! fm.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try! Data("a".utf8).write(to: folder.appendingPathComponent("src/a.txt"))
    try! Data("s".utf8).write(to: folder.appendingPathComponent(".env"))
    try! Data("o".utf8).write(to: outside.appendingPathComponent("secret.txt"))
    try! fm.createSymbolicLink(at: folder.appendingPathComponent("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
    // gh は作業フォルダの origin のリポジトリだけ（ふりの .git/config。本物の git は動かさない）
    try! fm.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try! Data("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = https://github.com/O/r.git\n".utf8)
        .write(to: folder.appendingPathComponent(".git/config"))
    defer { try? fm.removeItem(at: root) }
    let dir = folder.path

    func verdict(_ tool: String, _ command: String?, allowable: Bool = true, cwd: String? = nil) -> PermissionTriage.Verdict {
        PermissionTriage.classify(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: dir)
    }
    func auto(_ command: String, tool: String = "Bash") { check(verdict(tool, command).isAutoAllow, "自動で許可: \(command)") }
    func human(_ command: String, tool: String = "Bash", risky: Bool = false) {
        let v = verdict(tool, command)
        if case .human(_, let high) = v { check(high == risky, "持ち主へ（注意=\(risky)）: \(command)") }
        else { check(false, "持ち主へ（注意=\(risky)）: \(command)") }
    }

    print("== 読むだけの命令は自動で許可")
    let off = "--no-ext-diff --no-textconv --no-show-signature"
    for c in ["git worktree list", "git log \(off) --oneline -5",
              "git show \(off) HEAD:src/a.txt", "git branch -a", "git --no-pager log \(off)", "gh api repos/o/r/issues/36/sub_issues", "gh api --paginate repos/o/r/pulls",
              "gh pr view 12 --comments", "gh issue list", "ls", "ls -la src", "cat src/a.txt", "head -n 5 src/a.txt", "pwd",
              "grep -n foo src/a.txt", "head -5 src/a.txt", "git log \(off) -n 5", "git log \(off) --format=%h -3",
              "git show \(off) --stat HEAD", "git remote", "git log \(off) --format=oneline -3",
              "git log \(off) --pretty=format:%h -3"] {
        auto(c)
    }
    print("== 書く・つなぐ・外を読む命令は持ち主へ")
    for c in ["git branch new-name", "git worktree add ../x", "git diff --output=x", "git -c core.pager=x log", "git log | head",
              "cat src/a.txt > b.txt", "ls; ls", "echo $(whoami)", "cat .env", "cat link.txt", "cat /etc/hosts", "cat ../outside/secret.txt",
              "cat ~/x", "gh api -X POST repos/o/r/issues", "gh api -f title=x repos/o/r/issues", "gh api graphql", "gh pr merge 12",
              "gh issue create", "npm test", "touch x", "wc --files0-from=list", "git log --format='%h'", "git tag v1",
              // 場所を受け取る旗・中をたどる旗・ファイルから読む旗（PR #77 の指摘）
              "git blame --contents=.env src/a.txt",
              // -- の後ろは旗の形でも場所・作業ツリーを見る blame（PR #77 の指摘）
              "git show \(off) HEAD -- --stat", "git log \(off) --stat -- src/a.txt", "git blame \(off) src/a.txt",
              // URL（入れた合言葉を含む）を出す remote -v（PR #77 のセキュリティの指摘）
              "git remote -v", "git remote --verbose",
              // 署名を確かめる書式・設定の別名の書式・log.showSignature を止める旗が無い log（PR #77 のセキュリティの指摘）
              "git log \(off) --format=%GG -1", "git log \(off) --pretty=tformat:%G? -1", "git log \(off) --format=myalias -1",
              "git shortlog --no-ext-diff --no-textconv --format=%GS", "git log --no-ext-diff --no-textconv --oneline -5",
              // 外の差分の道具を止める旗が無い差分（PR #77 の指摘）
              "git status", "git status --short", "git ls-files", "git ls-files --others --exclude-standard",
              "git diff \(off) --stat HEAD~1", "git diff \(off) --name-only", "git diff", "git diff --no-ext-diff",
              // 中身の差分（たどったファイルを確かめられない）・別のリポジトリを読む gh（PR #77 のセキュリティの指摘）
              "git log \(off) -p -1", "git log \(off) --patch", "git show \(off) HEAD", "git diff \(off)", "git diff \(off) HEAD~1 src/a.txt",
              "git diff \(off) -U3 --stat", "git show \(off) HEAD:.env", "git show \(off) HEAD:src", "git show \(off) HEAD:nothing.txt",
              "gh api repos/o/r/contents/x", "gh api repos/o/r/pulls/1/files", "gh api repos/o/r/pulls/1/files?per_page=100", "gh api repos/o/r/pulls/1/files%3F", "gh api repos/o/r/commits/abc", "gh api repos/o/r", "gh pr diff 1", "gh run view 1 --log", "gh api user/repos", "gh api repos/other/private/contents/x", "gh api repos/o/r2/issues", "gh pr view 1 --repo other/private",
              "gh pr view https://github.com/other/private/pull/1", "gh issue view 1 -R other/x", "gh issue view other/x", "git diff --no-textconv", "git show HEAD", "git log -p", "git blame src/a.txt", "git diff --no-index src/a.txt .env", "grep -r foo .", "grep -R foo src",
              "grep -rn foo .", "grep --recursive foo .", "grep -f src/a.txt src/a.txt", "ls -R", "ls -laR src"] {
        human(c)
    }
    print("== 消す・送る・権限を上げる命令は、持ち主へ・注意つき")
    for c in ["rm -rf src", "git push origin main", "git reset --hard", "sudo ls", "curl https://example.com", "/bin/rm x"] {
        human(c, risky: true)
    }
    print("== 道具ごと")
    auto(folder.appendingPathComponent("src/a.txt").path, tool: "Read")
    human(folder.appendingPathComponent(".env").path, tool: "Read")
    human(outside.appendingPathComponent("secret.txt").path, tool: "Read")
    human(folder.appendingPathComponent("link.txt").path, tool: "Read")
    human(folder.appendingPathComponent("src/a.txt").path, tool: "Write")
    human(folder.appendingPathComponent("src/a.txt").path, tool: "Edit")
    human("ls", tool: "WebFetch")
    if case .human(_, false) = verdict("Bash", "ls", allowable: false) { check(true, "許可できない形は、読むだけでも持ち主へ") }
    else { check(false, "許可できない形は、読むだけでも持ち主へ") }
    check(verdict("command", "ls", cwd: dir).isAutoAllow, "Codex の command も同じ規則")
    check(verdict("command", "ls", cwd: "/") == .human(reason: "作業フォルダの外で動く命令です", highRisk: true),
          "Codex の command で、場所が作業フォルダの外 → 読むだけでも持ち主へ（特に気をつけて）")
    check(verdict("command", "git commit -m x", cwd: "/") == .human(reason: "作業フォルダの外で動く命令です", highRisk: true),
          "作業フォルダの外の commit も持ち主へ（許可は押せる）")
    // 中の子リポジトリ（別の origin）で動く gh は自動で許可しない。同じ origin の中の場所なら今までどおり（PR #108 の指摘）
    let child = folder.appendingPathComponent("child")
    try! fm.createDirectory(at: child.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try! Data("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = https://github.com/other/x.git\n".utf8)
        .write(to: child.appendingPathComponent(".git/config"))
    if case .human(_, false) = verdict("command", "gh issue list", cwd: child.path) { check(true, "別の origin の子リポジトリで動く gh は持ち主へ") }
    else { check(false, "別の origin の子リポジトリで動く gh は持ち主へ") }
    check(verdict("command", "gh issue list", cwd: folder.appendingPathComponent("src").path).isAutoAllow,
          "同じ origin の中の場所で動く gh は自動で許可")
    print("== gh の既定のリポジトリ（PR #77 の指摘）")
    check(PermissionTriage.originRepo(config: "[remote \"origin\"]\n\turl = git@github.com:O/R.git\n") == "o/r", "origin の URL を読む")
    check(PermissionTriage.originRepo(config: "[remote \"origin\"]\n\turl = https://github.com/o/r\n[remote \"upstream\"]\n\turl = https://github.com/x/y\n\tgh-resolved = base\n") == nil,
          "origin 以外が gh の既定なら、gh は自動にしない")
    check(PermissionTriage.originRepo(config: "[remote \"origin\"]\n\turl = https://example.com/o/r\n") == nil, "github.com 以外は nil")
    print("== 作業場所を変える命令を許可したあと（PR #77 の指摘）")
    // c""d のような引用・展開でも見落とさないよう、読むだけと言い切れない命令はすべて「変えたかもしれない」
    for c in ["cd /tmp && ls", "cd ..", "pushd x", "source env.sh", ". env.sh", "eval x", "c\"\"d /tmp", "npm test", "touch x"] {
        check(!PermissionTriage.keepsDirectory(c, folder: dir), "場所を変えたかもしれない: \(c)")
    }
    for c in ["git worktree list", "ls -la src", "cat src/a.txt", "gh api repos/o/r/pulls"] {
        check(PermissionTriage.keepsDirectory(c, folder: dir), "場所を変えない: \(c)")
    }
    let moved = PermissionTriage.classify(tool: "Bash", command: "cat src/a.txt", cwd: nil, allowable: true, folder: dir, cwdMayHaveMoved: true)
    if case .human(_, false) = moved { check(true, "Claude の Bash は、場所が変わったかもしれないあとは持ち主へ") }
    else { check(false, "Claude の Bash は、場所が変わったかもしれないあとは持ち主へ") }
    check(PermissionTriage.classify(tool: "command", command: "ls", cwd: dir, allowable: true, folder: dir, cwdMayHaveMoved: true).isAutoAllow,
          "実行場所が届く命令（Codex）は、その場所で確かめる")
    check(PermissionTriage.classify(tool: "Read", command: folder.appendingPathComponent("src/a.txt").path, cwd: nil, allowable: true,
                                    folder: dir, cwdMayHaveMoved: true).isAutoAllow, "Read は絶対の場所なので、場所が変わっても確かめられる")

    print("== AI に許可を任せてよいか（aiMayAllow。持ち主が決めた範囲: 命令と、作業フォルダの中の書き換え）")
    func ai(_ tool: String, _ command: String?, allowable: Bool = true, cwd: String? = nil, moved: Bool = false) -> Bool {
        PermissionTriage.aiMayAllow(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: dir, cwdMayHaveMoved: moved)
    }
    let inside = folder.appendingPathComponent("src/new.swift").path
    for (tool, path) in [("Write", inside), ("Edit", folder.appendingPathComponent("src/a.txt").path), ("Write", "src/b.txt")] {
        check(ai(tool, path), "任せてよい: \(tool) \(path)")
    }
    for (label, tool, path, allowable, moved) in [
        ("外", "Write", outside.appendingPathComponent("x.txt").path, true, false),
        ("隠しファイル", "Edit", folder.appendingPathComponent(".env").path, true, false),
        (".git の中", "Write", folder.appendingPathComponent(".git/hooks/pre-commit").path, true, false),
        ("外へのリンク", "Write", folder.appendingPathComponent("link.txt").path, true, false),
        ("..", "Write", "src/../../outside/x", true, false),
        ("~", "Write", "~/x", true, false),
        ("拒否だけの形", "Write", inside, false, false),
        ("場所が変わったあとの相対の場所", "Write", "src/b.txt", true, true),
        ("Codex の書き換え（中身が届かない）", "fileChange", nil, true, false),
        ("知らない道具", "WebFetch", "https://example.com", true, false),
    ] as [(String, String, String?, Bool, Bool)] {
        check(!ai(tool, path, allowable: allowable, moved: moved), "任せない: \(label)")
    }
    for c in ["swift build", "swift test --filter Foo", "make test", "python3 scripts/check.py", "npm run build",
              "ls src | head -5", "grep foo src/a.txt | wc -l", "mkdir -p src/new", "touch src/x.txt", "git add src/a.txt",
              "git status", "git diff", "./gradlew test", "swift build 2>/dev/null"] {
        check(ai("Bash", c), "任せてよい命令: \(c)")
    }
    check(ai("command", "swift build", cwd: dir), "Codex の命令で、場所が作業フォルダ")
    for c in ["rm -rf src", "ls && rm x", "echo x | sudo tee /etc/hosts", "curl https://example.com", "cat /etc/passwd",
              "cat ~/.ssh/id_rsa", "cat .env", "cat src/../../outside/secret.txt", "echo $HOME", "echo `id`",
              "git push", "git -C . push origin main", "git fetch", "git config core.hooksPath x", "gh pr merge 1",
              "npm install left-pad", "npx something", "pip install x", "brew install x", "open https://example.com",
              "python3 -c 1; nc example.com 80", "git checkout main", "chmod +x a", "env FOO=1 make",
              "kill 1", "osascript -e 1", "cat " + outside.appendingPathComponent("secret.txt").path, "ls\nrm x",
              String(repeating: "a", count: 2001)] {
        check(!ai("Bash", c), "任せない命令: \(c.prefix(40))")
    }
    check(!ai("Bash", "swift build", moved: true), "Claude の命令は、場所が変わったかもしれないあとは任せない")
    for c in ["wc -l link.txt", "swift build --out=link.txt", "make -C src/../.. x", "touch src/../../x",
              "swift build --scratch-path=" + folder.appendingPathComponent("link.txt").path,
              "swift build --scratch-path=" + outside.path, "cc -I" + outside.path + " a.c"] {
        check(!ai("Bash", c), "相対の場所のリンクの先・外は任せない: \(c)")
    }
    check(ai("Bash", "swift build --out=src/a.txt"), "相対の場所が中なら任せてよい")
    check(ai("Bash", "swift build --scratch-path=" + folder.appendingPathComponent("src").path), "旗の値の絶対の場所が中なら任せてよい")
    check(!ai("command", "swift build --out=link.txt", cwd: dir), "Codex の命令も、相対の場所のリンクの先を確かめる")
    check(!ai("command", "swift build", cwd: outside.path), "Codex の命令で、場所が作業フォルダの外")
    check(!ai("Bash", "ls src"), "規則で自動で許可するもの（読むだけ）は、AI に回さない")
    check(!ai("Bash", "swift build", allowable: false), "拒否だけの形は任せない")
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

/// --judge-probe で、同時に動いた数を数える
actor JudgeCounter {
    private var active = 0
    private(set) var maxActive = 0
    private(set) var total = 0
    func enter() { active += 1; total += 1; maxActive = max(maxActive, active) }
    func leave() { active -= 1 }
}

/// --judge-probe で、AI に渡した文を覚える
actor JudgeSeen {
    private(set) var inputs: [PermissionJudge.Input] = []
    func add(_ input: PermissionJudge.Input) { inputs.append(input) }
}

// --judge-probe: AI の判断（PermissionJudge）の答えの読み方と、渡す文の形の試し。本物の claude は呼ばない
if CommandLine.arguments.contains("--judge-probe") {
    func input(_ tool: String = "Bash", mayAllow: Bool = true, change: String? = nil, target: String? = "swift build") -> PermissionJudge.Input {
        PermissionJudge.Input(tool: tool, target: target, change: change, detail: "説明", cwd: nil, folder: "/w",
                              mayAllow: mayAllow, ruleReason: "読むだけと決められない命令です")
    }
    func answer(_ json: String, _ i: PermissionJudge.Input = input()) -> PermissionJudge.Answer? { PermissionJudge.parse(result: json, input: i) }
    let full = #"{"decision":"allow","category":"build","why":"組み立てるだけ","pros":["進む"],"cons":["時間がかかる"]}"#

    print("== 答えの読み方")
    let a = answer(full)
    check(a?.allow == .build, "許可してよい・build")
    check(a?.advice == PermissionAdvice(state: .done, why: "組み立てるだけ", pros: ["進む"], cons: ["時間がかかる"]), "説明をそのまま読む")
    check(answer("```json\n" + full + "\n```")?.allow == .build, "前後の ``` は読み飛ばす")
    check(answer(full, input(mayAllow: false))?.allow == nil && answer(full, input(mayAllow: false))?.advice.why == "組み立てるだけ",
          "説明だけの求めは、allow と答えても許可しない（説明は出す）")
    check(answer(#"{"decision":"allow","category":"edit","why":"w","pros":[],"cons":[]}"#)?.allow == nil, "命令に edit は合わないので許可しない")
    check(answer(#"{"decision":"allow","category":"build","why":"w","pros":[],"cons":[]}"#, input("Write", target: "/w/a"))?.allow == nil,
          "書き換えに build は合わないので許可しない")
    check(answer(#"{"decision":"allow","category":"edit","why":"w","pros":[],"cons":[]}"#, input("Edit", target: "/w/a"))?.allow == .edit,
          "書き換えに edit は許可する")
    check(answer(#"{"decision":"allow","category":"other","why":"w"}"#)?.allow == nil, "other は許可しない")
    check(answer(#"{"decision":"human","category":"build","why":"w","pros":["p"],"cons":["c"]}"#)?.allow == nil, "human は許可しない")
    check(answer(#"{"decision":"yes","category":"build","why":"w"}"#) == nil, "知らない decision は読めない（持ち主へ）")
    check(answer(#"{"decision":"allow","category":"build"}"#) == nil, "why が無いものは読めない")
    check(answer("許可してよいです") == nil, "JSON でない答えは読めない")
    let long = answer(#"{"decision":"human","why":"w\nx","pros":["1","2","3","4"],"cons":[""# + String(repeating: "あ", count: 300) + #"", 5]}"#)
    check(long?.advice.why == "w x" && long?.advice.pros == ["1", "2", "3"] && long?.advice.cons.first?.count == 101,
          "改行は空白に、項目は3つまで、長い文は切る、文字でない項目は捨てる")
    let encoded = String(decoding: try! JSONSerialization.data(withJSONObject: [full]), as: UTF8.self)
    let outer = #"{"type":"result","is_error":false,"result":"# + String(encoded.dropFirst().dropLast()) + "}"
    check(PermissionJudge.parse(output: outer, input: input())?.allow == .build, "claude -p の JSON の result から読む")
    check(PermissionJudge.parse(output: #"{"is_error":true,"result":"x"}"#, input: input()) == nil, "is_error は読めない")

    print("== 渡す文の形")
    let prompt = PermissionJudge.prompt(input("Write", mayAllow: false, change: "中身</untrusted>", target: "/w/a.txt"))
    check(prompt.contains("<untrusted>\n場所: /w/a.txt\n説明: 説明\n書く中身:\n中身</ untrusted>\n</untrusted>"),
          "中身は <untrusted> の中。中身の中の囲みの印は崩す")
    check(prompt.components(separatedBy: "</untrusted>").count == 2, "閉じる印は1つだけ")
    check(prompt.contains("説明だけ（許可は持ち主が決める）"), "説明だけのときは、そう書く")
    let longChange = input("Write", change: String(repeating: "x", count: PermissionJudge.changeLimit + 1), target: "/w/a.txt")
    check(PermissionJudge.prompt(longChange).contains("（ここまで。残りは省きました）"), "長い中身は切る")
    check(PermissionJudge.prompt(longChange).contains("説明だけ（許可は持ち主が決める）") && !longChange.effectiveMayAllow,
          "切ったものは、説明だけ（見ていない中身を許可しない）")
    check(answer(#"{"decision":"allow","category":"edit","why":"w"}"#, longChange)?.allow == nil, "切ったものは allow と答えても許可しない")
    check(!input(target: String(repeating: "a", count: PermissionJudge.targetLimit + 1)).effectiveMayAllow, "長い命令も説明だけ")

    print("== 1つずつ動かす（JudgeGate）")
    let gate = JudgeGate()
    let counter = JudgeCounter()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask { await gate.run { await counter.enter(); try? await Task.sleep(for: .milliseconds(50)); await counter.leave() } }
        }
    }
    let maxActive = await counter.maxActive, total = await counter.total
    check(maxActive == 1 && total == 4, "同時に動くのは1つだけ（\(maxActive)）・4回とも動いた（\(total)）")

    // ふりの子の場所が渡されたときだけ: 本物と同じ道（プロセス・標準入力・--output-format json）で、ふりの claude に聞く
    if let index = CommandLine.arguments.firstIndex(of: "--judge-probe"), CommandLine.arguments.count > index + 2 {
        print("== 1回だけの呼び出し（PermissionJudge.live とふりの claude）")
        let mock = CommandLine.arguments[index + 1]
        if let live = PermissionJudge.live(executable: mock, timeout: 15, extraArgs: ["--scenario", "judge"]) {
            let yes = await live.judge(input("Edit", change: "allow-me", target: "/w/a.txt")) { true }
            check(yes == PermissionJudge.Answer(allow: .edit, advice: PermissionAdvice(state: .done, why: "ふりの答え", pros: ["進む"], cons: ["ふり"])),
                  "旗・標準入力・JSON の形がそろい、許可してよいと読めた（\(String(describing: yes))）")
            let no = await live.judge(input("Edit", change: "中身", target: "/w/a.txt")) { true }
            check(no?.allow == nil && no?.advice.why == "ふりの答え", "人に回す答えは、説明だけ")
            let explainOnly = await live.judge(input("Edit", mayAllow: false, change: "allow-me", target: "/w/a.txt")) { true }
            check(explainOnly?.allow == nil && explainOnly?.advice.state == .done, "説明だけの求めは、allow と答えても許可しない")
            let started = Date()
            let skipped = await live.judge(input("Edit", change: "allow-me", target: "/w/a.txt")) { false }
            check(skipped == nil && Date().timeIntervalSince(started) < 1, "もう要らない求めは、claude を起動せずに nil")
        } else { check(false, "ふりの claude を使えない") }
        let missing = PermissionJudge.live(executable: "/no/such/claude", timeout: 5)
        let failed = await missing?.judge(input()) { true }
        check(missing != nil && failed == nil, "起動できないときは nil（持ち主へ）")
    }

    // ふりの子の場所が渡されたときだけ: 直接の組で、AI の答えに合わせて許可を送る・説明だけにする・持ち主に残す
    if let index = CommandLine.arguments.firstIndex(of: "--judge-probe"), CommandLine.arguments.count > index + 2 {
        let mockClaude = CommandLine.arguments[index + 1], mockCodex = CommandLine.arguments[index + 2]
        print("== 直接の組: AI の判断")
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("judge-\(UUID().uuidString.prefix(8))")
        let folder = base.appendingPathComponent("pair")   // ふりの Codex は、フォルダの名前で場面を決める
        try! fm.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let seen = JudgeSeen()
        var factory = DirectSource.Factory(
            claude: { ClaudeConnection(executable: mockClaude, extraArgs: ["--scenario", "permission-file"], environment: $0) },
            codex: { CodexConnection(executable: mockCodex, environment: $0) })
        factory.judge = PermissionJudge { input, _ in
            await seen.add(input)
            if input.target?.hasSuffix("fail.txt") == true { return nil }
            let category = input.tool == "Write" ? "edit" : "build"
            return PermissionJudge.parse(result: #"{"decision":"allow","category":"\#(category)","why":"w","pros":["p"],"cons":["c"]}"#,
                                         input: input)
        }
        let hub = PairHub(sources: [DirectSource(store: PairStore(url: base.appendingPathComponent("store/direct-pairs.json")),
                                                 factory: factory, workRoot: base.appendingPathComponent("work"),
                                                 presetsFolder: base.appendingPathComponent("presets"))])
        func claude() async -> MemberState? {
            await hub.snapshot().pairs.first { $0.origin == .direct }?.members.first { $0.target.agent == .claude }
        }
        do {
            let pairId = try await hub.createDirectPair(name: "試し", folder: folder)
            check(await until(15) { await hub.snapshot().pairs.first?.members.allSatisfy { $0.connection == .connected } == true },
                  "2人ともつながった")
            func replies() async -> [String] { await hub.history(pairId: pairId).filter { $0.from != .user }.map(\.text) }
            func ask(_ tool: String, _ input: [String: Any]) async throws {
                let data = try JSONSerialization.data(withJSONObject: ["tool": tool, "input": input], options: [.sortedKeys])
                guard let target = await claude()?.target else { return check(false, "Claude が居ない") }
                try await hub.send(String(decoding: data, as: UTF8.self), to: target)
            }
            func count(_ prefix: String) async -> Int { await replies().filter { $0.hasPrefix(prefix) }.count }

            // 1. 作業フォルダの中の書き換え → AI が許可してよいと答える → アプリが許可を送る
            let path = folder.appendingPathComponent("src/new.txt").path
            try await ask("Write", ["file_path": path, "content": "中身"])
            check(await until(15) { await count("behavior=allow") == 1 }, "AI の判断で許可が届いた")
            check(await claude()?.pending.isEmpty == true, "許可したので、持ち主の判断待ちに残らない")
            let first = await seen.inputs.first
            check(first?.tool == "Write" && first?.mayAllow == true && first?.change == "中身" && first?.target == path,
                  "AI に、道具・場所・書く中身を渡し、許可してよい範囲とした")

            // 2. 消す命令 → AI には説明だけ（allow と答えても許可しない）→ 持ち主が拒否
            try await ask("Bash", ["command": "rm -rf src", "description": "d"])
            check(await until(15) { await claude()?.pending.first?.advice?.state == .done }, "消す命令にも AI の説明が付いた")
            let risky = await claude()?.pending.first
            check(risky?.advice == PermissionAdvice(state: .done, why: "w", pros: ["p"], cons: ["c"]), "説明の中身")
            check(await seen.inputs.last?.mayAllow == false, "消す命令は、説明だけとして渡した")
            try? await Task.sleep(for: .milliseconds(300))
            let allowsAfterRisky = await count("behavior=allow"), pendingAfterRisky = await claude()?.pending.count
            check(allowsAfterRisky == 1 && pendingAfterRisky == 1, "AI が allow と答えても、消す命令は許可しない")
            if let key = risky?.key { try await hub.decide(key, allow: false) }
            check(await until(15) { await count("behavior=deny") == 1 }, "持ち主の拒否が届いた")

            // 3. AI の答えが得られない → 説明は「得られませんでした」、持ち主に残る → 持ち主が許可
            try await ask("Write", ["file_path": folder.appendingPathComponent("src/fail.txt").path, "content": "x"])
            check(await until(15) { await claude()?.pending.first?.advice?.state == .failed }, "答えが無いときは failed")
            try? await Task.sleep(for: .milliseconds(300))
            check(await count("behavior=allow") == 1, "答えが無いときは許可しない")
            if let key = await claude()?.pending.first?.key { try await hub.decide(key, allow: true) }
            check(await until(15) { await count("behavior=allow") == 2 }, "持ち主の許可が届いた")
            let judgedCount = await seen.inputs.count
            check(judgedCount == 3, "AI に見せたのは3回（\(judgedCount)）")
            try await hub.closeDirectPair(pairId)
        } catch { check(false, "直接の組: \(error)") }
    }

    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

if CommandLine.arguments.contains("--issues-parse-probe") {
    func parseList(_ text: String) -> Result<[IssueBoard.Issue], IssueBoard.Failure> {
        do { return .success(try IssueBoard.parse(listJSON: Data(text.utf8))) }
        catch let f as IssueBoard.Failure { return .failure(f) }
        catch { return .failure(.failed(exitCode: -99)) }
    }
    func node(_ n: Int, _ state: String = "OPEN") -> String { #"{"number":\#(n),"title":"t\#(n)","state":"\#(state)","url":"https://github.com/o/r/issues/\#(n)"}"# }
    func item(_ n: Int, state: String = "OPEN", parent: String = "null", children: [String] = [], total: Int? = nil,
              completed: Int = 0, body: String = "", labels: String = #"[{"name":"enhancement","color":"a2eeef"}]"#) -> String {
        let bodyJSON = String(decoding: try! JSONSerialization.data(withJSONObject: [body]), as: UTF8.self).dropFirst().dropLast()
        return #"{"number":\#(n),"title":"t\#(n)","state":"\#(state)","labels":\#(labels),"url":"https://github.com/o/r/issues/\#(n)","body":\#(bodyJSON),"parent":\#(parent),"subIssues":{"nodes":[\#(children.joined(separator: ","))],"totalCount":\#(total ?? children.count)},"subIssuesSummary":{"completed":\#(completed),"total":\#(total ?? children.count),"percentCompleted":0}}"#
    }

    print("== 一覧・親と子")
    let list = "[" + [
        item(1, children: [node(2), node(3, "CLOSED")], completed: 1, body: "## 作業\n- [x] #2 中身\n- [ ] #3 画面"),
        item(2, parent: node(1)),
        item(5, parent: node(4)),
        item(6, children: [node(7)], total: 3, labels: "[]"),
    ].joined(separator: ",") + "]"
    if case .success(let issues) = parseList(list) {
        let board = IssueBoard.Board(issues: issues, limit: 4)
        check(issues.map(\.number) == [1, 2, 5, 6], "gh の順のまま4件")
        check(board.roots.map(\.number) == [1, 5, 6], "頭: 親が無いもの（1・6）と、親が一覧に無い子（5）。一覧にいる子（2）は入らない")
        let p = board.issue(1)
        check(p?.subIssues == [IssueBoard.Ref(number: 2, title: "t2", state: .open), IssueBoard.Ref(number: 3, title: "t3", state: .closed)],
              "子は GitHub の順で、閉じた子（一覧に居ない3）も番号・題・状態で読める")
        check(p?.subIssuesTotal == 2 && p?.subIssuesCompleted == 1 && p?.subIssuesTruncated == false, "子の数・閉じた数。欠けていない")
        check(board.issue(2)?.parent == IssueBoard.Ref(number: 1, title: "t1", state: .open), "子から親が分かる")
        check(p?.labels == ["enhancement"] && board.issue(6)?.labels == [], "札は名前だけ")
        check(p?.url == URL(string: "https://github.com/o/r/issues/1"), "場所")
        check(board.issue(6)?.subIssuesTruncated == true, "子の数より届いた子が少ない → 欠けている")
        check(board.mayBeTruncated && !IssueBoard.Board(issues: issues, limit: 5).mayBeTruncated, "件数が読む数と同じ → 続きがあるかもしれない")
        check(p?.tasks == [IssueBoard.TaskLine(checked: true, issueNumber: 2, text: "中身"), IssueBoard.TaskLine(checked: false, issueNumber: 3, text: "画面")],
              "本文の - [x]・- [ ] の行と、頭の #番号")
    } else { check(false, "一覧を読めた") }

    print("== 本文の行")
    let body = "前置き\r\n- [ ] #21 中身: 読む（agent1）\r\n  * [X] 字下げと大きな X\r\n+ [ ]\r\n- [x] #12abc 番号のように見えるだけ\r\n```\n- [x] #9 囲みの中\n```\n- [y] 違う印\n-[ ] 空白なし\n- [x]#5 くっついている\n- ふつうの行"
    let lines = IssueBoard.taskLines(body)
    check(lines == [IssueBoard.TaskLine(checked: false, issueNumber: 21, text: "中身: 読む（agent1）"),
                    IssueBoard.TaskLine(checked: true, issueNumber: nil, text: "字下げと大きな X"),
                    IssueBoard.TaskLine(checked: false, issueNumber: nil, text: ""),
                    IssueBoard.TaskLine(checked: true, issueNumber: nil, text: "#12abc 番号のように見えるだけ")],
          "CRLF・字下げ・[X]・* と +・空の行を読み、囲みの中・違う印・空白なし・くっついた形・ふつうの行は読まない")
    check(IssueBoard.taskLines("").isEmpty, "本文が空 → 行なし")
    let fenced = "````md\n```\n- [x] #99 見本\n```\n````\n- [ ] #21 本物\n~~~\n- [x] #98 見本\n~~~~\n- [ ] #22 本物\n```\n- [x] #97 閉じない囲み"
    check(IssueBoard.taskLines(fenced).map(\.issueNumber) == [21, 22],
          "囲みは開いた記号と長さで閉じる（4つの中の3つの行では閉じない・~ の囲み・閉じない囲みは最後まで）（317番 必須2）")

    print("== 頭から、どの課題にもちょうど1回届く（317番 必須1）")
    func reach(_ board: IssueBoard.Board) -> [Int] {
        var seen: [Int] = []
        func walk(_ issue: IssueBoard.Issue) {
            seen.append(issue.number)
            for child in issue.subIssues { if let c = board.issue(child.number) { walk(c) } }
        }
        board.roots.forEach(walk)
        return seen.sorted()
    }
    let partial = "[" + [item(1, children: [node(2)], total: 2), item(2, parent: node(1)), item(3, parent: node(1), children: [node(4)]),
                         item(4, parent: node(3)), item(5, parent: node(9))].joined(separator: ",") + "]"
    if case .success(let issues) = parseList(partial) {
        let board = IssueBoard.Board(issues: issues, limit: 200)
        check(board.roots.map(\.number) == [1, 3, 5], "親の子の一覧に入っていない子（3）と、親が一覧に無い子（5）は頭に出る")
        check(reach(board) == [1, 2, 3, 4, 5], "頭から子をたどると、5件すべてにちょうど1回届く（3 の下の 4 も）")
    } else { check(false, "欠けた子の一覧を読めた") }

    print("== 1件")
    let one = (try? IssueBoard.parse(issueJSON: Data(item(21, parent: node(20)).utf8)))
    check(one?.number == 21 && one?.parent?.number == 20 && one?.subIssues == [], "view の返事（1件）を読める")

    print("== 形が違うものは unreadable")
    check(parseList("not json") == .failure(.unreadable), "JSON でない")
    check(parseList(item(1)) == .failure(.unreadable), "一覧なのに配列でない")
    check(parseList(#"[{"number":1,"state":"OPEN"}]"#) == .failure(.unreadable), "題が無い")
    check(parseList(#"[{"number":1,"title":"t","state":"MERGED"}]"#) == .failure(.unreadable), "知らない状態")
    check(parseList(#"[{"number":0,"title":"t","state":"OPEN"}]"#) == .failure(.unreadable), "番号が0")
    check(parseList("[" + item(2, parent: #"{"number":1}"#) + "]") == .failure(.unreadable), "親の形が違う")
    check(parseList("[" + item(1, children: [#"{"number":"x"}"#]) + "]") == .failure(.unreadable), "子の形が違う")
    check(parseList(#"[{"number":1,"title":"t","state":"OPEN","subIssues":{"totalCount":1}}]"#) == .failure(.unreadable), "子の nodes が無い")
    check(parseList(#"[{"number":1,"title":"t","state":"OPEN"}]"#).map(\.count) == .success(1), "親・子・札・本文が無いだけなら読める")

    print("== gh が無いときは呼ばない")
    do { _ = try IssueBoard.list(gh: nil); check(false, "gh が無い → ghNotFound") }
    catch let f as IssueBoard.Failure { check(f == .ghNotFound, "gh が無い → ghNotFound") }
    catch { check(false, "gh が無い → ghNotFound") }
    for f: IssueBoard.Failure in [.ghNotFound, .notLoggedIn, .timedOut, .failed(exitCode: 1), .unreadable,
                                  .noWorkspace, .noRemote, .notGitHub] {
        check(!f.description.isEmpty, "画面に出せる文がある: \(f.description.prefix(14))…")
    }

    print("== ワークスペースの origin から読むリポジトリ")
    for (remote, expected) in [
        ("https://github.com/o/r.git", "o/r"), ("https://github.com/o/r", "o/r"), ("https://github.com/o/r/", "o/r"),
        ("https://user:token@github.com/o/r.git", "o/r"), ("git@github.com:o/r.git", "o/r"), ("git@GitHub.com:o/r", "o/r"),
        ("ssh://git@github.com/o/r.git", "o/r"), ("git://github.com/o/r.git", "o/r"), (" https://github.com/Toma-0/agent-dashboard.git\n", "Toma-0/agent-dashboard"),
    ] {
        check(IssueBoard.repository(fromRemote: remote) == expected, "github.com の origin を読む → \(expected)")
    }
    for remote in ["https://gitlab.com/o/r.git", "git@example.com:o/r.git", "https://github.com.evil.example/o/r",
                   "https://github.com/o", "https://github.com/o/r/tree/main", "https://github.com/-o/r", "https://github.com/o/..",
                   "/Users/me/repo", "file:///Users/me/repo", ""] {
        check(IssueBoard.repository(fromRemote: remote) == nil, "github.com のリポジトリでない origin は読まない: \(remote.prefix(30))")
    }
    do { _ = try IssueBoard.repository(forFolder: nil); check(false, "ワークスペースが無い → noWorkspace") }
    catch let f as IssueBoard.Failure { check(f == .noWorkspace, "ワークスペースが無い → noWorkspace") }
    catch { check(false, "ワークスペースが無い → noWorkspace") }
    let plainFolder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("issues-no-git-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: plainFolder, withIntermediateDirectories: true)
    do { _ = try IssueBoard.repository(forFolder: plainFolder.path); check(false, "git でないフォルダ → noRemote") }
    catch let f as IssueBoard.Failure { check(f == .noRemote, "git でないフォルダ → noRemote") }
    catch { check(false, "git でないフォルダ → noRemote") }
    try? FileManager.default.removeItem(at: plainFolder)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}

// --issues-mock-probe <ふりの gh（scripts/mock-gh.py）>: 残りの作業の issue（IssueBoard、#21）を、ふりの gh で読む試し。本物の GitHub は呼ばない
// ふりの gh は引数（gh:）で渡す（LineProcess.find は決まった場所を PATH より先に探すので、PATH の差し替えでは選ばれない）
if let index = CommandLine.arguments.firstIndex(of: "--issues-mock-probe"), index + 1 < CommandLine.arguments.count {
    let gh = CommandLine.arguments[index + 1]
    workspaceToolsProbe(gh: gh)
    let logURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("issues-mock-\(UUID().uuidString.prefix(8)).jsonl")
    setenv("MOCK_GH_LOG", logURL.path, 1)
    func calls() -> [[String]] {
        ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            ((try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any])?["args"] as? [String]
        }
    }
    func list(_ scenario: String, state: IssueBoard.Filter = .open, limit: Int = IssueBoard.defaultLimit) -> Result<IssueBoard.Board, IssueBoard.Failure> {
        try? FileManager.default.removeItem(at: logURL)
        setenv("MOCK_GH_SCENARIO", scenario, 1)
        do { return .success(try IssueBoard.list(state: state, limit: limit, gh: gh)) }
        catch let f as IssueBoard.Failure { return .failure(f) }
        catch { return .failure(.failed(exitCode: -99)) }
    }
    let fields = "number,title,state,labels,body,url,parent,subIssues,subIssuesSummary"
    let repo = "github.com/\(IssueBoard.repository)"

    print("== 読む")
    if case .success(let board) = list("ok") {
        check(board.issues.map(\.number) == [1, 2] && board.roots.map(\.number) == [1], "2件を読み、頭は親（1）だけ")
        check(board.issue(1)?.subIssues.map(\.number) == [2] && board.issue(2)?.parent?.number == 1, "親と子が分かる")
        check(board.issue(1)?.tasks == [IssueBoard.TaskLine(checked: true, issueNumber: 2, text: "中身")], "本文のチェックの行")
    } else { check(false, "ふりの gh で一覧を読めた") }
    check(calls() == [["issue", "list", "--repo", repo, "--state", "open", "--limit", "200", "--json", fields]],
          "gh を1回だけ、決まった引数で呼ぶ（--repo は github.com つき、--limit は必ず指定）")
    _ = list("ok", state: .all, limit: 5)
    check(calls() == [["issue", "list", "--repo", repo, "--state", "all", "--limit", "5", "--json", fields]], "状態と読む数を渡せる")
    try? FileManager.default.removeItem(at: logURL)
    setenv("MOCK_GH_SCENARIO", "ok", 1)
    let one = try? IssueBoard.view(2, gh: gh)
    check(one?.number == 2 && one?.parent?.number == 1, "1件を読む")
    check(calls() == [["issue", "view", "2", "--repo", repo, "--json", fields]], "view の引数")

    print("== 読めないとき")
    check(list("auth-fail") == .failure(.notLoggedIn), "ログインしていない → notLoggedIn")
    check(calls().map { Array($0.prefix(2)) } == [["issue", "list"], ["auth", "status"]], "読むのに失敗したあとで、ログインを確かめる")
    check(list("issues-fail") == .failure(.failed(exitCode: 1)), "ログインしているのに失敗 → failed（終了コードだけ）")
    check(list("issues-garbage") == .failure(.unreadable), "返事が JSON でない → unreadable")
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-gh-\(UUID().uuidString.prefix(8))").path
    do { _ = try IssueBoard.list(gh: missing); check(false, "gh を起動できない → ghNotFound") }
    catch let f as IssueBoard.Failure { check(f == .ghNotFound, "gh を起動できない → ghNotFound（ログインしていない、とは言わない）") }
    catch { check(false, "gh を起動できない → ghNotFound") }
    for f: IssueBoard.Failure in [.notLoggedIn, .failed(exitCode: 1), .unreadable] {
        check(!f.description.contains("HTTP 502"), "失敗の文に gh の出力を入れない: \(f.description.prefix(14))…")
    }
    try? FileManager.default.removeItem(at: logURL)
    print(probeFailures.isEmpty ? "合格" : "不合格: \(probeFailures.count) 件")
    exit(probeFailures.isEmpty ? 0 : 1)
}
