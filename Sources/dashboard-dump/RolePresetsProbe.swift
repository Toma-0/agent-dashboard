import Foundation
import DashboardCore

// 試し用: 役の型（RolePresets）の読み取りの試し。Claude・Codex・GitHub は使わない（利用枠を使わない）。
// --role-presets-probe
// 型のフォルダは一時フォルダに作る（ユーザーさんの presets には触らない）。合否の表示と終わりは main.swift で行う
func rolePresetsProbe() {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("role-presets-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let folder = base.appendingPathComponent("presets")

    func write(_ path: String, _ text: String) {
        let url = folder.appendingPathComponent(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    print("== アプリに入っている型")
    let builtIn = RolePresets.builtIn
    check(builtIn.map(\.id) == ["development", "murder-mystery"], "型は 開発・マダミス制作 の順（\(builtIn.map(\.id))）")
    check(builtIn[0].roles.map(\.name) == ["PJM", "PdM", "実装係", "レビュー係"], "開発の役は PJM・PdM・実装係・レビュー係")
    check(builtIn[1].roles.map(\.name) == ["PJM", "シナリオライター", "グラフィック", "ギミッカー", "デバッカー"],
          "マダミス制作の役は PJM・シナリオライター・グラフィック・ギミッカー・デバッカー")
    check(builtIn.allSatisfy(RolePresets.isValid), "アプリに入っている型は、どれも形の決まりに合う")
    check(builtIn.allSatisfy { $0.roles.count <= RolePresets.maxMembers }, "役の数は上限（\(RolePresets.maxMembers)）以下")
    let graphic = builtIn[1].roles.first { $0.id == "graphic" }
    check(graphic?.allows(.codex) == true && graphic?.allows(.claude) == false, "グラフィックは Codex だけが担える")
    let writer = builtIn[1].roles.first { $0.id == "writer" }
    check(writer?.allows(.codex) == true && writer?.allows(.claude) == true && writer?.allows(.watcher) == false,
          "種類の指定が無い役は Claude・Codex のどちらでも担える（watcher は担えない）")

    print("== presets が無いとき")
    let none = RolePresets.load(folder: folder)
    check(none.presets == builtIn && none.problems.isEmpty, "アプリに入っている型だけで、知らせは無い")

    print("== presets がフォルダでないとき")
    try? Data("x".utf8).write(to: folder)
    let notFolder = RolePresets.load(folder: folder)
    check(notFolder.presets == builtIn && notFolder.problems == [.unreadableFolder], "アプリに入っている型だけで、読めないと知らせる")
    check((try? Data(contentsOf: folder)) == Data("x".utf8), "読めないものには触らない")
    try? FileManager.default.removeItem(at: folder)

    print("== 足した型")
    // 合う型（フォルダの名前の順に並ぶよう、名前を zz・aa で始める）
    write("zz-trpg/preset.json", #"{"name": "TRPG 制作", "roles": [{"id": "gm", "name": "GM"}, {"id": "artist", "name": "絵", "kinds": ["codex"]}]}"#)
    write("zz-trpg/roles/gm/AGENTS.md", "# GM\n進行を決める。\n")
    write("zz-trpg/roles/artist/AGENTS.md", "絵を作る。")
    write("aa-solo/preset.json", #"{"name": "一人", "roles": [{"id": "dev", "name": "実装"}]}"#)
    write("aa-solo/roles/dev/AGENTS.md", "作る。")
    write("zz-trpg/roles/gm/skills/write-rules/SKILL.md", "ルールを書く。")
    write("zz-trpg/roles/gm/skills/draw-map/SKILL.md", "---\nname: draw-map\n---\n地図を描く。")
    write("zz-trpg/roles/gm/skills/draw-map/template.txt", "x")
    write("zz-trpg/roles/gm/skills/.DS_Store", "x")
    // 合わない型
    write("Bad Name/preset.json", #"{"name": "名前の形が違う", "roles": [{"id": "a", "name": "A"}]}"#)
    write("Bad Name/roles/a/AGENTS.md", "x")
    write("development/preset.json", #"{"name": "アプリの型と同じ名前", "roles": [{"id": "a", "name": "A"}]}"#)
    write("development/roles/a/AGENTS.md", "x")
    write("no-json/roles/a/AGENTS.md", "x")
    write("broken-json/preset.json", "{ 壊れた")
    write("no-agents/preset.json", #"{"name": "AGENTS.md が無い", "roles": [{"id": "a", "name": "A"}]}"#)
    write("blank-agents/preset.json", #"{"name": "AGENTS.md が空", "roles": [{"id": "a", "name": "A"}]}"#)
    write("blank-agents/roles/a/AGENTS.md", " \n")
    write("big-agents/preset.json", #"{"name": "AGENTS.md が大きすぎる", "roles": [{"id": "a", "name": "A"}]}"#)
    write("big-agents/roles/a/AGENTS.md", String(repeating: "a", count: RolePresets.maxAgentsBytes + 1))
    write("escape/preset.json", #"{"name": "役の名前で外を指す", "roles": [{"id": "../../zz-trpg/roles/gm", "name": "A"}]}"#)
    write("no-roles/preset.json", #"{"name": "役が無い", "roles": []}"#)
    write("same-role/preset.json", #"{"name": "役の名前が重なる", "roles": [{"id": "a", "name": "A"}, {"id": "a", "name": "B"}]}"#)
    write("same-role/roles/a/AGENTS.md", "x")
    write("bad-kind/preset.json", #"{"name": "種類が違う", "roles": [{"id": "a", "name": "A", "kinds": ["watcher"]}]}"#)
    write("bad-kind/roles/a/AGENTS.md", "x")
    write(".DS_Store", "x")
    // 合わないスキル
    for (preset, path, text) in [("bad-skill-name", "Skill Name/SKILL.md", "x"), ("no-skill-md", "a-skill/README.md", "x"),
                                 ("blank-skill", "a-skill/SKILL.md", " \n"),
                                 ("big-skill", "a-skill/SKILL.md", String(repeating: "a", count: RolePresets.maxSkillBytes + 1))] {
        write("\(preset)/preset.json", #"{"name": "スキルが合わない", "roles": [{"id": "a", "name": "A"}]}"#)
        write("\(preset)/roles/a/AGENTS.md", "x")
        write("\(preset)/roles/a/skills/\(path)", text)
    }
    write("too-many-skills/preset.json", #"{"name": "スキルが多すぎる", "roles": [{"id": "a", "name": "A"}]}"#)
    write("too-many-skills/roles/a/AGENTS.md", "x")
    for index in 0...RolePresets.maxSkills { write("too-many-skills/roles/a/skills/s\(index)/SKILL.md", "x") }

    let loaded = RolePresets.load(folder: folder)
    check(loaded.presets.map(\.id) == ["development", "murder-mystery", "aa-solo", "zz-trpg"],
          "合う型だけを、アプリの型のあとにフォルダの名前の順で足す（\(loaded.presets.map(\.id))）")
    let trpg = loaded.presets.first { $0.id == "zz-trpg" }
    check(trpg?.name == "TRPG 制作" && trpg?.roles.map(\.id) == ["gm", "artist"], "足した型の表示名と役は preset.json の順")
    check(trpg?.roles.first?.duty == "# GM\n進行を決める。\n", "役の説明は AGENTS.md の中身そのまま")
    check(trpg?.roles.last?.allows(.claude) == false, "足した型の種類の指定も効く")
    let skills = trpg?.roles.first?.skills ?? []
    check(skills.map(\.name) == ["draw-map", "write-rules"], "スキルは名前の順で、. で始まるものは見ない（\(skills.map(\.name))）")
    check(skills.first?.text == "---\nname: draw-map\n---\n地図を描く。", "スキルの中身は SKILL.md そのまま")
    check(skills.first?.folder == folder.appendingPathComponent("zz-trpg/roles/gm/skills/draw-map").path, "スキルのフォルダの場所を持つ")
    check(trpg?.roles.last?.skills.isEmpty == true && builtIn.allSatisfy { $0.roles.allSatisfy(\.skills.isEmpty) },
          "skills フォルダが無い役・アプリに入っている型のスキルは空")
    check(loaded.presets.first?.name == "開発", "アプリの型と同じ名前の型では、アプリの型を置き換えない")
    let expected: [RolePresets.Problem] = [.invalidPreset(folder: nil), .invalidPreset(folder: "bad-kind"), .invalidPreset(folder: "bad-skill-name"),
                                            .invalidPreset(folder: "big-agents"), .invalidPreset(folder: "big-skill"),
                                            .invalidPreset(folder: "blank-agents"), .invalidPreset(folder: "blank-skill"),
                                            .invalidPreset(folder: "broken-json"), .duplicatePreset(folder: "development"),
                                            .invalidPreset(folder: "escape"), .invalidPreset(folder: "no-agents"), .invalidPreset(folder: "no-json"),
                                            .invalidPreset(folder: "no-roles"), .invalidPreset(folder: "no-skill-md"),
                                            .invalidPreset(folder: "same-role"), .invalidPreset(folder: "too-many-skills")]
    check(loaded.problems == expected, "合わない型・重なる型を、フォルダの名前の順に知らせる（\(loaded.problems.count) 件）")
    check(loaded.problems.allSatisfy { !$0.description.contains("Bad Name") && !$0.description.contains("../") },
          "名前の形が違うフォルダの名前・ファイルの中身は、知らせの文に入れない")

    print("== 名前の形")
    check(RolePresets.isValidName("a") && RolePresets.isValidName("murder-mystery") && RolePresets.isValidName("dev2"), "英小文字で始まる英小文字・数字・ハイフンは受ける")
    check(!RolePresets.isValidName("") && !RolePresets.isValidName("2dev") && !RolePresets.isValidName("-a")
          && !RolePresets.isValidName("Dev") && !RolePresets.isValidName("a b") && !RolePresets.isValidName("a;b")
          && !RolePresets.isValidName("..") && !RolePresets.isValidName("a/b") && !RolePresets.isValidName("ｐｊｍ"),
          "空・数字やハイフンで始まる・大文字・空白・記号・.. ・/・全角は断る")
    check(RolePresets.isValidName(String(repeating: "a", count: 32)) && !RolePresets.isValidName(String(repeating: "a", count: 33)),
          "32 文字までは受け、33 文字は断る")
}
