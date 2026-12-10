import Foundation
import DashboardCore

// 試し用: 画面の末尾の ``` で囲まれたコード（ScreenCode、#126）。画面も子も動かさない。出すのは合否だけ。合否の表示と終わりは main.swift で行う
// --screen-code-probe
func screenCodeProbe() {
    print("== 字下げの行の中のコード")
    let lines = [
        "● 次のように書きます",
        "  ```swift",
        "  let a = 1",
        "      print(a)",
        "  ```",
        "  おわり",
    ]
    let parsed = ScreenCode.parse(lines)
    check(parsed.rows == [.plain, .open(block: 0), .code(block: 0), .code(block: 0), .close(block: 0), .plain], "行の種類")
    check(parsed.blocks == [ScreenCode.Block(language: "swift", text: "let a = 1\n    print(a)")], "言葉と中身（画面の字下げだけ除く）")

    print("== 1行目から始まるコード・言葉の無いコード")
    let first = ScreenCode.parse(["● ```", "  echo hi", "  ```"])
    check(first.rows == [.open(block: 0), .code(block: 0), .close(block: 0)], "印の行の ``` も開き")
    check(first.blocks == [ScreenCode.Block(language: "", text: "echo hi")], "言葉は空")

    print("== 字下げした ```（箇条書きの中）")
    let nested = ScreenCode.parse(["● 手順", "  1. 動かす", "     ```sh", "     make", "       run", "     ```"])
    check(nested.blocks == [ScreenCode.Block(language: "sh", text: "make\n  run")], "開きの字下げの分を除く")

    print("== 閉じないまま次のまとまり・末尾")
    let unclosed = ScreenCode.parse(["● ```py", "  x = 1", "› 次の文", "● ```", "  y"])
    check(unclosed.rows == [.open(block: 0), .code(block: 0), .plain, .open(block: 1), .code(block: 1)],
          "印の行でコードが終わる・末尾で開いたままでもコード")
    check(unclosed.blocks == [ScreenCode.Block(language: "py", text: "x = 1"), ScreenCode.Block(language: "", text: "y")], "2つとも写せる")

    print("== コードにしないもの")
    let plain = ScreenCode.parse(["● `a` と ``b`` は文の中", "  ```で囲む```", "  ``", "✻ 作業中…"])
    check(plain.rows == [.plain, .plain, .plain, .plain], "1行の中の ` ・ ``` のあとに ` がある行・2つの `")
    check(plain.blocks.isEmpty, "コードは無い")

    print("== 先頭が切れたまとまりの続き（行の上限で開きの ``` が消えた）")
    let cut = ScreenCode.parse(["  let value = 1", "  ```", "  説明", "● ```sh", "  ls", "  ```"])
    check(cut.rows == [.plain, .plain, .plain, .open(block: 0), .code(block: 0), .close(block: 0)],
          "最初の印の行までは文のまま・そのあとは読む")
    check(cut.blocks == [ScreenCode.Block(language: "sh", text: "ls")], "残った閉じを開きと読まない")

    print("== 閉じは開きの ` の数以上")
    let ticks = ScreenCode.parse(["● ````md", "  ```", "  ````"])
    check(ticks.rows == [.open(block: 0), .code(block: 0), .close(block: 0)], "```` の中の ``` は中身")
    check(ticks.blocks == [ScreenCode.Block(language: "md", text: "```")], "中身に ``` が残る")
}
