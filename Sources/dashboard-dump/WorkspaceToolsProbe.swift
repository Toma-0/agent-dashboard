import Foundation
import DashboardCore

func workspaceToolsProbe(gh: String) {
    let android = VirtualDevices.androidList(names: "Test_1\nTest_2\nbad;name",
                                             devices: "real\tdevice\nemulator-5554\tdevice\nemulator-5556\toffline") {
        $0 == "emulator-5554" ? ("Test_1", true) : nil
    }
    check(android.map(\.name) == ["Test_1", "emulator-5556", "Test_2"], "実機を除き接続中と停止中の AVD を重複なく表示")
    check(android.map(\.ready) == [true, false, false] && android.map(\.stopped) == [false, false, true], "端末の接続状態を区別")
    check(android.first?.skill.contains("adb -s emulator-5554 emu avd name") == true, "Android は選択した端末を再確認")
    let uuid = UUID().uuidString
    let json = """
    {"devices":{"runtime.iOS-18-1":[{"name":"Phone","state":"Booted","isAvailable":true,"udid":"\(uuid)"},
    {"name":"Old","state":"Shutdown","isAvailable":false,"udid":"\(UUID().uuidString)"}],"runtime.tvOS-17":[]}}
    """
    do {
        let phones = try VirtualDevices.iosList(Data(json.utf8))
        check(phones.map(\.name) == ["Phone · iOS 18.1"] && phones.first?.ready == true, "利用可能な iOS のみ")
        check(phones.first?.skill.contains("simctl io \(uuid) screenshot -") == true, "iOS の画面は選択した端末に限定")
        check((try? VirtualDevices.skillURL("direct:../../")) == nil, "組の ID 以外は使えない")
        for kind in [AgentKind.claude, .codex] {
            check(DirectSource.launchInstructions(environment: [:], kind: kind).contains("$AGENT_DASHBOARD_DIR/device/SKILL.md"),
                  "\(kind) に選択端末の操作手順を案内")
        }
        let entries = try PullWatch.read(repo: "test/app", number: 7, gh: gh)
        check(entries.isOpen, "開いている PR を識別")
        let closed = try PullWatch.read(repo: "test/app", number: 8, gh: gh)
        check(!closed.isOpen, "終了した PR を識別")
        check(entries.entries == ["行#3": "today", "行#4": "today", "審査#3": "today", "会話#3": "today"], "指摘の種類と全ページを区別し自分の投稿を省く")
        var watch = PullWatch(pairID: uuid, repo: "test/app", number: 7, baseline: entries)
        let other = PullWatch(pairID: "other", repo: "test/app", number: 8, baseline: closed)
        let same = PullWatch(pairID: uuid, repo: "test/app", number: 8, baseline: closed)
        check(PullWatch.openPairIDs([other, watch, same]) == [uuid], "複数のうち1件が開いている組だけ除外")
        check(PullWatch.openPairIDs([other, same]).isEmpty, "最後の監視解除で対象外の組はなくなる")
        let old = try JSONEncoder().encode(watch)
        var record = try JSONSerialization.jsonObject(with: old) as! [String: Any]
        record.removeValue(forKey: "isOpen")
        let legacy = try JSONDecoder().decode(PullWatch.self, from: JSONSerialization.data(withJSONObject: record))
        check(legacy.isOpen == nil && legacy.id == watch.id, "旧版の監視登録も読み込む")
        watch.update(entries)
        check(watch.takeMessage() == nil, "登録前の指摘は渡さない")
        var more = entries.entries
        more["行#3"] = "later"
        more["会話#8"] = "later"
        watch.update((more, true))
        watch.update((more, true))
        check(watch.pending == ["会話#8", "行#3"], "変更と新着だけを重複なく蓄積")
        let message = watch.takeMessage() ?? ""
        check(message.contains("会話#8, 行#3") && !message.contains("external-text"), "指摘の番号だけを通知")
        watch = try JSONDecoder().decode(PullWatch.self, from: JSONEncoder().encode(watch))
        check(watch.isOpen == true, "開いている状態を保存")
        watch.update((more, false))
        check(watch.isOpen == false, "終了を反映")
        watch.update((more, true))
        check(watch.isOpen == true, "再オープンを反映")
        check(watch.uncertain && watch.takeMessage() == nil && watch.pending.isEmpty, "送達不明の通知を再送しない")
    } catch { check(false, "端末・PR監視の確認に失敗") }
    pullWatchRequestProbe(script: URL(fileURLWithPath: gh).deletingLastPathComponent().appendingPathComponent("agent-scripts/watch-pr.sh").path)
}

/// AI が watch-pr.sh で頼む PR の監視（渡し先の決め方・頼みの形・決まりの文）
func pullWatchRequestProbe(script: String) {
    print("== PR の監視の頼み（watch-pr.sh）")
    check(PullWatchRequest.parse(Data(#"{"from":"a","number":171}"#.utf8)).map { "\($0.from)#\($0.number)" } == "a#171", "頼みの形を読む")
    for bad in [#"{"from":"a","number":0}"#, #"{"from":"a","number":"171"}"#, #"{"from":"a","number":true}"#,
                #"{"from":"a","number":1.5}"#, #"{"from":"","number":171}"#, #"{"number":171}"#, "not json"] {
        check(PullWatchRequest.parse(Data(bad.utf8)) == nil, "形が違う頼みは読まない: \(bad)")
    }
    let candidates: [(id: String, repo: String?)] = [("fix-1", "o/app"), ("fix-2", "o/other"), ("fix-3", nil), ("fix-4", "O/App")]
    check(PullWatchRequest.targets(repo: "o/app", candidates: candidates) == ["fix-1", "fix-4"], "同じリポジトリの修正ワークスペースだけ（大文字小文字は同じ扱い）")
    check(PullWatchRequest.targets(repo: "o/none", candidates: candidates).isEmpty, "同じリポジトリが無ければ候補なし")
    for kind in [AgentKind.claude, .codex] {
        check(DirectSource.launchInstructions(environment: [:], kind: kind).contains("bash ~/.claude/agent-dashboard/scripts/watch-pr.sh <PR番号>"),
              "\(kind) に watch-pr.sh の使い方を案内")
    }
    check(Onboarding.scriptNames.contains("watch-pr.sh"), "watch-pr.sh を台本として置く")

    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("watch-pr-probe-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: dir) }
    func run(_ args: [String], env: [String: String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script] + args
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "AGENT_DASHBOARD_DIR")
        environment.merge(env) { $1 }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
    let inside = ["AGENT_DASHBOARD_DIR": dir.path, "AGENT_DASHBOARD_AGENT": "b"]
    check(run(["171"], env: [:]) != 0, "ワークスペースの外では動かない")
    check(run(["abc"], env: inside) != 0 && run(["0"], env: inside) != 0, "数字でない番号は置かない")
    check(run(["#171"], env: inside) == 0, "#171 の形でも置く")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("watch-requests"), includingPropertiesForKeys: nil)) ?? []
    check(files.count == 1 && files.allSatisfy { $0.pathExtension == "json" }, "1件1ファイルで置く（\(files.count) 件）")
    let parsed = files.first.flatMap { FileManager.default.contents(atPath: $0.path) }.flatMap(PullWatchRequest.parse)
    check(parsed?.from == "b" && parsed?.number == 171, "置いた頼みをアプリが読める（送り主は役の名前）")
}
