import Foundation

/// 送る文に添える画像。画像はファイルに置き、その場所を本文に入れて送る
/// （Claude / Codex の端末に画像を貼ったときと同じく、Mac の一時フォルダに置く）。
public enum Attachments {
    /// 貼り付けた画像（PNG のデータ）を一時フォルダに保存して、その場所を返す。
    /// 本人だけが読めるようにする。
    public static func savePNG(_ data: Data) throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agent-dashboard-\(UUID().uuidString).png")
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url.path
    }
}
