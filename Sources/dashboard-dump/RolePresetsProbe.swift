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
    check(builtIn.map(\.id) == ["development", "murder-mystery", "research", "fix", "review"], "型は 開発・マダミス制作・調査・修正・レビュー の順（\(builtIn.map(\.id))）")
    check(builtIn[0].roles.map(\.name) == ["PdM", "PJM", "実装係", "レビュー係"], "開発の役は上流から PdM・PJM・実装係・レビュー係")
    check(builtIn[1].roles.map(\.name) == ["PJM", "シナリオライター", "グラフィック", "ギミッカー", "デバッカー"],
          "マダミス制作の役は PJM・シナリオライター・グラフィック・ギミッカー・デバッカー")
    check(builtIn.allSatisfy(RolePresets.isValid), "アプリに入っている型は、どれも形の決まりに合う")
    check(builtIn.allSatisfy { $0.roles.count <= RolePresets.maxMembers }, "役の数は上限（\(RolePresets.maxMembers)）以下")
    print("== 任意の公開スキル")
    let fm = FileManager.default
    let publicRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/public-skills")
    let publicRoles = base.appendingPathComponent("public-roles")
    check(builtIn.flatMap(\.roles).allSatisfy { $0.skills.isEmpty }, "未導入の型にはスキルなし")
    do {
        let enabled = RolePresets.publicSkillPresets(in: publicRoot) ?? []
        check(enabled.map(\.id) == builtIn.map(\.id) && enabled.flatMap(\.roles).count == 22, "公開用5種類・22担当を読み込む")
        for preset in enabled {
            let name = "dashboard-" + preset.id
            let source = try String(contentsOf: publicRoot.appendingPathComponent("\(name)/SKILL.md"), encoding: .utf8)
            let sections = source.components(separatedBy: "\n## ").dropFirst()
            let profiles = try preset.roles.map { role in
                try String(contentsOf: publicRoot.appendingPathComponent("\(name)/roles/\(role.id).md"), encoding: .utf8)
            }
            for (role, profile) in zip(preset.roles, profiles) {
                let expected = sections.first { $0.hasPrefix(role.id + "\n") }?.components(separatedBy: "\n\n").last?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let members: [RoleLaunch.Member] = [(.a, .claude, role.id), (.b, .codex, role.id), (.c, .codex, nil)]
                let files = try RoleLaunch.prepare(in: publicRoles, preset: preset, team: members)
                let claude = files[.a]?.plugin?.appendingPathComponent("skills/\(name)/SKILL.md")
                let codex = try files[.b].map { try String(contentsOf: $0.instructions, encoding: .utf8) } ?? ""
                let noDuty = try files[.c].map { try String(contentsOf: $0.instructions, encoding: .utf8) } ?? ""
                let claudeDuty = try files[.a].map { try String(contentsOf: $0.instructions, encoding: .utf8) } ?? ""
                let text = role.skills.first?.text ?? ""
                let submits = (preset.id == "development" && role.id == "dev") || (preset.id == "fix" && role.id == "github")
                check(text.contains("Ready for review") == submits && profile.contains("Ready for review") == submits,
                      "\(name)/\(role.id) の PR 提出権限を手順と役割で区別")
                if submits {
                    let stages = ["動作確認が未実施", "必ず Draft", "必要なテスト", "Ready for review"]
                    let positions = stages.compactMap { text.range(of: $0)?.lowerBound }
                    check(positions.count == stages.count && positions == positions.sorted()
                          && text.contains("head SHA") && text.contains("スキップ"),
                          "\(name)/\(role.id) に動作確認から最新のテスト合格までの提出順を渡す")
                }
                check(codex.contains(profile) && claudeDuty.contains(profile) == role.allows(.claude)
                      && !noDuty.contains(profile) && !text.contains(profile)
                      && profiles.filter { $0 != profile }.allSatisfy { !codex.contains($0) && !claudeDuty.contains($0) },
                      "\(name)/\(role.id) の判断基準は担当だけに渡る")
                check(text.contains("### \(role.name)の手順") && text.contains("**引き渡し例（架空）**"),
                      "\(name)/\(role.id) の手順と引き渡し例")
                check(!expected.isEmpty && text.hasPrefix("---\nname: \(name)\n") && text.hasSuffix("\n\n\(expected)\n")
                      && text.components(separatedBy: "\n## ").count == 2 && codex.contains(text)
                      && !noDuty.contains(name) && !noDuty.contains(expected), "\(name)/\(role.id) は担当分だけを Codex に渡す")
                let pluginText = try claude.map { try String(contentsOf: $0, encoding: .utf8) }
                check(role.allows(.claude) ? pluginText == text : claude == nil, "\(name)/\(role.id) の Claude への受け渡し")
            }
        }
        let disabled = try RoleLaunch.prepare(in: publicRoles, preset: builtIn[0], team: [(.a, .claude, "dev"), (.b, .codex, "review")])
        let plain = try disabled[.b].map { try String(contentsOf: $0.instructions, encoding: .utf8) } ?? ""
        check(disabled[.a]?.plugin == nil && !plain.isEmpty && !plain.contains("dashboard-development")
              && !fm.fileExists(atPath: publicRoles.appendingPathComponent("plugin-a").path), "解除後の再接続で公開スキルが残らない")
        let broken = base.appendingPathComponent("broken")
        try fm.copyItem(at: publicRoot, to: broken)
        let profile = broken.appendingPathComponent("dashboard-development/roles/dev.md")
        let original = try Data(contentsOf: profile)
        try fm.removeItem(at: profile)
        check(RolePresets.publicSkillPresets(in: broken) == nil, "役割定義の不足を検出する")
        try fm.createSymbolicLink(at: profile, withDestinationURL: publicRoot.appendingPathComponent("dashboard-development/roles/dev.md"))
        check(RolePresets.publicSkillPresets(in: broken) == nil, "役割定義のリンクを使わない")
        try fm.removeItem(at: profile)
        try original.write(to: profile)
        let skill = broken.appendingPathComponent("dashboard-development/SKILL.md")
        try fm.removeItem(at: skill)
        check(RolePresets.publicSkillPresets(in: broken) == nil, "1種類でも不足すれば導入しない")
        try fm.createSymbolicLink(at: skill, withDestinationURL: publicRoot.appendingPathComponent("dashboard-development/SKILL.md"))
        check(RolePresets.publicSkillPresets(in: broken) == nil, "外部の手順を指すリンクを使わない")
    } catch { check(false, "公開スキルの確認に失敗") }

    let graphic = builtIn[1].roles.first { $0.id == "graphic" }
    check(graphic?.allows(.codex) == true && graphic?.allows(.claude) == false, "グラフィックは Codex だけが担える")
    let writer = builtIn[1].roles.first { $0.id == "writer" }
    check(writer?.allows(.codex) == true && writer?.allows(.claude) == true && writer?.allows(.watcher) == false,
          "種類の指定が無い役は Claude・Codex のどちらでも担える（watcher は担えない）")
    check(builtIn[2].roles.map(\.name) == ["調査内容の分析", "調査係", "調査レビュー係", "資料作成係", "資料照合係"],
          "調査は分析・調査・調査レビュー・資料作成・資料照合の5人")
    check(builtIn[3].roles.map(\.name) == ["監視PRの管理", "コード修正", "コードレビュー", "GitHub操作"], "修正の4人")
    check(builtIn[4].roles.map(\.name) == ["コード変更箇所の分析", "指摘箇所の一覧", "レビューコメントの作成", "GitHub操作"], "レビューの4人")
    check(builtIn.map { $0.roles.map(\.recommendedKind) } == [
        [.codex, .codex, .claude, .codex],
        [.codex, .claude, .codex, .codex, .codex],
        [.codex, .codex, .codex, .claude, .codex],
        [.codex, .claude, .codex, .codex],
        [.codex, .codex, .claude, .codex],
    ], "5つの型の担当")
    check(builtIn.map { $0.roles.map(\.effort) } == [
        ["high", "medium", "medium", "high"],
        ["medium", "medium", "medium", "high", "high"],
        ["medium", "high", "high", "medium", "high"],
        ["medium", "medium", "high", "medium"],
        ["high", "high", "medium", "medium"],
    ], "5つの型の役ごとの推論量")
    check(builtIn.flatMap(\.roles).allSatisfy {
        $0.initialModel(for: .claude) == "sonnet" && $0.initialModel(for: .codex) == nil
    }, "Claude は Sonnet、Codex は選択済みのモデル")
    check(DirectSource.modelArgs(environment: [DirectSource.effortEnvironment: "invalid"]).isEmpty,
          "決まりにない推論量は渡さない")
    let previous = try? JSONDecoder().decode(StoredMember.self, from: Data(#"{"role":"a","kind":"claude","duty":"pjm","model":"opus"}"#.utf8))
    check(previous?.model == "opus" && previous?.effort == nil, "旧形式の担当はモデルを保ち、推論量を指定しない")
    check(RoleDefinition(id: "a", name: "A", duty: "x").recommendedKind == .claude
          && RoleDefinition(id: "a", name: "A", duty: "x", kinds: ["codex"]).recommendedKind == .codex,
          "おすすめが無い役は Claude（Claude が担えなければ Codex）")
    check(RoleDefinition(id: "a", name: "A", duty: "x", kinds: ["codex"], recommended: "claude").recommendedKind == .codex
          && RoleDefinition(id: "a", name: "A", duty: "x", recommended: "watcher").recommendedKind == .claude,
          "担えない・違う種類のおすすめは使わない")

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
    write("zz-trpg/preset.json", #"{"name": "TRPG 制作", "roles": [{"id": "gm", "name": "GM", "recommended": "codex"}, {"id": "artist", "name": "絵", "kinds": ["codex"]}]}"#)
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
    write("bad-recommended/preset.json", #"{"name": "おすすめが違う種類", "roles": [{"id": "a", "name": "A", "recommended": "watcher"}]}"#)
    write("bad-recommended/roles/a/AGENTS.md", "x")
    write("not-allowed-recommended/preset.json", #"{"name": "担えない種類がおすすめ", "roles": [{"id": "a", "name": "A", "kinds": ["codex"], "recommended": "claude"}]}"#)
    write("not-allowed-recommended/roles/a/AGENTS.md", "x")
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
    check(loaded.presets.map(\.id) == ["development", "murder-mystery", "research", "fix", "review", "aa-solo", "zz-trpg"],
          "合う型だけを、アプリの型のあとにフォルダの名前の順で足す（\(loaded.presets.map(\.id))）")
    let trpg = loaded.presets.first { $0.id == "zz-trpg" }
    check(trpg?.name == "TRPG 制作" && trpg?.roles.map(\.id) == ["gm", "artist"], "足した型の表示名と役は preset.json の順")
    check(trpg?.roles.first?.duty == "# GM\n進行を決める。\n", "役の説明は AGENTS.md の中身そのまま")
    check(trpg?.roles.last?.allows(.claude) == false, "足した型の種類の指定も効く")
    check(trpg?.roles.first?.effort == nil && trpg?.roles.first?.initialModel(for: .claude) == nil,
          "自分で足した型にはモデルと推論量を足さない")
    check(trpg?.roles.map(\.recommendedKind) == [.codex, .codex], "足した型のおすすめも効く")
    let skills = trpg?.roles.first?.skills ?? []
    check(skills.map(\.name) == ["draw-map", "write-rules"], "スキルは名前の順で、. で始まるものは見ない（\(skills.map(\.name))）")
    check(skills.first?.text == "---\nname: draw-map\n---\n地図を描く。", "スキルの中身は SKILL.md そのまま")
    check(skills.first?.folder == folder.appendingPathComponent("zz-trpg/roles/gm/skills/draw-map").path, "スキルのフォルダの場所を持つ")
    check(trpg?.roles.last?.skills.isEmpty == true && builtIn.allSatisfy { $0.roles.allSatisfy(\.skills.isEmpty) },
          "skills フォルダが無い役・アプリに入っている型のスキルは空")
    check(loaded.presets.first?.name == "開発", "アプリの型と同じ名前の型では、アプリの型を置き換えない")
    let expected: [RolePresets.Problem] = [.invalidPreset(folder: nil), .invalidPreset(folder: "bad-kind"), .invalidPreset(folder: "bad-recommended"),
                                            .invalidPreset(folder: "bad-skill-name"),
                                            .invalidPreset(folder: "big-agents"), .invalidPreset(folder: "big-skill"),
                                            .invalidPreset(folder: "blank-agents"), .invalidPreset(folder: "blank-skill"),
                                            .invalidPreset(folder: "broken-json"), .duplicatePreset(folder: "development"),
                                            .invalidPreset(folder: "escape"), .invalidPreset(folder: "no-agents"), .invalidPreset(folder: "no-json"),
                                            .invalidPreset(folder: "no-roles"), .invalidPreset(folder: "no-skill-md"),
                                            .invalidPreset(folder: "not-allowed-recommended"),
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

    print("== 担当の決まり（RoleLaunch）")
    guard let trpgPreset = trpg else { check(false, "足した型 zz-trpg が読めない"); return }
    let skillsFolder = folder.appendingPathComponent("zz-trpg/roles/gm/skills").path
    let team: [RoleLaunch.Member] = [(role: .a, kind: .claude, duty: "gm"), (role: .b, kind: .codex, duty: "artist"), (role: .c, kind: .codex, duty: nil)]
    let header = """
    この組の役の分担（役の型「TRPG 制作」）:
    - 役の名前 a（Claude）: GM
    - 役の名前 b（Codex）: 絵
    - 役の名前 c（Codex）: 担当なし
    """
    let claudeText = header + """

    あなたの担当は「GM」です。この担当ですること・守る決まりは、次のとおりです。
    # GM
    進行を決める。

    この担当だけが使うスキルを読み込んであります（role-zz-trpg-gm:draw-map・role-zz-trpg-gm:write-rules）。必要になったら使います。
    - スキル「draw-map」の SKILL.md のほかのファイルの場所: \(skillsFolder)/draw-map
    - スキル「write-rules」の SKILL.md のほかのファイルの場所: \(skillsFolder)/write-rules
    """
    let codexGM = header + """

    あなたの担当は「GM」です。この担当ですること・守る決まりは、次のとおりです。
    # GM
    進行を決める。

    この担当だけが使うスキルは、次のとおりです。必要になったら、その手順に従います。
    ### スキル「draw-map」（SKILL.md のほかのファイルの場所: \(skillsFolder)/draw-map）
    ---
    name: draw-map
    ---
    地図を描く。
    ### スキル「write-rules」（SKILL.md のほかのファイルの場所: \(skillsFolder)/write-rules）
    ルールを書く。
    """
    let artistText = header + "\nあなたの担当は「絵」です。この担当ですること・守る決まりは、次のとおりです。\n絵を作る。"
    let noDutyText = header + "\nあなたの担当は決まっていません。"
    check(RoleLaunch.instructions(preset: trpgPreset, team: team, role: .a, plugin: "role-zz-trpg-gm") == claudeText,
          "Claude の GM: 分担・担当の AGENTS.md・読み込んだスキルの名前とフォルダ")
    check(RoleLaunch.instructions(preset: trpgPreset, team: team, role: .a, plugin: nil) == codexGM,
          "プラグインが無いとき（Codex）は、スキルの SKILL.md の中身を名前の順に入れる")
    check(RoleLaunch.instructions(preset: trpgPreset, team: team, role: .b, plugin: nil) == artistText, "スキルが無い担当は、分担と AGENTS.md だけ")
    check(RoleLaunch.instructions(preset: trpgPreset, team: team, role: .c, plugin: nil) == noDutyText, "担当なしの人には、分担と担当なしを伝える")
    let nobody: [RoleLaunch.Member] = [(role: .a, kind: .claude, duty: nil), (role: .b, kind: .codex, duty: "missing")]
    check(RoleLaunch.instructions(preset: trpgPreset, team: nobody, role: .a, plugin: nil) == nil, "だれにも（型にある）担当が無ければ、足す文は無い")
    // 型の kinds を後から変えたときなど: Codex だけが担える「絵」を Claude が持っていても、担当なしとして扱う
    let mismatch: [RoleLaunch.Member] = [(role: .a, kind: .claude, duty: "artist"), (role: .b, kind: .codex, duty: "gm")]
    check(RoleLaunch.definition(of: mismatch[0], in: trpgPreset) == nil && RoleLaunch.definition(of: mismatch[1], in: trpgPreset)?.id == "gm",
          "その種類では担えない担当は nil、担える担当は役を返す")
    check(RoleLaunch.instructions(preset: trpgPreset, team: mismatch, role: .a, plugin: nil)
          == "この組の役の分担（役の型「TRPG 制作」）:\n- 役の名前 a（Claude）: 担当なし\n- 役の名前 b（Codex）: GM\nあなたの担当は決まっていません。",
          "担えない担当の人には、担当なしと伝える")

    let roles = base.appendingPathComponent("work/roles")
    do {
        try FileManager.default.createDirectory(at: roles.appendingPathComponent("old"), withIntermediateDirectories: true)
        let files = try RoleLaunch.prepare(in: roles, preset: trpgPreset, team: team)
        check(Set(files.keys) == [.a, .b, .c], "3人とも用意した（\(files.keys.map(\.rawValue).sorted())）")
        check(!FileManager.default.fileExists(atPath: roles.appendingPathComponent("old").path), "前に用意したものは消して作り直す")
        func read(_ url: URL?) -> String? { url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
        check(read(files[.a]?.instructions) == claudeText && read(files[.b]?.instructions) == artistText && read(files[.c]?.instructions) == noDutyText,
              "1人ずつの文のファイルの中身")
        let plugin = roles.appendingPathComponent("plugin-a")
        // URL どうしでは比べない（macOS では、フォルダがあるときに作った URL の末尾に / が付き、同じ場所でも == が false になることがある）
        check(files[.a]?.plugin?.path == plugin.path && files[.b]?.plugin == nil && files[.c]?.plugin == nil, "プラグインはスキルがある担当の Claude だけ")
        check(read(plugin.appendingPathComponent(".claude-plugin/plugin.json")) == #"{"name":"role-zz-trpg-gm"}"#, "プラグインの名前は role-<型>-<役>")
        check(read(plugin.appendingPathComponent("skills/draw-map/SKILL.md")) == "---\nname: draw-map\n---\n地図を描く。"
              && read(plugin.appendingPathComponent("skills/write-rules/SKILL.md")) == "ルールを書く。", "プラグインのスキルは、読んだ SKILL.md の中身")
        let pluginItems = (FileManager.default.enumerator(atPath: plugin.path)?.allObjects as? [String] ?? []).sorted()
        check(pluginItems == [".claude-plugin", ".claude-plugin/plugin.json", "skills", "skills/draw-map", "skills/draw-map/SKILL.md",
                              "skills/write-rules", "skills/write-rules/SKILL.md"],
              "プラグインには SKILL.md だけを書き、ほかのファイル（template.txt）は写さない（\(pluginItems)）")
        let env = [DirectSource.agentEnvironment: "a", DirectSource.teamEnvironment: "a:claude,b:codex,c:codex",
                   DirectSource.roleInstructionsEnvironment: files[.a]!.instructions.path, DirectSource.rolePluginEnvironment: plugin.path]
        let rule = DirectSource.teamInstructions(role: .a, team: [(role: .a, kind: .claude), (role: .b, kind: .codex), (role: .c, kind: .codex)])
        let planRule = DirectSource.planInstructions(environment: env)
        let tagRule = DirectSource.tagInstructions(environment: env)
        let roadmapRule = DirectSource.roadmapInstructions(environment: env)
        let questionRule = "利用者の判断や入力が必要なときは、通常モードでも必ず AskUserQuestion を使う。決めてほしいこと、選択肢と影響を短く示し、自由入力も受け付ける。文章だけの問いかけや実行許可で代用しない。回答に依存する作業は回答まで止める。取消・中断・無回答を同意とみなさず、決定済みのことは聞き直さない。"
        let common = [rule, planRule, tagRule, DirectSource.watchInstructions, roadmapRule, DirectSource.guidelineInstructions, questionRule]
            .joined(separator: "\n\n")
        check(DirectSource.guidelineInstructions.contains("「調査 → 方針の確認 → 実装 → 検証」") && DirectSource.guidelineInstructions.contains("2回失敗したら")
              && DirectSource.guidelineInstructions.contains("実装を動かした結果を期待結果にしない") && DirectSource.guidelineInstructions.contains("本番環境の操作")
              && !DirectSource.guidelineInstructions.contains("AskUserQuestion") && !DirectSource.guidelineInstructions.contains("request_user_input"),
              "全員に AI で作業するときの決まり（調査からの順・2回で止める・動かして完了・期待結果は仕様から・本番は触らない）を渡す")
        check(DirectSource.launchInstructions(environment: env, kind: .claude)
              == common + "\n\n" + claudeText + "\n\n" + DirectSource.deliverInstructions,
              "送り方・予定・工数のタグ・計画・質問のあとに担当の決まり、最後に成果物の渡し方")
        check(tagRule.contains("bash ~/.claude/agent-dashboard/scripts/tag.sh a \"<機能の名前>\"") && tagRule.contains("`tag.sh a`"),
              "工数のタグのつけ方に、自分の役の名前（a）で tag.sh の形がある")
        check(planRule.contains("bash ~/.claude/agent-dashboard/scripts/plan.sh a \"<命令1>\" \"<命令2>\" ...") && planRule.contains("`plan.sh a`"),
              "予定の命令の見せ方に、自分の役の名前（a）で plan.sh の形がある")
        check(DirectSource.deliverInstructions.contains("bash ~/.claude/agent-dashboard/scripts/deliver.sh <ファイルの場所> \"<ひとこと>\"")
              && DirectSource.deliverInstructions.contains(".html・.htm・.swift"), "成果物の渡し方に、deliver.sh の形と渡せる種類がある")
        check(DirectSource.pluginArgs(environment: env) == ["--plugin-dir", plugin.path], "Claude には --plugin-dir でプラグインを渡す")
        var plain = env
        plain[DirectSource.roleInstructionsEnvironment] = nil
        plain[DirectSource.rolePluginEnvironment] = nil
        check(DirectSource.launchInstructions(environment: plain, kind: .claude) == common
              && DirectSource.pluginArgs(environment: plain).isEmpty,
              "担当なしでも質問の手順を渡し、--plugin-dir は渡さない")
        let cleared = try RoleLaunch.prepare(in: roles, preset: nil, team: team)
        check(cleared.isEmpty && !FileManager.default.fileExists(atPath: roles.path), "役の型が無ければ、用意したものを消すだけ")
    } catch { check(false, "担当の決まりを用意できなかった（\(error)）") }
}

func roleSettingsProbe(base: URL, folder: URL, factory: DirectSource.Factory) async {
    print("== 調査の5人の起動指定と再開")
    let store = PairStore(url: base.appendingPathComponent("research.json"))
    let source = DirectSource(store: store, factory: factory, workRoot: base.appendingPathComponent("research"),
                              board: nil, presetsFolder: base.appendingPathComponent("presets"))
    let hub = PairHub(sources: [source])
    let preset = RolePresets.builtIn[2]
    do {
        let id = try await hub.createDirectPair(name: "調査", folder: folder, members: preset.roles.map(\.recommendedKind),
                                                preset: preset.id, duties: preset.roles.map(\.id))
        let saved = try store.load().first?.resolvedMembers ?? []
        check(saved.map(\.model) == [nil, nil, nil, "sonnet", nil] && saved.map(\.effort) == preset.roles.map(\.effort),
              "調査の担当ごとにモデルと推論量を保存")
        let expected = ["codex/medium", "codex/high", "codex/high", "sonnet/medium", "codex/high"]
        for round in 1...2 {
            if round == 2 { try await hub.openDirectPair(id) }
            let ready = await until(10) {
                let members = await hub.snapshot().pairs.first?.members ?? []
                return members.count == 5 && members.allSatisfy { $0.connection == .connected }
            }
            check(ready, "調査の5人がつながる（\(round)回目）")
            let members = await hub.snapshot().pairs.first?.members ?? []
            check(members.map(\.duty) == preset.roles.map(\.name), "5人に正しい担当が付く")
            for (member, value) in zip(members, expected) {
                let before = await hub.history(pairId: id).count
                try await hub.send("role-settings", to: member.target)
                check(await until(5) {
                    await hub.history(pairId: id).dropFirst(before).contains { $0.from != .user && $0.text == value }
                }, "\(member.target.role ?? "?") が \(value) を受け取る（\(round)回目）")
            }
            try await hub.closeDirectPair(id)
        }
    } catch { check(false, "調査の5人の起動指定: \(error)") }
}

func memberAccessProbe(base: URL, folder: URL, factory: DirectSource.Factory, mockCodex: String) async {
    print("== 担当だけの承認方法")
    func make(_ name: String, confirm: Bool, supported: Bool) -> PairHub {
        var f = factory
        f.supportsDelegation = { _ in supported }
        f.authenticateFullAccess = { _ in confirm }
        f.autoAllowReadOnly = true
        let root = base.appendingPathComponent(name)
        return PairHub(sources: [DirectSource(store: PairStore(url: root.appendingPathComponent("pairs.json")),
                                              factory: f, workRoot: root, board: nil)])
    }
    let hub = make("access", confirm: true, supported: true)
    func member(_ role: String, in source: PairHub) async -> MemberState? {
        await source.snapshot().pairs.first?.members.first { $0.target.role == role }
    }
    func ready(_ source: PairHub, supported: Bool) async -> Bool {
        await until(12) {
            let members = await source.snapshot().pairs.first?.members ?? []
            return members.count == 2 && members.allSatisfy {
                $0.status == .idle && $0.connection == .connected && $0.supportsDelegation == supported
            }
        }
    }
    do {
        let denied = make("unsupported", confirm: false, supported: false)
        do {
            _ = try await denied.createDirectPair(name: "unsupported", folder: folder, members: [.claude, .codex],
                                                   preset: nil, duties: [], defaultAccess: .delegated)
            check(false, "非対応の組に代行を指定できてしまった")
        } catch {
            check(await denied.snapshot().pairs.isEmpty, "代行に非対応なら組を登録しない")
        }
        let deniedID = try await denied.createDirectPair(name: "unsupported", folder: folder)
        guard await ready(denied, supported: false), let t = await member("b", in: denied)?.target else { throw PairHubError.notFound }
        for access in [MemberAccess.delegated, .full] {
            do { try await denied.setDirectAccess(t, access: access); check(false, "非対応・本人確認の取消を受けてしまった") }
            catch { check(await member("b", in: denied)?.target == t, "非対応・本人確認の取消なら元のつなぎを維持") }
        }
        try await denied.removeDirectPair(deniedID)

        var unsupported = factory
        unsupported.supportsDelegation = { _ in true }
        unsupported.codex = { CodexConnection(executable: mockCodex, environment: $0.merging(["MOCK_REJECT_DELEGATION": "1"]) { $1 }) }
        let root = base.appendingPathComponent("rejected")
        let rejecting = PairHub(sources: [DirectSource(store: PairStore(url: root.appendingPathComponent("pairs.json")),
                                                      factory: unsupported, workRoot: root, board: nil)])
        let otherID = try await rejecting.createDirectPair(name: "rejected", folder: folder)
        guard await ready(rejecting, supported: true), let first = await member("b", in: rejecting) else { throw PairHubError.notFound }
        try await rejecting.setDirectAccess(first.target, access: .delegated)
        check(await until(10) {
            guard let b = await member("b", in: rejecting) else { return false }
            return b.connection != .connected && b.connection != .connecting && b.access == nil
        }, "代行が有効にならなければ接続を止める")
        try await rejecting.openDirectPair(otherID)
        check(await until(10) {
            guard let b = await member("b", in: rejecting) else { return false }
            return b.connection == .connected && !b.supportsDelegation
        }, "代行が非対応の担当は選択不可")
        try await rejecting.removeDirectPair(otherID)

        let defaults = make("defaults", confirm: true, supported: true)
        let defaultsID = try await defaults.createDirectPair(name: "defaults", folder: folder, members: [.claude, .codex],
                                                              preset: nil, duties: [], defaultAccess: .delegated)
        guard await ready(defaults, supported: true) else { throw PairHubError.notFound }
        for (role, expected) in [("a", "auto"), ("b", "workspace-write/on-request/auto_review")] {
            guard let current = await member(role, in: defaults) else { throw PairHubError.notFound }
            check(current.access == .delegated && current.defaultAccess == .delegated, "\(role) に組の代行を適用")
            try await defaults.send("access-settings", to: current.target)
            check(await until(10) {
                await defaults.history(pairId: defaultsID).contains { $0.from != .user && $0.text == expected }
            }, "\(role) に作成時から代行を渡す")
            guard await ready(defaults, supported: true) else { throw PairHubError.notFound }
        }
        guard let firstA = await member("a", in: defaults) else { throw PairHubError.notFound }
        try await defaults.setDirectAccess(firstA.target, access: .ask)
        guard await ready(defaults, supported: true), let changed = await member("a", in: defaults) else { throw PairHubError.notFound }
        check(changed.access == .ask && changed.defaultAccess == .delegated, "個別指定で組の既定は変えない")
        check(await member("b", in: defaults)?.access == .delegated, "個別指定で相方の承認方法は変えない")
        try await defaults.setDirectAccess(changed.target, access: nil)
        guard await ready(defaults, supported: true), let restored = await member("a", in: defaults) else { throw PairHubError.notFound }
        check(restored.access == .delegated, "組の既定の代行に戻す")
        try await defaults.setDirectAccess(restored.target, access: .full)
        guard await ready(defaults, supported: true) else { throw PairHubError.notFound }
        check(await member("a", in: defaults)?.access == .full, "本人確認後に個別のフルアクセスを適用")
        try await defaults.closeDirectPair(defaultsID)
        let reopened = make("defaults", confirm: false, supported: true)
        try await reopened.openDirectPair(defaultsID)
        guard await ready(reopened, supported: true) else { throw PairHubError.notFound }
        check(await reopened.snapshot().pairs.first?.members.map(\.access) == [.delegated, .delegated],
              "保存から読み直すとフルアクセスは残らず全員が組の既定に戻る")
        try await reopened.closeDirectPair(defaultsID)
        let unavailable = make("defaults", confirm: false, supported: false)
        try await unavailable.openDirectPair(defaultsID)
        guard await ready(unavailable, supported: false) else { throw PairHubError.notFound }
        check(await unavailable.snapshot().pairs.first?.members.map(\.access) == [.ask, .ask],
              "再接続時に代行が使えなければ本人に確認する")
        try await unavailable.removeDirectPair(defaultsID)
        let manual = make("manual", confirm: false, supported: false)
        let manualID = try await manual.createDirectPair(name: "manual", folder: folder, members: [.claude, .codex],
                                                        preset: nil, duties: [], defaultAccess: .ask)
        guard await ready(manual, supported: false) else { throw PairHubError.notFound }
        check(await manual.snapshot().pairs.first?.members.map(\.access) == [.ask, .ask], "全員に承認を求める設定で作成")
        try await manual.removeDirectPair(manualID)

        let id = try await hub.createDirectPair(name: "access", folder: folder)
        guard await ready(hub, supported: true) else { throw PairHubError.notFound }
        for (mode, claude, codex) in [(MemberAccess.ask, "default", "workspace-write/on-request/user"),
                                      (.delegated, "auto", "workspace-write/on-request/auto_review"),
                                      (.full, "bypassPermissions", "danger-full-access/never/user")] {
            for (role, other, expected) in [("a", "b", claude), ("b", "a", codex)] {
                guard let before = await member(role, in: hub), let partner = await member(other, in: hub) else { throw PairHubError.notFound }
                try await hub.setDirectAccess(before.target, access: mode)
                guard await ready(hub, supported: true), let after = await member(role, in: hub) else { throw PairHubError.notFound }
                check(after.access == mode && after.target.generation != before.target.generation, "\(role) の承認方法を変更")
                check(await member(other, in: hub)?.target == partner.target, "相方の接続を変えない")
                do { try await hub.setDirectAccess(before.target, access: .full); check(false, "古い宛先を受けてしまった") }
                catch { check(error as? PairHubError == .staleTarget, "古い宛先は断る") }
                let count = await hub.history(pairId: id).count
                try await hub.send("access-settings", to: after.target)
                check(await until(10) {
                    await hub.history(pairId: id).dropFirst(count).contains { $0.from != .user && $0.text == expected }
                }, "\(role) で実際に受けた起動指定を照合（\(mode.rawValue)）")
                guard await ready(hub, supported: true) else { throw PairHubError.notFound }
            }
            if mode == .delegated {
                guard let b = await member("b", in: hub) else { throw PairHubError.notFound }
                try await hub.setDirectAccess(b.target, access: nil)
                guard await ready(hub, supported: true) else { throw PairHubError.notFound }
                check(await member("b", in: hub)?.access == nil, "組の設定に戻す")
                check(await member("a", in: hub)?.access == .delegated, "相方の個別設定は維持")
            }
            if mode == .ask {
                guard let a = await member("a", in: hub) else { throw PairHubError.notFound }
                try await hub.send("permission-settings", to: a.target)
                guard await until(8, { await member("a", in: hub)?.pending.count == 1 }),
                      let pending = await member("a", in: hub)?.pending.first else { throw PairHubError.changedQuestion }
                check(pending.workspaceRule == nil, "人の承認なら自動許可せず、組への許可登録も出さない")
                do { try await hub.setDirectAccess(pending.key.target, access: .full); check(false, "答え待ちに切り替えた") }
                catch { check(error as? PairHubError == .changedStatus, "答え待ちの切り替えを断る") }
                try await hub.decide(pending.key, allow: false)
                guard await ready(hub, supported: true) else { throw PairHubError.notFound }
            }
        }
        try await hub.openDirectPair(id)
        guard await ready(hub, supported: true) else { throw PairHubError.notFound }
        check(await hub.snapshot().pairs.first?.members.allSatisfy { $0.access == nil } == true, "つなぎ直すと両方ともフルアクセス解除")
        try await hub.removeDirectPair(id)
    } catch { check(false, "担当別の承認方法の検査に失敗（\(error)）") }
}
