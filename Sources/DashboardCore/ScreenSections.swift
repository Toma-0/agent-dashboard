import Foundation

/// 画面の末尾を4つに分けたもの。どの部分も空の行は除く。
/// cmux から読めるのは色の無い文字だけなので、目印の文字で見分ける（見分けられないときは chat に入れる）。
public struct ScreenSections: Equatable, Sendable {
    /// 発言や道具の実行の様子
    public var chat: [String]
    /// 入力欄のすぐ上の、いまの状態の行（例: 「✻ Baked for 5s · done 19:46」「• Working (9s • esc to interrupt)」）
    public var status: [String]
    /// 入力欄。確認の画面（許可・選択肢）が開いているときは、その画面
    public var input: [String]
    /// 入力欄より下（使用率・モード・操作の案内など）
    public var other: [String]
    /// input が確認の画面のとき true
    public var isDialog: Bool

    public static let empty = ScreenSections(chat: [], status: [], input: [], other: [], isDialog: false)

    public static func parse(kind: AgentKind, rawLines: [String]) -> ScreenSections {
        switch kind {
        case .claude: return parseClaude(rawLines)
        case .codex: return parseCodex(rawLines)
        case .watcher: return ScreenSections(chat: kept(rawLines[...]), status: [], input: [], other: [], isDialog: false)
        }
    }

    // MARK: - Claude
    // 並び（実画面で確かめたもの）:
    //   発言 … / 「✻ Baked for 5s · done 19:46」など / ─── / ❯ 入力 / ─── / 使用率・モードの行

    static let claudeSpinners: [Character] = ["✻", "✽", "✶", "✳", "✢", "·", "*"]

    static func parseClaude(_ lines: [String]) -> ScreenSections {
        let rules = lines.indices.filter { isRule(lines[$0]) }
        // 入力欄: 2本の線にはさまれ、「❯」で始まる行がある所（下から探す）
        for (top, bottom) in zip(rules, rules.dropFirst()).reversed() {
            let box = lines[(top + 1)..<bottom]
            guard let first = box.first(where: { !isBlank($0) }), first.hasPrefix("❯") else { continue }
            let statusStart = claudeStatusStart(lines, before: top)
            return ScreenSections(
                chat: kept(lines[..<(statusStart ?? top)]),
                status: statusStart.map { kept(lines[$0..<top]) } ?? [],
                input: kept(box),
                other: kept(lines[(bottom + 1)...]),
                isDialog: box.contains(where: isOption))
        }
        // 入力欄が無い: 確認の画面（「Do you want to proceed?」/「❯ 1. Yes」など）が開いているとき。
        // 選択肢の行が画面の下の方にあれば確認の画面と見て、その上のいちばん近い区切りの線（─ か点線）より下を、その画面にする。
        // 区切りが見つからないときは、選択肢の12行上から。
        if let option = lines.lastIndex(where: isOption), lines.count - option <= 8 {
            let ruleAbove = (0..<option).last { isRule(lines[$0]) || isDashedRule(lines[$0]) }
            let start = ruleAbove.map { $0 + 1 } ?? max(0, option - 12)
            return ScreenSections(chat: kept(lines[..<(ruleAbove ?? start)]), status: [], input: kept(lines[start...]),
                                  other: [], isDialog: true)
        }
        return ScreenSections(chat: kept(lines[...]), status: [], input: [], other: [], isDialog: false)
    }

    /// 線の上にある、回る印で始まる状態の行（その下に続く行も含める）。見つからなければ nil
    static func claudeStatusStart(_ lines: [String], before top: Int) -> Int? {
        var index = top - 1
        var seen = 0
        while index >= 0, seen < 8 {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if let mark = line.first, claudeSpinners.contains(mark), line.dropFirst().hasPrefix(" "),
               line.contains("…") || line.contains(" for ") {
                return index
            }
            if !line.isEmpty { seen += 1 }
            index -= 1
        }
        return nil
    }

    // MARK: - Codex
    // 並び（実画面で確かめたもの）:
    //   発言 … / 「• Working (9s • esc to interrupt)」など / › 入力 / （空の行） / モデル名・操作の案内
    // 確認の画面: 「Would you like to run the following command?」… / › 1. Yes, proceed (y) … / Press enter to confirm or esc to cancel

    static let codexDialogHeads = ["Would you like", "Do you want", "Allow "]
    static let codexDialogHint = "Press enter to confirm"

    static func parseCodex(_ lines: [String]) -> ScreenSections {
        guard let prompt = lines.lastIndex(where: { $0.hasPrefix("›") }) else {
            return ScreenSections(chat: kept(lines[...]), status: [], input: [], other: [], isDialog: false)
        }
        if isOption(lines[prompt]) {
            // 確認の画面: 選択肢の「1.」から上へ、見出しの行を探す
            let firstOption = (0...prompt).reversed().first { isFirstOption(lines[$0]) } ?? prompt
            let head = (max(0, firstOption - 40)..<firstOption).reversed().first { index in
                let line = lines[index].trimmingCharacters(in: .whitespaces)
                return codexDialogHeads.contains(where: line.hasPrefix)
            } ?? firstOption
            let rest = lines[head...]
            return ScreenSections(
                chat: kept(lines[..<head]), status: [],
                input: kept(rest).filter { !$0.contains(codexDialogHint) },
                other: kept(rest).filter { $0.contains(codexDialogHint) },
                isDialog: true)
        }
        // 入力欄は「›」の行から、次の空の行の手前まで
        let end = lines[(prompt + 1)...].firstIndex(where: isBlank) ?? lines.endIndex
        let statusStart = codexStatusStart(lines, before: prompt)
        return ScreenSections(
            chat: kept(lines[..<(statusStart ?? prompt)]),
            status: statusStart.map { kept(lines[$0..<prompt]) } ?? [],
            input: kept(lines[prompt..<end]),
            other: kept(lines[end...]),
            isDialog: false)
    }

    /// 入力欄のすぐ上の状態の行（「└」で続く行も含める）。見つからなければ nil
    static func codexStatusStart(_ lines: [String], before prompt: Int) -> Int? {
        var index = prompt - 1
        while index >= 0, isBlank(lines[index]) { index -= 1 }
        while index >= 0, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("└") { index -= 1 }
        guard index >= 0 else { return nil }
        let line = lines[index].trimmingCharacters(in: .whitespaces)
        let isStatus = line.contains("esc to interrupt")
            || ["▸", "•", "◦", "─"].contains { line.hasPrefix("\($0) Worked for") }
        return isStatus ? index : nil
    }

    // MARK: - 小さな道具

    static func isBlank(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).isEmpty }

    static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 10 && trimmed.allSatisfy { $0 == "─" }
    }

    /// 確認の画面の上の点線（文字の種類は未確認なので、横線に使われる文字をまとめて見る）
    static func isDashedRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 10 && trimmed.allSatisfy { "─━╌╍┄┅┈┉-╴╶".contains($0) }
    }

    /// 選択肢の行（例: 「❯ 1. Yes」「› 2. No」）
    static func isOption(_ line: String) -> Bool {
        line.range(of: #"^\s*[❯›]\s*\d+\."#, options: .regularExpression) != nil
    }

    static func isFirstOption(_ line: String) -> Bool {
        line.range(of: #"^\s*[❯›]?\s*1\."#, options: .regularExpression) != nil
    }

    static func kept(_ lines: ArraySlice<String>) -> [String] {
        lines.filter { !isBlank($0) }
    }
}
