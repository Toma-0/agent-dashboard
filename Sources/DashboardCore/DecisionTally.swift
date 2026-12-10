import Foundation

/// 今日、持ち主が許可・拒否を押した数と、その判断のあとに作業が進んだ段階の数（#131）。
/// 押した瞬間の演出の「今日 N 回目」と、今日の貢献カードに出す。
/// 許可と拒否は同じ1回に数える（許可を拒否より得にしない。許可をあおらない）。
/// 日の区切りはその Mac の暦（Calendar.current）。前の日の数は残さない
public struct DecisionTally: Codable, Equatable, Sendable {
    /// 数えた日（yyyy-MM-dd）
    public let day: String
    /// 判断した数
    public let count: Int
    /// 判断のあとに進んだ段階の数（AI が書いた「済んだ数」が増えた分）
    public let steps: Int

    public init(day: String, count: Int, steps: Int = 0) {
        self.day = day
        self.count = count
        self.steps = steps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        count = try c.decode(Int.self, forKey: .count)
        steps = try c.decodeIfPresent(Int.self, forKey: .steps) ?? 0
    }

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// その日の数（数えた日が違えば 0）
    public func count(on date: Date, calendar: Calendar = .current) -> Int {
        day == Self.dayKey(date, calendar: calendar) ? count : 0
    }

    /// その日の進んだ段階の数（数えた日が違えば 0）
    public func steps(on date: Date, calendar: Calendar = .current) -> Int {
        day == Self.dayKey(date, calendar: calendar) ? steps : 0
    }

    /// 判断を1回足したもの。日が変わっていれば 0 から数え直す
    public func adding(at date: Date, calendar: Calendar = .current) -> DecisionTally {
        let key = Self.dayKey(date, calendar: calendar)
        return key == day ? DecisionTally(day: key, count: count + 1, steps: steps) : DecisionTally(day: key, count: 1)
    }

    /// 進んだ段階を足したもの（0 以下は足さない）。日が変わっていれば 0 から数え直す
    public func addingSteps(_ n: Int, at date: Date, calendar: Calendar = .current) -> DecisionTally {
        let key = Self.dayKey(date, calendar: calendar)
        let base = key == day ? self : DecisionTally(day: key, count: 0)
        return DecisionTally(day: key, count: base.count, steps: base.steps + max(0, n))
    }

    /// 進み具合（済んだ数）が増えた分。減った・消えたときは 0。はじめて書かれたときは、その済んだ数
    public static func advanced(from old: TaskProgress?, to new: TaskProgress?) -> Int {
        guard let new else { return 0 }
        guard let old else { return new.done }
        return max(0, new.done - old.done)
    }
}
