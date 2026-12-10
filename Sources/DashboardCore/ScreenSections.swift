import Foundation

/// 画面の末尾を4つに分けたもの。直接のワークスペースの画面の末尾（PanePreview）で、入力欄の行に使う。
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
}
