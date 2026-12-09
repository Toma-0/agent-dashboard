import Foundation
import DashboardCore

// 試し用: 役の型（RolePresets）の読み取りの試し。Claude・Codex・GitHub は使わない（利用枠を使わない）。
// --role-presets-probe
// 設定ファイルは一時フォルダに作る（ユーザーさんの role-presets.json には触らない）。合否の表示と終わりは main.swift で行う
func rolePresetsProbe() {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("role-presets-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let url = base.appendingPathComponent("role-presets.json")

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

    print("== ファイルが無いとき")
    let none = RolePresets.load(url: url)
    check(none.presets == builtIn && none.problems.isEmpty, "アプリに入っている型だけで、知らせは無い")

    print("== 読めないファイル")
    try? Data("{ 壊れた".utf8).write(to: url)
    let broken = RolePresets.load(url: url)
    check(broken.presets == builtIn && broken.problems == [.unreadableFile], "アプリに入っている型だけで、読めないと知らせる")
    check((try? Data(contentsOf: url)) == Data("{ 壊れた".utf8), "読めないファイルには触らない")

    print("== 足した型")
    let json = """
    [
      {"id": "trpg", "name": "TRPG 制作", "roles": [
        {"id": "gm", "name": "GM", "duty": "進行を決める。"},
        {"id": "artist", "name": "絵", "duty": "絵を作る。", "kinds": ["codex"]}
      ]},
      {"id": "Bad Name", "name": "名前の形が違う", "roles": [{"id": "a", "name": "A", "duty": "x"}]},
      {"id": "development", "name": "アプリの型と同じ名前", "roles": [{"id": "a", "name": "A", "duty": "x"}]},
      {"id": "no-roles", "name": "役が無い", "roles": []},
      {"id": "same-role", "name": "役の名前が重なる", "roles": [{"id": "a", "name": "A", "duty": "x"}, {"id": "a", "name": "B", "duty": "y"}]},
      {"id": "blank-duty", "name": "説明が空", "roles": [{"id": "a", "name": "A", "duty": "  "}]},
      {"id": "bad-kind", "name": "種類が違う", "roles": [{"id": "a", "name": "A", "duty": "x", "kinds": ["watcher"]}]},
      {"id": "empty-kind", "name": "種類が空", "roles": [{"id": "a", "name": "A", "duty": "x", "kinds": []}]},
      {"id": "trpg", "name": "前に足した型と同じ名前", "roles": [{"id": "a", "name": "A", "duty": "x"}]},
      {"id": "no-duty", "name": "説明の欄が無い", "roles": [{"id": "a", "name": "A"}]},
      {"id": "wrong-type", "name": "役の形が違う", "roles": "a"},
      "型でない",
      {"id": "after-broken", "name": "読めない型のあと", "roles": [{"id": "a", "name": "A", "duty": "x"}]}
    ]
    """
    try? Data(json.utf8).write(to: url)
    let loaded = RolePresets.load(url: url)
    check(loaded.presets.map(\.id) == ["development", "murder-mystery", "trpg", "after-broken"],
          "合う型だけを、アプリの型のあとに足す。読めない型があっても、ほかの型は使う（\(loaded.presets.map(\.id))）")
    let trpg = loaded.presets.first { $0.id == "trpg" }
    check(trpg?.roles.map(\.id) == ["gm", "artist"], "足した型の役は書いた順")
    check(trpg?.roles.last?.allows(.claude) == false, "足した型の種類の指定も効く")
    check(loaded.presets.first?.name == "開発", "アプリの型と同じ名前の型では、アプリの型を置き換えない")
    let expected: [RolePresets.Problem] = [.invalidPreset(index: 2), .duplicatePreset(index: 3), .invalidPreset(index: 4),
                                            .invalidPreset(index: 5), .invalidPreset(index: 6), .invalidPreset(index: 7),
                                            .invalidPreset(index: 8), .duplicatePreset(index: 9), .invalidPreset(index: 10),
                                            .invalidPreset(index: 11), .invalidPreset(index: 12)]
    check(loaded.problems == expected, "合わない型・読めない型・重なる型を、番号つきで知らせる（\(loaded.problems.count) 件）")

    print("== 配列でないファイル")
    try? Data(#"{"id": "trpg"}"#.utf8).write(to: url)
    let notArray = RolePresets.load(url: url)
    check(notArray.presets == builtIn && notArray.problems == [.unreadableFile], "型の並びでないファイルは、読めないと知らせる")
    check(loaded.problems.allSatisfy { !$0.description.contains("Bad Name") }, "知らせの文にファイルの中身を含めない")

    print("== 名前の形")
    check(RolePresets.isValidName("a") && RolePresets.isValidName("murder-mystery") && RolePresets.isValidName("dev2"), "英小文字で始まる英小文字・数字・ハイフンは受ける")
    check(!RolePresets.isValidName("") && !RolePresets.isValidName("2dev") && !RolePresets.isValidName("-a")
          && !RolePresets.isValidName("Dev") && !RolePresets.isValidName("a b") && !RolePresets.isValidName("a;b")
          && !RolePresets.isValidName("ｐｊｍ"), "空・数字やハイフンで始まる・大文字・空白・記号・全角は断る")
    check(RolePresets.isValidName(String(repeating: "a", count: 32)) && !RolePresets.isValidName(String(repeating: "a", count: 33)),
          "32 文字までは受け、33 文字は断る")
}
