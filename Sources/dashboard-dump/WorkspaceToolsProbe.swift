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
}
