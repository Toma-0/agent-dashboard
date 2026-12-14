import Foundation

/// 起動時は a〜e の順。起動後に手で動かした順番はその組の中だけで使う。
public enum PaneOrder {
    public static func arrange(members: [(role: String, kind: AgentKind)], saved: [String]?, codexFirst _: Bool) -> [String] {
        let defaultOrder = members.map(\.role).sorted()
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
