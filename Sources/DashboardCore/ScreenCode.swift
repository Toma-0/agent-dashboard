import Foundation

/// 画面の末尾の行から、``` で囲まれたコードを見つける（#126）。
/// 画面の行は DirectSource.addScreen の形（1行目は「印 + 空白」、2行目からは「  」の字下げ）。
/// 印の行（字下げの無い行）で、まとまりが変わる。閉じないまま次のまとまりになったコードは、そこで終わる。
/// 先頭の、印の行より前の字下げの行（上限で切れたまとまりの続き）は、コードとして読まない
public enum ScreenCode {
    public enum Row: Equatable {
        case plain
        /// 開きの ```（block は blocks の番号）
        case open(block: Int)
        case code(block: Int)
        /// 閉じの ```
        case close(block: Int)
    }

    public struct Block: Equatable {
        /// ``` のあとの言葉（無ければ空）
        public let language: String
        /// 写す中身（画面の字下げと、開きの ``` の字下げを除いた行を、改行でつないだもの）
        public let text: String

        public init(language: String, text: String) {
            self.language = language
            self.text = text
        }
    }

    public static func parse(_ lines: [String]) -> (rows: [Row], blocks: [Block]) {
        var rows: [Row] = []
        var blocks: [Block] = []
        // 開いているコード: 番号・言葉・``` の数・開きの字下げ・中身
        var open: (index: Int, language: String, ticks: Int, indent: Int, body: [String])?

        func finish() {
            guard let current = open else { return }
            blocks.append(Block(language: current.language, text: current.body.joined(separator: "\n")))
            open = nil
        }

        // 先頭がまとまりの途中（字下げの行）から始まるときは、行の上限で開きの ``` が切れているかもしれない。
        // 最初の印の行までは ``` を読まずに文のままにする（閉じを開きと読み違えないため）
        var cut = true
        for line in lines {
            let continues = line.hasPrefix("  ")
            if !continues { finish(); cut = false }
            if cut {
                rows.append(.plain)
                continue
            }
            let body = Self.body(line, continues: continues)
            let indent = body.prefix { $0 == " " }.count
            let trimmed = body.dropFirst(indent)
            let ticks = trimmed.prefix { $0 == "`" }.count
            if let current = open {
                if ticks >= current.ticks, trimmed.dropFirst(ticks).allSatisfy({ $0 == " " }) {
                    rows.append(.close(block: current.index))
                    finish()
                } else {
                    let drop = min(current.indent, body.prefix { $0 == " " }.count)
                    open?.body.append(String(body.dropFirst(drop)))
                    rows.append(.code(block: current.index))
                }
                continue
            }
            let rest = trimmed.dropFirst(ticks)
            if ticks >= 3, !rest.contains("`") {
                open = (blocks.count, rest.trimmingCharacters(in: .whitespaces), ticks, indent, [])
                rows.append(.open(block: blocks.count))
            } else {
                rows.append(.plain)
            }
        }
        finish()
        return (rows, blocks)
    }

    /// 行の、画面の印・字下げを除いた中身
    static func body(_ line: String, continues: Bool) -> Substring {
        if continues { return line.dropFirst(2) }
        guard let space = line.firstIndex(of: " ") else { return "" }
        return line[line.index(after: space)...]
    }
}
