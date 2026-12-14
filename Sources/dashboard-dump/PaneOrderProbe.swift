import Foundation
import DashboardCore

// 試し用: 会話のペインの並び（PaneOrder、#117）。画面も子も動かさない。出すのは合否だけ。合否の表示と終わりは main.swift で行う
// --pane-order-probe
func paneOrderProbe() {
    let team: [(role: String, kind: AgentKind)] = [(role: "a", kind: .claude), (role: "b", kind: .codex),
                                                   (role: "c", kind: .claude), (role: "d", kind: .codex)]

    print("== 起動時の役順")
    check(PaneOrder.arrange(members: Array((team + [(role: "e", kind: .claude)]).reversed()), saved: nil,
                            codexFirst: true) == ["a", "b", "c", "d", "e"], "種類や登録順によらず5人を役の順に並べる")
    check(PaneOrder.arrange(members: team, saved: nil, codexFirst: false) == ["a", "b", "c", "d"], "起動時は役の順")
    check(PaneOrder.arrange(members: team, saved: nil, codexFirst: true) == ["a", "b", "c", "d"], "以前の左右設定によらず役の順")
    check(PaneOrder.arrange(members: team, saved: [], codexFirst: false) == ["a", "b", "c", "d"], "空の並びは無いのと同じ")

    print("== 覚えた並びがあるとき")
    check(PaneOrder.arrange(members: team, saved: ["d", "a", "b", "c"], codexFirst: false) == ["d", "a", "b", "c"],
          "覚えた順のまま（種類で分けない）")
    check(PaneOrder.arrange(members: team, saved: ["d", "a", "b", "c"], codexFirst: true) == ["d", "a", "b", "c"],
          "覚えた並びは左右の入れ替えの値より先")
    check(PaneOrder.arrange(members: team, saved: ["c", "a"], codexFirst: false) == ["c", "a", "b", "d"],
          "覚えた並びに無い人は、既定の順で後ろに足す")
    check(PaneOrder.arrange(members: Array(team.prefix(2)), saved: ["d", "b", "c", "a"], codexFirst: false) == ["b", "a"],
          "今いない役は捨てる")
    check(PaneOrder.arrange(members: team, saved: ["b", "b", "x", "a"], codexFirst: false) == ["b", "a", "c", "d"],
          "重なり・知らない役は捨てる")

    print("== 動かす")
    let order = ["a", "b", "c", "d"]
    check(PaneOrder.moved(order, role: "c", by: -1) == ["a", "c", "b", "d"], "c を左へ")
    check(PaneOrder.moved(order, role: "a", by: 1) == ["b", "a", "c", "d"], "a を右へ")
    check(PaneOrder.moved(order, role: "a", by: -1) == order, "左端より左へは動かない")
    check(PaneOrder.moved(order, role: "d", by: 1) == order, "右端より右へは動かない")
    check(PaneOrder.moved(order, role: "x", by: 1) == order, "並びに無い役は元のまま")

    print("== 覚える形")
    let orders = ["p1": ["b", "a"], "p2": ["c", "a", "b"]]
    check(PaneOrder.decode(PaneOrder.encode(orders)) == orders, "書いて読むと同じ")
    check(PaneOrder.decode(Data()).isEmpty, "空のときは空")
    check(PaneOrder.decode(Data("not json".utf8)).isEmpty, "読めないときは空")
}
