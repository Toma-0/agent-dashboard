import Foundation

/// 直接のワークスペースの、会話のペインの並び（#117）。ユーザーさんが役（a〜e）を好きな順に並べ替え、ワークスペースごとに覚える。
/// 覚えた並びが無いワークスペースは、前の「左右の入れ替え」の値（Codex を左にするか）で種類ごとにまとめ、同じ種類の中は役の順に並べる
public enum PaneOrder {
    /// 今いる人を並べた役の順を返す。覚えた並びにある役はその順に置き、覚えた並びに無い役（あとから増えた人）は、
    /// 既定の並び（種類の順 → 役の順）で後ろに足す。覚えた並びにあって今いない役は捨てる
    public static func arrange(members: [(role: String, kind: AgentKind)], saved: [String]?, codexFirst: Bool) -> [String] {
        let kinds: [AgentKind] = codexFirst ? [.codex, .claude] : [.claude, .codex]
        let defaultOrder = kinds.flatMap { kind in members.filter { $0.kind == kind }.map(\.role) }
            + members.filter { !kinds.contains($0.kind) }.map(\.role)
        let present = Set(members.map(\.role))
        var order: [String] = []
        for role in saved ?? [] where present.contains(role) && !order.contains(role) { order.append(role) }
        for role in defaultOrder where !order.contains(role) { order.append(role) }
        return order
    }

    /// 役を offset だけ動かした並び（-1 で左へ、1 で右へ）。端より外には動かさない。並びに無い役なら元のまま
    public static func moved(_ order: [String], role: String, by offset: Int) -> [String] {
        guard let index = order.firstIndex(of: role) else { return order }
        let target = min(max(index + offset, 0), order.count - 1)
        guard target != index else { return order }
        var next = order
        next.remove(at: index)
        next.insert(role, at: target)
        return next
    }

    /// 覚えた並びを読む（ワークスペースの ID → 役の順）。読めないときは空
    public static func decode(_ data: Data) -> [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
    }

    /// 覚えた並びを書く形にする
    public static func encode(_ orders: [String: [String]]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(orders)) ?? Data()
    }
}
