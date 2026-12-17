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
    deviceRequestProbe(script: URL(fileURLWithPath: gh).deletingLastPathComponent().appendingPathComponent("agent-scripts/device.sh").path)
}

/// AI が device.sh で頼む仮想端末（空きの選び方・新しく作るときの選び方・頼みの形・決まりの文）
func deviceRequestProbe(script: String) {
    print("== 仮想端末の頼み（device.sh）")
    let all = VirtualDevices.androidList(names: "A\nB\nC", devices: "emulator-5554\tdevice\nemulator-5556\tdevice\nemulator-5558\toffline") {
        ["emulator-5554": ("A", true), "emulator-5556": ("B", true)][$0]
    }
    guard all.count == 4 else { check(false, "端末の一覧を作れない（\(all.count) 件）"); return }
    let (a, b, c) = (all[0], all[1], all[3])
    check(VirtualDevices.plan(all, current: b.skill, used: [a.skill]) == .keep(b), "この組が選択中の端末はそのまま使う")
    check(VirtualDevices.plan(all, current: nil, used: [a.skill]) == .use(b), "ほかの組が選択中の端末は飛ばして、空いている接続中の端末を使う")
    check(VirtualDevices.plan(all, current: nil, used: [a.skill, b.skill]) == .start(c), "接続中が全部使われていれば、停止中のものを起動する（起動途中のものは使わない）")
    check(VirtualDevices.plan([a, b], current: nil, used: [a.skill, b.skill]) == .create, "空きも停止中も無ければ新しく作る")
    let stoppedPhone = #"{"devices":{"runtime.iOS-18-1":[{"name":"P","state":"Shutdown","isAvailable":true,"udid":"\#(UUID().uuidString)"}]}}"#
    guard let phone = (try? VirtualDevices.iosList(Data(stoppedPhone.utf8)))?.first else { check(false, "停止した Simulator を読めない"); return }
    check(VirtualDevices.plan([phone], current: nil, used: [phone.skill]) == .create, "ほかの組が選択中の停止した Simulator は起動しない")
    check(VirtualDevices.plan([a], current: phone.skill, used: []) == .use(a), "別の種類を選択中なら、頼まれた種類に替える")

    check(VirtualDevices.androidImage(["android-34/google_apis/arm64-v8a", "android-35/default/arm64-v8a", "android-35/google_apis/arm64-v8a",
                                       "android-36/google_apis/x86_64", "android-Baklava/google_apis/arm64-v8a", "bad"], arm: true)
          == "system-images;android-35;google_apis;arm64-v8a", "Android は ABI が合う、いちばん新しい API の google_apis を選ぶ")
    check(VirtualDevices.androidImage(["android-34/google_apis/arm64-v8a"], arm: false) == nil, "ABI が合うイメージが無ければ作らない")
    let runtimes = """
    {"devicetypes":[],"runtimes":[
    {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-17-5","version":"17.5","isAvailable":true,
     "supportedDeviceTypes":[{"identifier":"t.iPhone-15","productFamily":"iPhone"}]},
    {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-1","version":"18.1","isAvailable":true,
     "supportedDeviceTypes":[{"identifier":"t.iPhone-16","productFamily":"iPhone"},{"identifier":"t.iPad","productFamily":"iPad"}]},
    {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-10","version":"18.10","isAvailable":false,
     "supportedDeviceTypes":[{"identifier":"t.iPhone-17","productFamily":"iPhone"}]},
    {"identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-11-1","version":"11.1","isAvailable":true,"supportedDeviceTypes":[]}]}
    """
    let target = VirtualDevices.iosCreateTarget(Data(runtimes.utf8))
    check(target?.deviceType == "t.iPhone-16" && target?.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-18-1",
          "iOS は使える中でいちばん新しい iOS と、その iPhone を選ぶ")
    check(VirtualDevices.newName(android: true, existing: ["AgentDashboard_1", "A"]) == "AgentDashboard_2", "Android の新しい名前は重ならない番号")
    check(VirtualDevices.newName(android: false, existing: ["Agent Dashboard 1 · iOS 18.1"]) == "Agent Dashboard 2", "iOS の新しい名前は重ならない番号")

    check(DirectSource.parseDeviceRequest(Data(#"{"from":"a","op":"ios"}"#.utf8)).map { "\($0.from):\($0.op)" } == "a:ios", "頼みの形を読む")
    for bad in [#"{"from":"a","op":"windows"}"#, #"{"from":"","op":"ios"}"#, #"{"op":"ios"}"#, #"{"from":"a","op":1}"#, "not json"] {
        check(DirectSource.parseDeviceRequest(Data(bad.utf8)) == nil, "形が違う頼みは読まない: \(bad)")
    }
    for kind in [AgentKind.claude, .codex] {
        check(DirectSource.launchInstructions(environment: [:], kind: kind).contains("bash ~/.claude/agent-dashboard/scripts/device.sh android"),
              "\(kind) に device.sh の使い方を案内")
    }
    check(Onboarding.scriptNames.contains("device.sh"), "device.sh を台本として置く")
    check(VirtualDevices.acquiredURL(URL(fileURLWithPath: "/w/direct-x/device/SKILL.md")).path == "/w/direct-x/device/acquired",
          "device.sh で取った印は選択と同じ場所に置く")
    check(DirectSource.launchInstructions(environment: [:], kind: .claude).contains("device.sh で取った端末はアプリが止める"),
          "返すと端末が止まることを案内")

    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("device-probe-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: dir) }
    func launch(_ args: [String], env: [String: String]) -> Process? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script] + args
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "AGENT_DASHBOARD_DIR")
        environment.merge(env) { $1 }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        return process
    }
    func run(_ args: [String], env: [String: String]) -> Int32 {
        guard let process = launch(args, env: env) else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
    let inbox = dir.appendingPathComponent("device-requests")
    func requests() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
    }
    let inside = ["AGENT_DASHBOARD_DIR": dir.path, "AGENT_DASHBOARD_AGENT": "b", "AGENT_DASHBOARD_DEVICE_WAIT": "1"]
    check(run(["android"], env: [:]) != 0, "ワークスペースの外では動かない")
    check(run(["windows"], env: inside) == 2 && requests().isEmpty, "種類が違えば置かない")
    check(run(["ios"], env: inside) == 3, "結果が来なければ、準備中として終わる")
    let parsed = requests().first.flatMap { FileManager.default.contents(atPath: $0.path) }.flatMap(DirectSource.parseDeviceRequest)
    check(requests().count == 1 && parsed?.from == "b" && parsed?.op == "ios", "置いた頼みをアプリが読める（送り主は役の名前）")
    for url in requests() { try? FileManager.default.removeItem(at: url) }
    var waiting = inside
    waiting["AGENT_DASHBOARD_DEVICE_WAIT"] = "20"
    guard let process = launch(["release"], env: waiting) else { check(false, "device.sh を動かせない"); return }
    var answered = false
    for _ in 0..<50 where !answered {
        Thread.sleep(forTimeInterval: 0.1)
        if let request = requests().first {
            try? Data("ok\n端末を返しました\n".utf8).write(to: request.deletingPathExtension().appendingPathExtension("result"))
            answered = true
        }
    }
    process.waitUntilExit()
    let left = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path).filter { $0.hasSuffix(".result") }) ?? ["?"]
    check(answered && process.terminationStatus == 0 && left.isEmpty, "結果の ok を読んで 0 で終わり、結果を消す")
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
