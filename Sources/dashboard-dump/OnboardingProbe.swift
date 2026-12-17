import Foundation
import DashboardCore

// 試し用: 初回のセットアップ画面の、台本の確かめと配置（Onboarding）。本物の Claude・Codex・gh は動かさない（利用枠を使わない）。
// --onboarding-probe
// 置き元・置き先は、すべて一時フォルダに作る（ユーザーさんの ~/.claude には触らない）。出すのは合否だけ。合否の表示と終わりは main.swift で行う
func onboardingProbe() {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("onboarding-probe-\(UUID().uuidString.prefix(8))")
    let source = base.appendingPathComponent("source")
    let dest = base.appendingPathComponent("dest/scripts")
    let elsewhere = base.appendingPathComponent("elsewhere")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: source, withIntermediateDirectories: true)
    try? fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    func write(_ url: URL, _ text: String) { try? Data(text.utf8).write(to: url) }
    func read(_ url: URL) -> String? { fm.contents(atPath: url.path).map { String(decoding: $0, as: UTF8.self) } }
    for name in Onboarding.scriptNames { write(source.appendingPathComponent(name), "new-\(name)") }
    let fixed = Date(timeIntervalSince1970: 1_700_000_000)

    print("== 台本: 置き先が無いとき")
    check(Onboarding.scriptsCheck(source: source, destination: dest).state == .notPlaced, "確かめ: 置いていない")
    check(Onboarding.scriptsCheck(source: nil, destination: dest).state == .unknown, "確かめ: アプリの中に台本が無いときは、分からない")
    let first = Onboarding.placeScripts(source: source, destination: dest, now: fixed)
    check(first.placed == Onboarding.scriptNames && first.replaced.isEmpty && first.backups.isEmpty && first.failed.isEmpty,
          "5つとも置いた（\(first.placed.count) 件）")
    check(Onboarding.scriptNames.allSatisfy { read(dest.appendingPathComponent($0)) == "new-\($0)" }, "置いた中身が置き元と同じ")
    let mode = (try? fm.attributesOfItem(atPath: dest.appendingPathComponent("notify.sh").path))?[.posixPermissions] as? Int
    check(mode == 0o755, "置いた台本は 755")
    check(Onboarding.scriptsCheck(source: source, destination: dest).state == .ok, "確かめ: 置いたあとは OK")

    print("== 台本: 同じ中身のとき")
    let second = Onboarding.placeScripts(source: source, destination: dest, now: fixed)
    check(second.kept == Onboarding.scriptNames && second.placed.isEmpty && second.replaced.isEmpty && second.backups.isEmpty,
          "同じ中身なら何もしない")

    print("== 台本: 違う中身のとき")
    write(dest.appendingPathComponent("notify.sh"), "old-notify")
    check(Onboarding.scriptState(source: source.appendingPathComponent("notify.sh"),
                                 destination: dest.appendingPathComponent("notify.sh")) == .differs, "違う中身を見分ける")
    check(Onboarding.scriptsCheck(source: source, destination: dest).state == .notPlaced, "確かめ: 違う中身は、置いていない扱い")
    let third = Onboarding.placeScripts(source: source, destination: dest, now: fixed)
    check(third.replaced == ["notify.sh"] && third.kept == ["set-task.sh", "board.sh", "deliver.sh", "plan.sh", "tag.sh", "watch-pr.sh", "roadmap.sh", "device.sh"], "違う1つだけを置き換えた")
    check(third.backups.count == 1 && third.backups.first?.hasPrefix("notify.sh.") == true
          && third.backups.first?.hasSuffix(".bak") == true, "控えの名前は notify.sh.<日時>.bak")
    if let backup = third.backups.first {
        check(read(dest.appendingPathComponent(backup)) == "old-notify", "控えに前の中身が残っている")
    }
    check(read(dest.appendingPathComponent("notify.sh")) == "new-notify.sh", "置き換えたあとは新しい中身")
    write(dest.appendingPathComponent("notify.sh"), "old-notify-2")
    let fourth = Onboarding.placeScripts(source: source, destination: dest, now: fixed)
    check(fourth.backups.count == 1 && fourth.backups.first != third.backups.first
          && fourth.backups.first?.hasSuffix("-2.bak") == true, "同じ秒の2回目は、前の控えを残して別の名前にする")

    print("== 台本: 置き先がリンクのとき")
    let target = elsewhere.appendingPathComponent("board.sh")
    write(target, "managed-elsewhere")
    try? fm.removeItem(at: dest.appendingPathComponent("board.sh"))
    try? fm.createSymbolicLink(at: dest.appendingPathComponent("board.sh"), withDestinationURL: target)
    check(Onboarding.scriptsCheck(source: source, destination: dest).state == .linkDiffers, "確かめ: 中身が違うリンク")
    let fifth = Onboarding.placeScripts(source: source, destination: dest, now: fixed)
    check(fifth.skippedLinks == ["board.sh"] && !fifth.replaced.contains("board.sh") && !fifth.placed.contains("board.sh"),
          "リンクは触らない")
    check(read(target) == "managed-elsewhere", "リンク先の中身は変わらない")
    check((try? fm.destinationOfSymbolicLink(atPath: dest.appendingPathComponent("board.sh").path)) != nil, "リンクのまま")
    write(target, "new-board.sh")
    check(Onboarding.scriptState(source: source.appendingPathComponent("board.sh"),
                                 destination: dest.appendingPathComponent("board.sh")) == .same, "リンク先が同じ中身なら同じ扱い")
    check(Onboarding.scriptsCheck(source: source, destination: dest).state == .ok, "確かめ: リンク先が同じ中身なら OK")

    print("== 必須がそろったか")
    func item(_ need: Onboarding.Need, _ state: Onboarding.State) -> Onboarding.Check {
        Onboarding.Check(id: UUID().uuidString, title: "t", purpose: "p", need: need, state: state, fix: nil, command: nil)
    }
    check(Onboarding.requiredReady([item(.required, .ok), item(.optional, .missing)]), "任意が無くても、必須がそろえばよい")
    check(!Onboarding.requiredReady([item(.required, .ok), item(.required, .notLoggedIn)]), "必須が1つでも欠ければ、まだ")

    print("== Claude Code・Codex CLI はどちらか1つ")
    check(Onboarding.requiredReady([item(.required, .ok), item(.oneOfAgents, .ok), item(.oneOfAgents, .missing)]),
          "Claude・Codex の片方だけ ok でも、そろった")
    check(Onboarding.requiredReady([item(.required, .ok), item(.oneOfAgents, .notLoggedIn), item(.oneOfAgents, .ok)]),
          "片方がログインしていなくても、もう片方が ok ならそろった")
    check(!Onboarding.requiredReady([item(.required, .ok), item(.oneOfAgents, .missing), item(.oneOfAgents, .notLoggedIn)]),
          "どちらも ok でなければ、まだ")
    check(!Onboarding.requiredReady([item(.required, .missing), item(.oneOfAgents, .ok), item(.oneOfAgents, .ok)]),
          "両方 ok でも、ほかの必須が欠ければ、まだ")
    func agent(_ id: String, _ title: String, _ state: Onboarding.State) -> Onboarding.Check {
        Onboarding.Check(id: id, title: title, purpose: "p", need: .oneOfAgents, state: state,
                         fix: state == .ok ? nil : "\(title) が見つかりません。", command: nil)
    }
    let codexOnly = Onboarding.agentChecks(claude: agent("claude", "Claude Code", .missing), codex: agent("codex", "Codex CLI", .ok))
    check(codexOnly.map(\.id) == ["claude", "codex"] && codexOnly.allSatisfy { $0.need == .oneOfAgents }, "並びと種類はそのまま")
    check(codexOnly[0].fix?.hasPrefix("Codex CLI だけで動かせます") == true && codexOnly[0].fix?.contains("claude -p") == true
          && codexOnly[0].fix?.hasSuffix("Claude Code が見つかりません。") == true,
          "Codex だけのときは、Claude の行に「Codex だけで動く・AI の許可の判断は使わない」と入れ方を出す")
    check(codexOnly[1].fix == nil, "ok の行はそのまま")
    let claudeOnly = Onboarding.agentChecks(claude: agent("claude", "Claude Code", .ok), codex: agent("codex", "Codex CLI", .notLoggedIn))
    check(claudeOnly[1].fix?.hasPrefix("Claude Code だけで動かせます") == true && claudeOnly[1].fix?.contains("claude -p") == false,
          "Claude だけのときは、Codex の行に「Claude だけで動く」と出す")
    let neither = Onboarding.agentChecks(claude: agent("claude", "Claude Code", .missing), codex: agent("codex", "Codex CLI", .missing))
    check(neither[0].fix == "Claude Code が見つかりません。" && neither[1].fix == "Codex CLI が見つかりません。",
          "どちらも無いときは、文を変えない（どちらか入れる）")

    print("== ワークスペースに選べる種類")
    check(Onboarding.installedKinds(environment: [:], claude: { "/c" }, codex: { "/x" }) == [.claude, .codex], "両方見つかる")
    check(Onboarding.installedKinds(environment: [:], claude: { nil }, codex: { "/x" }) == [.codex], "Codex だけ")
    check(Onboarding.installedKinds(environment: [:], claude: { "/c" }, codex: { nil }) == [.claude], "Claude だけ")
    check(Onboarding.installedKinds(environment: [:], claude: { nil }, codex: { nil }).isEmpty, "どちらも無い")
    check(Onboarding.installedKinds(environment: ["AGENT_DASHBOARD_MOCK_CLAUDE": "/m.py", "AGENT_DASHBOARD_MOCK_CODEX": ""],
                                    claude: { nil }, codex: { nil }) == [.claude],
          "ふりの子が指定されていれば入っている扱い（空の指定は使わない）")
}
