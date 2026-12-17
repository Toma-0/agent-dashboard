import Foundation
import DashboardCore

// 試し用: 歯車メニューの「アップデート」（AppUpdate）。本物のアプリ・組み立て・setup.sh は動かさない。
// --app-update-probe
// リポジトリ・記録のファイル・入れ替えの結果は、すべて一時フォルダに作る（ユーザーさんの ~/.claude には触らない）。合否の表示と終わりは main.swift で行う
func appUpdateProbe() {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("app-update-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    func write(_ url: URL, _ text: String) {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }
    func read(_ url: URL) -> String? { fm.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) } }
    // git を動かす（試し用。名前とメールは作り物）
    @discardableResult
    func git(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=probe", "-c", "user.email=probe@example.invalid", "-c", "init.defaultBranch=main"] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    // 元のリポジトリ（bare）と、手元の写し（kit）と、別の人の写し（other）
    let origin = base.appendingPathComponent("origin.git")
    let seed = base.appendingPathComponent("seed")
    let kit = base.appendingPathComponent("kit")
    let other = base.appendingPathComponent("other")
    git(["init", "-q", "--bare", origin.path])
    git(["init", "-q", seed.path])
    write(seed.appendingPathComponent("scripts/setup.sh"), "#!/bin/bash\nexit 0\n")
    write(seed.appendingPathComponent("scripts/build-app.sh"), "#!/bin/bash\nexit 0\n")
    write(seed.appendingPathComponent(".gitignore"), "Agent Dashboard.app/\n")
    git(["-C", seed.path, "add", "-A"])
    git(["-C", seed.path, "commit", "-q", "-m", "first"])
    git(["-C", seed.path, "push", "-q", origin.path, "HEAD:main"])
    git(["clone", "-q", "-b", "main", origin.path, kit.path])
    git(["clone", "-q", "-b", "main", origin.path, other.path])

    print("== リポジトリの写しの場所")
    let kitFile = base.appendingPathComponent("state/kit-path")
    check(AppUpdate.isKit(kit), "setup.sh・build-app.sh・.git がそろえば、使える写し")
    check(!AppUpdate.isKit(base), "そろっていないフォルダは使えない")
    check(AppUpdate.savedKit(file: kitFile) == nil, "記録が無ければ nil")
    write(kitFile, "relative/path\n")
    check(AppUpdate.savedKit(file: kitFile) == nil, "/ で始まらない記録は使わない")
    write(kitFile, base.path + "\n")
    check(AppUpdate.savedKit(file: kitFile) == nil, "使えない写しの記録は使わない")
    do {
        try AppUpdate.remember(kit: kit, file: kitFile)
        check(read(kitFile) == kit.standardizedFileURL.path + "\n", "remember は場所を1行で書く")
        check(AppUpdate.savedKit(file: kitFile)?.standardizedFileURL.path == kit.standardizedFileURL.path, "書いた場所を読める")
    } catch { check(false, "remember: \(error)") }

    print("== 新しい版の確かめ")
    check(AppUpdate.check(kit: kit) == .upToDate(branch: "main"), "新しい変更が無ければ最新")
    write(other.appendingPathComponent("a.txt"), "a")
    git(["-C", other.path, "add", "-A"])
    git(["-C", other.path, "commit", "-q", "-m", "a"])
    write(other.appendingPathComponent("b.txt"), "b")
    git(["-C", other.path, "add", "-A"])
    git(["-C", other.path, "commit", "-q", "-m", "b"])
    git(["-C", other.path, "push", "-q", "origin", "main"])
    check(AppUpdate.check(kit: kit, fetch: false) == .upToDate(branch: "main"), "fetch しなければ、まだ分からない（最新のまま）")
    check(AppUpdate.check(kit: kit) == .available(branch: "main", count: 2), "fetch すると、新しい変更 2 件")
    git(["-C", kit.path, "checkout", "-q", "-b", "local-only"])
    if case .failed = AppUpdate.check(kit: kit, fetch: false) { check(true, "追いかける先が無いブランチは、確かめられない") }
    else { check(false, "追いかける先が無いブランチは、確かめられない") }
    git(["-C", kit.path, "checkout", "-q", "--detach", "main"])
    if case .failed = AppUpdate.check(kit: kit, fetch: false) { check(true, "ブランチの上に無いときは、確かめられない") }
    else { check(false, "ブランチの上に無いときは、確かめられない") }
    git(["-C", kit.path, "checkout", "-q", "main"])
    git(["-C", kit.path, "branch", "-q", "-D", "local-only"])

    print("== 取り込みと組み立て")
    let log = base.appendingPathComponent("state/update.log")
    let fakeBuild = ["/bin/bash", "-c", "mkdir -p 'Agent Dashboard.app/Contents/MacOS' && echo built > 'Agent Dashboard.app/Contents/MacOS/AgentDashboardMac'"]
    do {
        let zip = try AppUpdate.prepare(kit: kit, log: log, build: fakeBuild)
        check(git(["-C", kit.path, "rev-parse", "HEAD"]) == git(["-C", other.path, "rev-parse", "HEAD"]), "git pull --ff-only で新しい変更を取り込んだ")
        check(fm.fileExists(atPath: zip.path) && zip.lastPathComponent == "AgentDashboard.zip", "組み立てたアプリを zip にまとめた")
        check(read(log)?.contains("pull --ff-only") == true, "出力は記録のファイルに書く")
        check(AppUpdate.check(kit: kit, fetch: false) == .upToDate(branch: "main"), "取り込んだあとは最新")
        try? fm.removeItem(at: zip.deletingLastPathComponent())
    } catch { check(false, "取り込みと組み立て: \(error)") }
    // 時間切れ: 包みの bash だけでなく子孫も止め、止まってから返す（Codex の指摘。止めたあとに書き込まない）
    let late = base.appendingPathComponent("late-marker")
    do {
        let started = Date()
        _ = try AppUpdate.prepare(kit: kit, log: log, build: ["/bin/bash", "-c", "(sleep 2; echo late > '\(late.path)') & sleep 30"],
                                  buildTimeout: 1)
        check(false, "組み立ての時間切れは buildFailed: 通ってしまった")
    } catch let error as AppUpdate.PrepareError {
        check(error == .buildFailed, "組み立ての時間切れは buildFailed")
    } catch { check(false, "組み立ての時間切れは buildFailed: \(error)") }
    sleep(3)
    check(!fm.fileExists(atPath: late.path), "時間切れのあと、子孫が残って書き込まない")
    do {
        _ = try AppUpdate.prepare(kit: kit, log: log, build: ["/bin/bash", "-c", "exit 3"])
        check(false, "組み立てに失敗したら buildFailed: 通ってしまった")
    } catch let error as AppUpdate.PrepareError { check(error == .buildFailed, "組み立てに失敗したら buildFailed") }
    catch { check(false, "組み立てに失敗したら buildFailed: \(error)") }
    // 手元にだけあるコミットと、元にだけあるコミット: 早送りで取り込めない
    write(kit.appendingPathComponent("local.txt"), "local")
    git(["-C", kit.path, "add", "-A"])
    git(["-C", kit.path, "commit", "-q", "-m", "local"])
    write(other.appendingPathComponent("c.txt"), "c")
    git(["-C", other.path, "add", "-A"])
    git(["-C", other.path, "commit", "-q", "-m", "c"])
    git(["-C", other.path, "push", "-q", "origin", "main"])
    do {
        _ = try AppUpdate.prepare(kit: kit, log: log, build: fakeBuild)
        check(false, "早送りできなければ pullFailed: 通ってしまった")
    } catch let error as AppUpdate.PrepareError { check(error == .pullFailed, "早送りできなければ pullFailed（組み立てない）") }
    catch { check(false, "早送りできなければ pullFailed: \(error)") }

    print("== 入れ替えてよい場所か")
    let apps = base.appendingPathComponent("apps")
    let app = apps.appendingPathComponent(AppUpdate.appName)
    check(AppUpdate.swapProblem(kit: kit, app: app) == nil, "リポジトリの外の Agent Dashboard.app は入れ替えられる")
    check(AppUpdate.swapProblem(kit: kit, app: apps.appendingPathComponent("Other.app")) == .unexpectedAppName, "名前が違えば入れ替えない")
    check(AppUpdate.swapProblem(kit: kit, app: kit.appendingPathComponent(AppUpdate.appName)) == .appInsideKit,
          "リポジトリの中のアプリは入れ替えない（組み立てで消える）")

    print("== 入れ替える係")
    // setup.sh のふり: 受け取った引数と置き先を書いて、終了コード 0
    let record = base.appendingPathComponent("state/setup-args")
    write(kit.appendingPathComponent("scripts/setup.sh"),
          "#!/bin/bash\nprintf '%s\\n' \"$AGENT_DASHBOARD_APPS_DIR\" \"$@\" > '\(record.path)'\nexit 0\n")
    let zipFolder = base.appendingPathComponent("zipdir")
    let zip = zipFolder.appendingPathComponent("AgentDashboard.zip")
    write(zip, "zip")
    let result = base.appendingPathComponent("state/update-result")
    write(result, "old")
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["1"]
    do {
        try sleeper.run()
        let started = Date()
        try AppUpdate.launchSwap(kit: kit, zip: zip, app: app, pid: sleeper.processIdentifier, result: result, log: log)
        check(!fm.fileExists(atPath: result.path), "動かす前に、前の結果を消す")
        check(Date().timeIntervalSince(started) < 1, "係はすぐ切り離す（アプリを待たせない）")
        sleeper.waitUntilExit()
        var waited = 0
        while read(result) == nil && waited < 100 { usleep(100_000); waited += 1 }
        check(read(result)?.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "アプリが終わったあと、setup.sh の終了コードを書いた")
        check(read(record) == "\(apps.path)\n--app-zip\n\(zip.path)\n--replace-app\n",
              "setup.sh に zip と --replace-app を渡し、置き先は動いていたアプリのフォルダ")
        waited = 0
        while fm.fileExists(atPath: zipFolder.path) && waited < 50 { usleep(100_000); waited += 1 }   // 結果を書いたあとに消すので、消し終わるのを待つ
        check(!fm.fileExists(atPath: zipFolder.path), "入れ替えたあと、zip のフォルダを消した")
    } catch { check(false, "入れ替える係: \(error)") }
    do {
        try AppUpdate.launchSwap(kit: kit, zip: zip, app: kit.appendingPathComponent(AppUpdate.appName), result: result, log: log)
        check(false, "リポジトリの中のアプリでは、係を動かさない: 通ってしまった")
    } catch let error as AppUpdate.SwapError { check(error == .appInsideKit, "リポジトリの中のアプリでは、係を動かさない") }
    catch { check(false, "リポジトリの中のアプリでは、係を動かさない: \(error)") }

    print("== 前回の入れ替えの結果")
    check(AppUpdate.takeResult(file: result) == .replaced, "0 は入れ替えた")
    check(!fm.fileExists(atPath: result.path) && AppUpdate.takeResult(file: result) == nil, "1回見せたら消す")
    write(result, "6\n")
    check(AppUpdate.takeResult(file: result) == .replacedWithNote, "6 は入れ替えた（置かなかった台本がある）")
    write(result, "timeout\n")
    check(AppUpdate.takeResult(file: result) == .notReplaced("アプリが閉じなかったので、入れ替えていません"), "timeout は入れ替えていない")
    write(result, "5\n")
    check(AppUpdate.takeResult(file: result) == .notReplaced("入れ替えに失敗しました（終了コード 5）。前の版のままです"), "ほかの終了コードは失敗")
}
