import Foundation
import DashboardCore

// 試し用: 許可を押すたびに進んでいる手応えを見せる（#130）の、画面を持たないところ。本物の Claude・Codex は動かさない。
// --progress-feel-probe
// 合否の表示と終わりは main.swift で行う
func progressFeelProbe() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    // 2023-11-14 22:13:20 UTC = 2023-11-15 07:13:20 JST
    let morning = Date(timeIntervalSince1970: 1_700_000_000)
    let night = morning.addingTimeInterval(16 * 3600)       // 2023-11-15 23:13:20 JST（同じ日）
    let nextDay = morning.addingTimeInterval(17 * 3600)     // 2023-11-16 00:13:20 JST（次の日）

    print("== 今日押した数（#131）")
    check(DecisionTally.dayKey(morning, calendar: calendar) == "2023-11-15", "日の鍵は Mac の暦の yyyy-MM-dd")
    let empty = DecisionTally(day: "", count: 0)
    let one = empty.adding(at: morning, calendar: calendar)
    check(one == DecisionTally(day: "2023-11-15", count: 1), "はじめの1回は 1")
    let two = one.adding(at: night, calendar: calendar)
    check(two == DecisionTally(day: "2023-11-15", count: 2), "同じ日の2回目は 2")
    check(two.count(on: night, calendar: calendar) == 2, "同じ日に読むと 2")
    check(two.count(on: nextDay, calendar: calendar) == 0, "次の日に読むと 0（前の日の数を残さない）")
    let fresh = two.adding(at: nextDay, calendar: calendar)
    check(fresh == DecisionTally(day: "2023-11-16", count: 1), "日が変わると 1 から数え直す")
    let data = try? JSONEncoder().encode(two)
    check(data.flatMap { try? JSONDecoder().decode(DecisionTally.self, from: $0) } == two, "保存して読み戻せる")
    check((try? JSONDecoder().decode(DecisionTally.self, from: Data(#"{"day":"2023-11-15","count":4}"#.utf8)))
          == DecisionTally(day: "2023-11-15", count: 4, steps: 0), "進んだ数の無い形も読める（0）")
    let stepped = two.addingSteps(3, at: night, calendar: calendar)
    check(stepped == DecisionTally(day: "2023-11-15", count: 2, steps: 3), "進んだ段階を足す（判断の数は変えない）")
    check(stepped.addingSteps(-2, at: night, calendar: calendar) == stepped, "減った分は足さない")
    check(stepped.adding(at: night, calendar: calendar) == DecisionTally(day: "2023-11-15", count: 3, steps: 3), "判断を足しても進んだ数は残る")
    check(stepped.addingSteps(1, at: nextDay, calendar: calendar) == DecisionTally(day: "2023-11-16", count: 0, steps: 1),
          "日が変わったら進んだ数も 0 から")
    check(stepped.steps(on: nextDay, calendar: calendar) == 0, "次の日に読むと進んだ数は 0")
    check(DecisionTally.advanced(from: TaskProgress(done: 2, total: 5), to: TaskProgress(done: 4, total: 5)) == 2, "2/5 → 4/5 は 2 進んだ")
    check(DecisionTally.advanced(from: TaskProgress(done: 4, total: 5), to: TaskProgress(done: 1, total: 3)) == 0, "減ったら 0")
    check(DecisionTally.advanced(from: nil, to: TaskProgress(done: 1, total: 3)) == 1, "はじめて書かれたら、その済んだ数")
    check(DecisionTally.advanced(from: TaskProgress(done: 1, total: 3), to: nil) == 0, "消えたら 0")

    print("== ワークスペース全体の進み具合（#133）")
    check(PairState.combinedProgress([]) == nil, "だれも書いていなければ出さない")
    let p37 = TaskProgress(done: 3, total: 7)!, p25 = TaskProgress(done: 2, total: 5)!
    check(PairState.combinedProgress([p37]) == TaskProgress(done: 3, total: 7), "1人なら、その人の数")
    check(PairState.combinedProgress([p37, p25]) == TaskProgress(done: 5, total: 12), "2人なら足す（5/12）")
    let finished = TaskProgress(done: 4, total: 4)!
    check(PairState.combinedProgress([finished, finished]) == TaskProgress(done: 8, total: 8), "全員終われば 8/8")

    print("== 事前承認の範囲（#130）: 注意と作業フォルダの外は持ち主へ")
    let fm = FileManager.default
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("preapproval-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: root) }
    try? fm.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    let folder = root.path
    func preapprove(_ tool: String, _ command: String?, cwd: String? = nil, allowable: Bool = true, moved: Bool = false) -> Bool {
        PermissionTriage.mayPreapprove(tool: tool, command: command, cwd: cwd, allowable: allowable, folder: folder,
                                          cwdMayHaveMoved: moved)
    }
    check(preapprove("Bash", "swift build", cwd: folder), "中で動く swift build は許可")
    check(preapprove("Bash", "npm install", cwd: folder), "npm install も許可（注意の言葉ではない）")
    check(preapprove("Bash", "make test > out.txt", cwd: folder), "書き出しの記号があっても、中なら許可")
    check(preapprove("Write", folder + "/src/a.swift"), "中のファイルの書き換えは許可")
    check(preapprove("Edit", "src/a.swift"), "中の相対の場所も許可")
    check(preapprove("fileChange", "追加: \(folder)/src/b.swift\n更新: \(folder)/src/a.swift → \(folder)/src/c.swift"),
          "Codex のファイル変更も、どの場所も中なら許可")
    check(!preapprove("Bash", "swift build", cwd: folder, allowable: false), "許可できない形は許可しない")
    check(!preapprove("Bash", "rm -rf src", cwd: folder), "注意（rm）は持ち主へ")
    check(!preapprove("Bash", "swift build && rm -rf src", cwd: folder), "つないだ後ろの注意（rm）も持ち主へ")
    check(!preapprove("Bash", "git push", cwd: folder), "注意（git push）は持ち主へ")
    check(!preapprove("Bash", "git status && git commit -m x", cwd: folder), "つないだ後ろの git commit も持ち主へ")
    check(!preapprove("Bash", "swift build", cwd: "/tmp"), "外で動く命令は持ち主へ")
    check(!preapprove("Bash", "cat /etc/hosts", cwd: folder), "外の場所を指す命令は持ち主へ")
    check(!preapprove("Bash", "cat ../x", cwd: folder), "上にさかのぼる命令は持ち主へ")
    check(!preapprove("Bash", "cat $HOME/x", cwd: folder), "展開（$）は持ち主へ")
    check(!preapprove("Bash", "ls ~", cwd: folder), "家（~）は持ち主へ")
    check(!preapprove("Bash", "swift build", moved: true), "場所が変わったかもしれないあとの、場所の届かない命令は持ち主へ")
    check(!preapprove("Write", "/tmp/a.txt"), "外のファイルの書き換えは持ち主へ")
    check(!preapprove("Read", "/etc/hosts"), "外のファイルの読み取りは持ち主へ")
    check(!preapprove("Write", folder + "/.env"), "隠しファイルは持ち主へ")
    check(!preapprove("fileChange", "追加: \(folder)/src/b.swift\n追加: /tmp/x"), "Codex のファイル変更で1つでも外なら持ち主へ")
    check(!preapprove("mcp__notion__fetch", "{}"), "MCP などほかの道具は持ち主へ")
    check(!preapprove("Bash", "gh pr create --fill", cwd: folder), "gh の書き込み（pr create）は持ち主へ")
    check(!preapprove("Bash", "swift build && gh pr merge 1", cwd: folder), "つないだ後ろの gh pr merge も持ち主へ")
    check(!preapprove("Bash", "security find-generic-password -w", cwd: folder), "鍵束を読む security は持ち主へ")
    check(!preapprove("Bash", "osascript -e x", cwd: folder), "osascript は持ち主へ")
    check(!preapprove("Bash", "swift build | nc example.com 80", cwd: folder), "nc（送る）は持ち主へ")
    check(!preapprove("Bash", "git -c core.pager=less log", cwd: folder), "git -c は持ち主へ")
    check(preapprove("Bash", "git log --oneline", cwd: folder), "git -c の無い git log は今までどおり許可")

    print("== 予定の命令をまとめて承認（#132）")
    let planDict: [String: Any] = ["a": ["swift build", "swift test", "swift build", "", 3, "rm -rf src"], "b": "swift build"]
    check(DirectSource.planCommands(planDict, role: .a) == ["swift build", "swift test", "rm -rf src"],
          "予定は書いた順。空・文字でない・重なりは読まない")
    check(DirectSource.planCommands(planDict, role: .b).isEmpty, "並びでない予定は読まない")
    check(DirectSource.planCommands(nil, role: .a).isEmpty, "ファイルが無ければ予定なし")
    check(DirectSource.planRevision(["a_revision": "r1", "b_revision": ""], role: .a) == "r1", "予定の印は役ごと")
    check(DirectSource.planRevision(["a_revision": "r1", "b_revision": ""], role: .b) == nil, "空の印は無いのと同じ（承認しない）")
    check(DirectSource.planRevision(["a": ["x"]], role: .a) == nil, "印が無ければ nil（承認しない）")
    check(PermissionTriage.planMayApprove("swift build", folder: folder), "中で動く命令は先に承認できる")
    check(!PermissionTriage.planMayApprove("rm -rf src", folder: folder), "注意（rm）はその時に聞く")
    check(!PermissionTriage.planMayApprove("cat /etc/hosts", folder: folder), "外の場所はその時に聞く")
    check(!PermissionTriage.planMayApprove("swift build\u{202E}", folder: folder), "見えない書式の文字があれば承認させない")
    check(!PermissionTriage.planMayApprove("swift build\nrm x", folder: folder), "改行があれば承認させない")
    check(!PermissionTriage.planMayApprove(String(repeating: "a", count: 2001), folder: folder), "長すぎる命令は承認させない")
    check(DirectSource.planInstructions(environment: [:]).contains("plan.sh <役の名前> \"<命令1>\""), "役が分からなければ <役の名前> で書く")

    print("== このワークスペースでは許可の種類（#130）: 同じ種類の命令。注意と外は覚えない")
    func rule(_ tool: String, _ command: String?, cwd: String? = nil) -> String? {
        PermissionTriage.workspaceRuleKey(tool: tool, command: command, cwd: cwd ?? folder, allowable: true, folder: folder)
    }
    check(rule("Bash", "swift build") == "命令: swift build", "swift build の種類")
    check(rule("Bash", "swift build -c release") == rule("Bash", "swift build"), "引数がちがっても同じ種類")
    check(rule("Bash", "swift test") == "命令: swift test", "swift test は別の種類")
    check(rule("Bash", "ls -la src") == "命令: ls", "旗が続くときは頭だけ")
    check(rule("Bash", "make test > out.txt") == nil, "書き出し・つなぐ記号があれば覚えない")
    check(rule("Bash", "rm -rf src") == nil, "注意（rm）は覚えない")
    check(rule("Bash", "cat /etc/hosts") == nil, "外の場所は覚えない")
    check(rule("Bash", "swift build", cwd: "/tmp") == nil, "外で動く命令は覚えない")
    check(rule("Write", folder + "/src/a.swift") == "ファイルの書き換え（Write）", "中のファイルの書き換えは道具ごと")
    check(rule("Write", "/tmp/a.txt") == nil, "外のファイルは覚えない")
    check(rule("mcp__notion__fetch", "{}") == nil, "MCP などは覚えない")
    check(PermissionTriage.workspaceRuleKey(tool: "Bash", command: "swift build", cwd: folder, allowable: false, folder: folder) == nil,
          "許可できない形は覚えない")
}
