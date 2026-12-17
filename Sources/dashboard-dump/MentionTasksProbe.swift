import Foundation
import DashboardCore

// 試し用: 自分宛てのタスク（集める時刻の枠・見る範囲・AI の答えの読み方・記録・集め方・claude に渡す引数）。
// 本物の Slack・Notion・claude には行かない（AI は決まった答えを返すふりに替える）。
// AI を呼ぶ所は、ふりの claude（scripts/mock-claude.py の mentions）でも確かめる。
// --mention-tasks-probe <mock-claude.py>
// 合否の表示と終わりは main.swift で行う
func mentionTasksProbe(mockClaude: String?) async {
    let fm = FileManager.default
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    print("== 集める時刻の枠")
    check(MentionSchedule.hours == [10, 13, 15, 17], "時刻は 10・13・15・17 時")
    check(!MentionSchedule.isDue(now: at(17, 9, 59), lastTried: nil, calendar: calendar), "10時の前は集めない")
    check(MentionSchedule.isDue(now: at(17, 10), lastTried: nil, calendar: calendar), "10時を過ぎて、まだなら集める")
    check(!MentionSchedule.isDue(now: at(17, 12, 59), lastTried: at(17, 10, 5), calendar: calendar), "10時の分を集めたら、13時までは集めない")
    check(MentionSchedule.isDue(now: at(17, 13), lastTried: at(17, 10, 5), calendar: calendar), "13時を過ぎたら、また集める")
    check(MentionSchedule.isDue(now: at(17, 18), lastTried: at(17, 10, 5), calendar: calendar), "寝ていて枠をまたいでも、あとで1回集める")
    check(!MentionSchedule.isDue(now: at(17, 18, 10), lastTried: at(17, 18), calendar: calendar), "またいだ分は、1回集めたらもう集めない")
    check(!MentionSchedule.isDue(now: at(18, 9), lastTried: at(17, 17, 1), calendar: calendar), "次の日の10時の前は集めない")
    check(MentionSchedule.latestSlot(now: at(17, 15, 30), calendar: calendar) == at(17, 15), "今より前で一番新しい枠")

    print("== 見る範囲")
    check(MentionSchedule.since(lastCollected: nil, now: at(17, 10)) == at(10, 10), "はじめは7日前から")
    check(MentionSchedule.since(lastCollected: at(17, 10, 2), now: at(17, 13)) == at(17, 10, 2), "前に読めた時刻から")
    check(MentionSchedule.since(lastCollected: nil, firstSince: at(10, 10), now: at(17, 13)) == at(10, 10),
          "まだ読み終えていなければ、はじめに見ようとした始まりから")
    check(MentionSchedule.since(lastCollected: at(17, 10), firstSince: at(10, 10), now: at(17, 13)) == at(17, 10),
          "読み終えたあとは、読めた時刻から")

    print("== AI の答えを読む")
    let result = """
    ```json
    {"tasks": [
      {"source": "slack", "title": "  レビュー\\nお願い  ", "detail": "Aさんから PR のレビューを頼まれた", "link": "https://example.slack.com/archives/C1/p1", "key": "1.000100", "from": "Aさん", "at": "2026-12-17T01:02:03Z"},
      {"source": "notion", "title": "仕様の確認", "detail": "", "link": "https://www.notion.so/page-1", "from": "", "at": "2026-12-17T01:02:03.500Z"},
      {"source": "notion", "title": "http は捨てる", "link": "http://example.com/x"},
      {"source": "notion", "title": "javascript は捨てる", "link": "javascript:alert(1)"},
      {"source": "mail", "title": "知らない出どころは捨てる", "link": "https://example.com/y"},
      {"source": "slack", "title": "", "link": "https://example.com/z"}
    ], "read": {"slack": true, "notion": false}}
    ```
    """
    let answer = MentionReader.parse(result: result)
    check(answer?.found.map(\.title) == ["レビュー お願い", "仕様の確認"], "https のリンク・題・知っている出どころのあるものだけ。改行・空白は1つに")
    check(answer?.found.first?.at == Date(timeIntervalSince1970: 1_797_469_323), "時刻（ISO 8601）")
    check(answer?.found.last?.at == Date(timeIntervalSince1970: 1_797_469_323.5), "時刻（小数の秒つき）")
    check(answer?.found.first?.from == "Aさん" && answer?.found.last?.from == "", "名前（無ければ空）")
    check(answer?.found.first?.key == "1.000100" && answer?.found.last?.key == "", "メンションごとの ID（無ければ空）")
    let many = (0..<120).map { #"{"source": "slack", "title": "t\#($0)", "link": "https://e.com/\#($0)"}"# }.joined(separator: ",")
    check(MentionReader.parse(result: #"{"tasks": [\#(many)], "read": {"slack": true, "notion": true}}"#)?.found.count == 120,
          "数では切らない（切ると、読み終えた範囲の分を落とす）")
    check(answer?.failed == [.notion], "read が false の出どころは、読めなかった")
    check(MentionReader.parse(result: #"{"tasks": []}"#)?.failed == [.slack, .notion], "read が無ければ、どちらも読めなかった")
    check(MentionReader.parse(result: "読めませんでした") == nil, "JSON が無ければ nil")
    let long = MentionReader.parse(result: #"{"tasks": [{"source": "slack", "title": "\#(String(repeating: "あ", count: 100))", "link": "https://e.com/a"}], "read": {"slack": true, "notion": true}}"#)
    check(long?.found.first?.title == String(repeating: "あ", count: MentionReader.titleLimit) + "…", "長い題は切って … を付ける")
    let outer = try? JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": result])
    check(MentionReader.parse(output: outer.map { String(decoding: $0, as: UTF8.self) } ?? "")?.found.count == 2,
          "--output-format json の result から読む")
    let errorOuter = try? JSONSerialization.data(withJSONObject: ["type": "result", "is_error": true, "result": result])
    check(MentionReader.parse(output: errorOuter.map { String(decoding: $0, as: UTF8.self) } ?? "") == nil, "is_error なら nil")

    print("== claude に渡す引数")
    let args = MentionReader.arguments(model: "sonnet", maxTurns: 40)
    func value(_ flag: String) -> String? { args.firstIndex(of: flag).map { args[$0 + 1] } }
    check(!args.contains("--strict-mcp-config"), "--strict-mcp-config は付けない（claude.ai コネクタを読むため）")
    check(value("--tools") == "" && value("--permission-mode") == "default", "組み込みの道具は使わせない。許可の形はいつも聞く形")
    let allowed = value("--allowedTools")?.split(separator: ",").map(String.init) ?? []
    let denied = value("--disallowedTools")?.split(separator: ",").map(String.init) ?? []
    check(allowed == MentionReader.readTools && denied == MentionReader.writeTools, "許す道具・許さない道具を並べる")
    check(Set(allowed).isDisjoint(with: denied), "許す道具と許さない道具が重ならない")
    check(allowed.allSatisfy { $0.hasPrefix(MentionReader.slackPrefix) || $0.hasPrefix(MentionReader.notionPrefix) },
          "許すのは Slack・Notion の道具だけ")
    check(!allowed.contains { $0.contains("send") || $0.contains("create") || $0.contains("update") || $0.contains("delete") },
          "許す道具に、送る・作る・変える・消すものが無い")
    check(denied.contains(MentionReader.slackPrefix + "slack_send_message") && denied.contains(MentionReader.notionPrefix + "notion-create-comment"),
          "Slack に送る・Notion に書く道具は許さない")
    check(args.contains("--no-session-persistence") && value("--max-turns") == "40" && value("--output-format") == "json",
          "会話を残さない・回数の上限・json で受け取る")
    let prompt = MentionReader.prompt(since: at(17, 10), now: at(17, 13))
    check(prompt.hasPrefix("見る範囲: ") && prompt.contains(" から ") && prompt.hasSuffix(" まで"), "範囲だけを渡す")

    print("== 記録と集め方")
    let dir = fm.temporaryDirectory.appendingPathComponent("mention-tasks-probe-" + UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let store = MentionTaskStore(url: dir.appendingPathComponent("mention-tasks.json"))
    final class Calls: @unchecked Sendable {
        var ranges: [(Date, Date)] = []
        var answers: [MentionReader.Answer?] = []
    }
    let calls = Calls()
    let reader = MentionReader { since, now in
        calls.ranges.append((since, now))
        return calls.answers.isEmpty ? nil : calls.answers.removeFirst()
    }
    func found(_ title: String, _ source: MentionSource = .slack, link: String? = nil, hour: Int = 9) -> MentionReader.Found {
        MentionReader.Found(source: source, title: title, detail: "", link: link ?? "https://example.com/\(title)", from: "",
                            at: at(17, hour))
    }
    let collector = MentionCollector(store: store, reader: reader)
    do {
        check(try store.load() == MentionTaskStore.Contents(), "ファイルが無ければ空")

        // 1回目: どちらも読めた。同じリンクが2つ来ても1つ
        calls.answers = [MentionReader.Answer(found: [found("a"), found("b", .notion, hour: 11), found("a")], failed: [])]
        var report = try await collector.collect(now: at(17, 10))
        var contents = try store.load()
        check(report?.added == 2 && report?.failed == [], "新しい候補を2つ足した")
        check(calls.ranges.last.map { $0.0 == at(10, 10) && $0.1 == at(17, 10) } == true, "はじめは7日前から今まで")
        check(contents.tasks.map(\.id) == ["slack|https://example.com/a|https://example.com/a", "notion|https://example.com/b|https://example.com/b"]
                && contents.tasks.allSatisfy { $0.state == .candidate }, "どれもまず候補")
        check(contents.lastCollected == at(17, 10) && contents.lastTried == at(17, 10) && contents.candidateCount == 2,
              "読めた時刻・試した時刻・候補の数")
        check(MentionSchedule.ordered(contents.tasks).map(\.title) == ["b", "a"], "メンションされた時刻が新しい順")

        // OK・いらない
        try store.setState("slack|https://example.com/a|https://example.com/a", .accepted, at: at(17, 10, 5))
        try store.setState("notion|https://example.com/b|https://example.com/b", .dismissed, at: at(17, 10, 5))
        contents = try store.load()
        check(contents.openCount == 1 && contents.candidateCount == 0, "OK したものだけタスクになる")
        var notFound = false
        do { try store.setState("nope", .done) } catch { notFound = error as? MentionTaskStore.Failure == .notFound }
        check(notFound, "無い ID は notFound")

        // 2回目: Notion を読めなかった。いらないにした b はもう出さない。範囲の始まりは進めない
        calls.answers = [MentionReader.Answer(found: [found("b", .notion), found("c")], failed: [.notion])]
        report = try await collector.collect(now: at(17, 13))
        contents = try store.load()
        check(report?.added == 1 && report?.failed == [.notion], "いらないにしたものは、もう候補にしない")
        check(calls.ranges.last.map { $0.0 == at(17, 10) && $0.1 == at(17, 13) } == true, "前に読めた時刻から今まで")
        check(contents.lastCollected == at(17, 10) && contents.lastTried == at(17, 13) && contents.failedSources == [.notion],
              "読めなかった出どころがあれば、範囲の始まりは進めない")

        // 3回目: AI を呼べない。何も足さず、範囲の始まりは進めない
        calls.answers = [nil]
        let failedRun = try await collector.collect(now: at(17, 15))
        contents = try store.load()
        check(failedRun == nil && contents.tasks.count == 3, "読めなければ nil で、何も足さない")
        check(contents.lastCollected == at(17, 10) && contents.lastTried == at(17, 15) && contents.failedSources == MentionSource.allCases,
              "読めなければ、試した時刻だけ進める")
        check(!MentionSchedule.isDue(now: at(17, 16), lastTried: contents.lastTried, calendar: calendar), "読めなくても、同じ枠では呼び直さない")

        // 4回目: どちらも読めた。範囲は前に読めた時刻（10時）から。c は二度足さない
        calls.answers = [MentionReader.Answer(found: [found("c"), found("d")], failed: [])]
        report = try await collector.collect(now: at(17, 17))
        contents = try store.load()
        check(calls.ranges.last.map { $0.0 == at(17, 10) } == true, "読み直しは、前に読めた時刻から")
        check(report?.added == 1 && contents.lastCollected == at(17, 17) && contents.failedSources.isEmpty, "どちらも読めたら進める")

        // 済み・いらないで古いものは外すが、ID は覚えておく
        try store.setState("slack|https://example.com/a|https://example.com/a", .done, at: at(17, 18))
        try store.merge([], failed: [], since: at(17, 18), at: at(17, 18).addingTimeInterval(40 * 86_400))
        contents = try store.load()
        check(contents.tasks.map(\.title) == ["c", "d"], "30日より前に済み・いらないにしたものは外す（候補・タスクは残す）")
        check(contents.seen == ["slack|https://example.com/a|https://example.com/a", "notion|https://example.com/b|https://example.com/b", "slack|https://example.com/c|https://example.com/c",
                                "slack|https://example.com/d|https://example.com/d"], "外したものも ID を覚えておく")

        try "broken".write(to: store.url, atomically: true, encoding: .utf8)
        var unreadable = false
        do { _ = try store.load() } catch { unreadable = error as? MentionTaskStore.Failure == .unreadable }
        check(unreadable, "形が違うファイルは読めないと返す")
        var unwritten = false
        do { try store.setState("slack|https://example.com/c|https://example.com/c", .done) } catch { unwritten = error as? MentionTaskStore.Failure == .unreadable }
        check(unwritten && (try? String(contentsOf: store.url, encoding: .utf8)) == "broken", "読めないファイルは書き換えない")
    } catch {
        check(false, "記録の試しが途中で失敗した: \(error)")
    }

    print("== はじめの範囲を覚える")
    do {
        let firstStore = MentionTaskStore(url: dir.appendingPathComponent("first.json"))
        let firstCalls = Calls()
        let firstReader = MentionReader { since, now in
            firstCalls.ranges.append((since, now))
            return firstCalls.answers.isEmpty ? nil : firstCalls.answers.removeFirst()
        }
        let first = MentionCollector(store: firstStore, reader: firstReader)
        firstCalls.answers = [nil, MentionReader.Answer(found: [], failed: [.notion]), MentionReader.Answer(found: [], failed: [])]
        _ = try await first.collect(now: at(17, 10))
        _ = try await first.collect(now: at(17, 13))
        _ = try await first.collect(now: at(17, 15))
        check(firstCalls.ranges.map { $0.0 } == [at(10, 10), at(10, 10), at(10, 10)],
              "はじめの読み直しは、読めなくても一部だけ読めても、最初の7日前から")
        let firstContents = try firstStore.load()
        check(firstContents.firstSince == at(10, 10) && firstContents.lastCollected == at(17, 15), "はじめの始まりと、読み終えた時刻")
    } catch {
        check(false, "はじめの範囲の試しが途中で失敗した: \(error)")
    }

    print("== ふりの claude で集める")
    guard let mockClaude else {
        check(false, "ふりの claude（scripts/mock-claude.py）の場所が渡されていない")
        return
    }
    guard let live = MentionReader.live(executable: mockClaude, timeout: 30, extraArgs: ["--scenario", "mentions"]) else {
        check(false, "ふりの claude で読み手を作れない")
        return
    }
    do {
        let liveStore = MentionTaskStore(url: dir.appendingPathComponent("live.json"))
        let liveCollector = MentionCollector(store: liveStore, reader: live)
        setenv("MOCK_MENTIONS", "notion-fail", 1)
        var report = try await liveCollector.collect(now: at(17, 10))
        var contents = try liveStore.load()
        check(report?.added == 3 && report?.failed == [.notion], "Slack 1件と、同じページの別々のメンション2件を足す")
        let titles = contents.tasks.map(\.title)
        check(titles.count == 3 && titles.contains("確認1") && titles.contains("確認2") && titles.filter { $0.hasPrefix("返事 ") }.count == 1,
              "題を読む")
        check(Set(contents.tasks.map(\.id)) == ["slack|1.000100|https://example.slack.com/archives/C1/p1",
                                                 "notion|block-1|https://www.notion.so/page", "notion|comment-2|https://www.notion.so/page"],
              "ID はメンションごとの ID とリンクから")
        check(contents.lastCollected == nil && contents.firstSince == at(10, 10), "Notion を読めなければ範囲を進めない")

        setenv("MOCK_MENTIONS", "", 1)
        report = try await liveCollector.collect(now: at(17, 13))
        contents = try liveStore.load()
        check(report?.added == 0 && report?.failed == [] && contents.lastCollected == at(17, 13), "同じメンションは二度足さず、読み終えたら進める")

        setenv("MOCK_MENTIONS", "broken", 1)
        report = try await liveCollector.collect(now: at(17, 15))
        contents = try liveStore.load()
        check(report == nil && contents.lastCollected == at(17, 13) && contents.lastTried == at(17, 15), "答えに JSON が無ければ読めなかった扱い")
        unsetenv("MOCK_MENTIONS")

        let strict = MentionReader.live(executable: mockClaude, timeout: 30, extraArgs: ["--scenario", "mentions", "--strict-mcp-config"])
        let strictAnswer = await strict?.read(at(17, 10), at(17, 13))
        check(strict != nil && strictAnswer == nil, "ふりは --strict-mcp-config が付いていれば is_error を返す（旗を確かめている）")
    } catch {
        check(false, "ふりの claude の試しが途中で失敗した: \(error)")
    }

    let noReader = MentionCollector(store: MentionTaskStore(url: dir.appendingPathComponent("none.json")), reader: nil)
    do {
        let missing = try await noReader.collect(now: at(17, 10))
        check(missing == nil, "claude が無ければ nil")
    } catch {
        check(false, "claude が無いときに投げた: \(error)")
    }
}
