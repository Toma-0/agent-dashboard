import Foundation

/// ワークスペースのフォルダで、AI が変えたファイルの一覧と差分を読む（読むだけ）。
/// - 比べる元: ワークスペースを作ったときのコミット（`StoredPair.baseCommit`）か、今の HEAD（コミット前の変更だけ）。ユーザーさんが選んだ形（両方を切り替え）
/// - git は Worktree と同じ囲い（sandbox-exec・フックと fsmonitor を止める・フィルタを止める）の中で動かし、
///   外の差分の道具・textconv も止める（`--no-ext-diff`・`--no-textconv`）。子は .git の設定を書き換えられるため
/// - 一覧と差分は、フォルダの中のもの（`--relative`）だけ。git の出力・エラーの文は、失敗の文に入れない（決まった文だけ）
/// git・ファイルを待つので、画面の外から呼ぶ
public enum WorkspaceChanges {
    /// 1つのファイルの差分で出す行の数の上限。超えたら差分を出さない（大きすぎる）
    public static let maxDiffLines = 20_000
    /// 差分の出力の大きさの上限（バイト）
    public static let maxDiffBytes = 4 * 1024 * 1024
    /// 追跡していない新しいファイルを、中身ごと読む大きさの上限（バイト）
    public static let maxNewFileBytes = 1024 * 1024
    /// 一覧に出すファイルの数の上限
    public static let maxFiles = 2_000

    /// 何と比べるか
    public enum Base: Equatable, Sendable {
        /// 今の HEAD と比べる（コミット前の変更だけ）
        case uncommitted
        /// そのコミット（ワークスペースを作ったとき）と比べる（コミットした変更も含む）
        case since(String)
        case commit(String)
    }

    public struct Commit: Identifiable, Equatable, Sendable {
        public let id: String
        public let date: String
        public let subject: String
    }

    public static func history(folder: URL) throws -> [Commit] {
        guard Worktree.repositoryRoot(of: folder) != nil else { throw Failure.notRepository }
        guard baseCommit(of: folder) != nil else { return [] }
        let output: String
        do {
            output = try Worktree.runGit(["-C", folder.path, "log", "--no-show-signature", "-50", "-z",
                                         "--format=%H%x00%cs%x00%s", "--", "."], timeout: 15)
        } catch { throw Failure.readFailed }
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false)
        var entries: [Commit] = []
        for i in stride(from: 0, to: fields.count - 2, by: 3) {
            let id = String(fields[i])
            guard isCommitId(id) else { throw Failure.readFailed }
            entries.append(Commit(id: id, date: String(fields[i + 1]), subject: String(fields[i + 2].prefix(300))))
        }
        return entries
    }

    public enum Status: String, Equatable, Sendable {
        case added, modified, deleted, typeChanged, unmerged, untracked, other
    }

    public struct File: Equatable, Sendable, Identifiable {
        /// フォルダからの場所（/ 区切り）
        public let path: String
        public let status: Status
        /// 足した行・消した行の数。バイナリ・数えていない（大きい新しいファイル）ときは nil
        public let added: Int?
        public let removed: Int?
        public let binary: Bool
        public var id: String { path }

        public init(path: String, status: Status, added: Int?, removed: Int?, binary: Bool) {
            self.path = path
            self.status = status
            self.added = added
            self.removed = removed
            self.binary = binary
        }
    }

    public struct Line: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case context, added, removed
            /// 「\ No newline at end of file」
            case noNewline
        }

        public let kind: Kind
        /// 元の行番号（足した行は nil）
        public let oldNumber: Int?
        /// 今の行番号（消した行は nil）
        public let newNumber: Int?
        /// 頭の印（+・-・空白）を除いた中身
        public let text: String

        public init(kind: Kind, oldNumber: Int?, newNumber: Int?, text: String) {
            self.kind = kind
            self.oldNumber = oldNumber
            self.newNumber = newNumber
            self.text = text
        }
    }

    public struct Hunk: Equatable, Sendable {
        public let oldStart: Int
        public let newStart: Int
        public let lines: [Line]

        public init(oldStart: Int, newStart: Int, lines: [Line]) {
            self.oldStart = oldStart
            self.newStart = newStart
            self.lines = lines
        }
    }

    public struct FileDiff: Equatable, Sendable {
        public enum Note: Equatable, Sendable {
            case binary
            case tooLarge
            /// 差分が無い（モードだけの変更など）
            case empty
        }

        public let hunks: [Hunk]
        public let note: Note?

        public init(hunks: [Hunk], note: Note?) {
            self.hunks = hunks
            self.note = note
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case gitMissing
        case notRepository
        /// HEAD が無い（まだコミットが無い）
        case noCommits
        /// 作ったときのコミットが見つからない（書き換えられた・消えた）
        case baseMissing
        case readFailed

        public var description: String {
            switch self {
            case .gitMissing: return "git が見つかりません"
            case .notRepository: return "ワークスペースのフォルダは git のリポジトリではありません"
            case .noCommits: return "まだコミットが無いので、比べられません"
            case .baseMissing: return "ワークスペースを作ったときのコミットが見つかりません。「コミット前だけ」で見てください"
            case .readFailed: return "変更を読めませんでした"
            }
        }
    }

    // MARK: - 読む（git を動かす）

    /// 今の HEAD のコミット（ワークスペースを作ったときに保存する）。読めない・まだコミットが無いときは nil
    public static func baseCommit(of folder: URL) -> String? {
        guard Worktree.gitAvailable,
              let out = try? Worktree.runGit(["-C", folder.path, "rev-parse", "--verify", "--quiet", "HEAD^{commit}"], timeout: 10) else { return nil }
        let sha = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCommitId(sha) ? sha : nil
    }

    /// コミットの ID の形（16進の 40 字か 64 字）か
    public static func isCommitId(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    private static func diffCommand(_ base: Base) -> [String] {
        if case .commit = base {
            return ["show", "--no-show-signature", "--no-notes", "--root", "--format=", "--diff-merges=first-parent"]
        }
        return ["diff"]
    }

    /// 変わったファイルの一覧（場所の順）。追跡していない新しいファイルも入る（git が無視するものは入らない）
    public static func list(folder: URL, base: Base) throws -> [File] {
        let (revision, filters) = try prepare(folder: folder, base: base)
        let common = ["-C", folder.path] + diffCommand(base) + ["--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--relative", "-z"]
        let nameStatus: String
        let numstat: String
        let untracked: String
        do {
            if revision.isEmpty {
                let paths = try Worktree.runGit(["-C", folder.path, "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
                                                filters: filters, timeout: 30)
                return Set(paths.split(separator: "\0").map(String.init)).sorted().prefix(maxFiles).map { path in
                    let counted = newFileLines(folder: folder, path: path)
                    return File(path: path, status: .added, added: counted.lines, removed: 0, binary: counted.binary)
                }
            }
            nameStatus = try Worktree.runGit(common + ["--name-status", revision, "--"], filters: filters, timeout: 60)
            numstat = try Worktree.runGit(common + ["--numstat", revision, "--"], filters: filters, timeout: 60)
            if case .commit = base {
                untracked = ""
            } else {
                untracked = try Worktree.runGit(["-C", folder.path, "ls-files", "--others", "--exclude-standard", "-z"],
                                                filters: filters, timeout: 60)
            }
        } catch { throw Failure.readFailed }
        var files = merge(nameStatus: parseNameStatus(nameStatus), numstat: parseNumstat(numstat))
        let known = Set(files.map(\.path))
        for path in untracked.split(separator: "\0").map(String.init) where !known.contains(path) {
            let counted = newFileLines(folder: folder, path: path)
            files.append(File(path: path, status: .untracked, added: counted.lines, removed: counted.binary ? nil : (counted.lines == nil ? nil : 0),
                              binary: counted.binary))
        }
        return Array(files.sorted { $0.path < $1.path }.prefix(maxFiles))
    }

    /// 1つのファイルの差分。追跡していないファイル（file.status == .untracked）は、中身を全部足した行として出す
    public static func diff(folder: URL, base: Base, file: File) throws -> FileDiff {
        if file.binary { return FileDiff(hunks: [], note: .binary) }
        if (file.added ?? 0) + (file.removed ?? 0) > maxDiffLines { return FileDiff(hunks: [], note: .tooLarge) }
        if file.status == .untracked { return try newFileDiff(folder: folder, path: file.path) }
        let (revision, filters) = try prepare(folder: folder, base: base)
        if revision.isEmpty { return try newFileDiff(folder: folder, path: file.path) }
        let out: String
        do {
            // 場所は git の出力から来るので、* などを形として読ませない（--literal-pathspecs）
            out = try Worktree.runGit(["--literal-pathspecs", "-C", folder.path] + diffCommand(base) + ["--no-ext-diff", "--no-textconv", "--no-renames",
                                       "--no-color", "--relative", "-U3", revision, "--", file.path], filters: filters, timeout: 60)
        } catch { throw Failure.readFailed }
        if out.utf8.count > maxDiffBytes { return FileDiff(hunks: [], note: .tooLarge) }
        return parseUnifiedDiff(out)
    }

    /// 比べる元のコミットと、止めるフィルタの指定
    private static func prepare(folder: URL, base: Base) throws -> (revision: String, filters: [String]) {
        guard Worktree.gitAvailable else { throw Failure.gitMissing }
        guard Worktree.repositoryRoot(of: folder) != nil else { throw Failure.notRepository }
        let filters: [String]
        do { filters = try Worktree.filterOverrides(in: folder) } catch { throw Failure.readFailed }
        switch base {
        case .uncommitted:
            return (baseCommit(of: folder) ?? "", filters)
        case .since(let sha), .commit(let sha):
            guard isCommitId(sha),
                  (try? Worktree.runGit(["-C", folder.path, "rev-parse", "--verify", "--quiet", sha + "^{commit}"], timeout: 10)) != nil
            else { throw Failure.baseMissing }
            return (sha, filters)
        }
    }

    /// フォルダの中の、普通のファイル（リンクでない）の場所。外・リンク・読めないときは nil
    static func regularFile(folder: URL, path: String) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let url = folder.appendingPathComponent(path)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        // 途中のフォルダがリンクで外を指していないか（実体の場所で比べる）
        let root = folder.resolvingSymlinksInPath().path
        let real = url.resolvingSymlinksInPath().path
        guard real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
        return url
    }

    /// 新しいファイルの行の数。大きい・読めないときは lines が nil。NUL を含む・UTF-8 でないものはバイナリ
    private static func newFileLines(folder: URL, path: String) -> (lines: Int?, binary: Bool) {
        guard let url = regularFile(folder: folder, path: path),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size <= maxNewFileBytes, let data = FileManager.default.contents(atPath: url.path) else { return (nil, false) }
        guard let text = textContent(data) else { return (nil, true) }
        return (splitLines(text).lines.count, false)
    }

    private static func newFileDiff(folder: URL, path: String) throws -> FileDiff {
        guard let url = regularFile(folder: folder, path: path),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int else { throw Failure.readFailed }
        guard size <= maxNewFileBytes else { return FileDiff(hunks: [], note: .tooLarge) }
        guard let data = FileManager.default.contents(atPath: url.path) else { throw Failure.readFailed }
        guard let text = textContent(data) else { return FileDiff(hunks: [], note: .binary) }
        return newFileDiff(text)
    }

    /// 中身が文字（UTF-8 で、NUL を含まない）なら文字列
    static func textContent(_ data: Data) -> String? {
        guard !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 形を読む（git を動かさない。--changes-parse-probe で試す）

    /// LF で行に分ける（空の行も残す）。String の \n での分け方は、CRLF（\r\n）を1つの文字として扱って分けないので、
    /// Unicode scalar で分ける（Codex の指摘）。行の末尾の \r は除く（画面には出さない）
    static func rawLines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { scalars in
            var line = String(String.UnicodeScalarView(scalars))
            if line.unicodeScalars.last == "\r" { line.unicodeScalars.removeLast() }
            return line
        }
    }

    /// 行に分ける。最後の改行の後ろは行にしない。最後に改行が無ければ endsWithoutNewline
    static func splitLines(_ text: String) -> (lines: [String], endsWithoutNewline: Bool) {
        guard !text.isEmpty else { return ([], false) }
        var lines = rawLines(text)
        let endsWithNewline = lines.last == ""
        if endsWithNewline { lines.removeLast() }
        return (lines, !endsWithNewline)
    }

    /// 新しいファイルの中身を、全部足した行の差分にする
    public static func newFileDiff(_ text: String) -> FileDiff {
        let split = splitLines(text)
        guard !split.lines.isEmpty else { return FileDiff(hunks: [], note: .empty) }
        var lines = split.lines.enumerated().map { Line(kind: .added, oldNumber: nil, newNumber: $0.offset + 1, text: $0.element) }
        if split.endsWithoutNewline { lines.append(Line(kind: .noNewline, oldNumber: nil, newNumber: nil, text: "")) }
        return FileDiff(hunks: [Hunk(oldStart: 0, newStart: 1, lines: lines)], note: nil)
    }

    /// `git diff -z --name-status --no-renames` の出力（「印\0場所\0」のくり返し）
    public static func parseNameStatus(_ text: String) -> [(status: Status, path: String)] {
        let parts = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var out: [(status: Status, path: String)] = []
        var index = 0
        while index + 1 < parts.count {
            let tag = parts[index]
            let path = parts[index + 1]
            index += 2
            guard let letter = tag.first, !path.isEmpty else { continue }
            let status: Status
            switch letter {
            case "A": status = .added
            case "M": status = .modified
            case "D": status = .deleted
            case "T": status = .typeChanged
            case "U": status = .unmerged
            default: status = .other
            }
            out.append((status: status, path: path))
        }
        return out
    }

    /// `git diff -z --numstat --no-renames` の出力（「足した数\t消した数\t場所\0」のくり返し。バイナリは数の代わりに -）
    public static func parseNumstat(_ text: String) -> [String: (added: Int?, removed: Int?, binary: Bool)] {
        var out: [String: (added: Int?, removed: Int?, binary: Bool)] = [:]
        for entry in text.split(separator: "\0") {
            let fields = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, !fields[2].isEmpty else { continue }
            let binary = fields[0] == "-" && fields[1] == "-"
            out[String(fields[2])] = (added: Int(fields[0]), removed: Int(fields[1]), binary: binary)
        }
        return out
    }

    /// 印の一覧と数の一覧を合わせる（印の一覧の順）
    public static func merge(nameStatus: [(status: Status, path: String)],
                             numstat: [String: (added: Int?, removed: Int?, binary: Bool)]) -> [File] {
        nameStatus.map { item in
            let counts = numstat[item.path]
            return File(path: item.path, status: item.status, added: counts?.added, removed: counts?.removed,
                        binary: counts?.binary ?? false)
        }
    }

    /// 1つのファイルの `git diff`（unified の形）を読む。@@ の前の頭の行は読み飛ばす。
    /// 塊の中の行は、@@ に書かれた行の数を数えて読む（中身が「diff」や「@@」で始まる行でも、塊の終わりと取り違えない）
    public static func parseUnifiedDiff(_ text: String) -> FileDiff {
        let rows = rawLines(text)
        var hunks: [Hunk] = []
        var binary = false
        var index = 0
        while index < rows.count {
            let row = rows[index]
            index += 1
            if row.hasPrefix("Binary files ") || row == "GIT binary patch" { binary = true; continue }
            guard row.hasPrefix("@@ "), let header = parseHunkHeader(row) else { continue }
            var oldLeft = header.oldCount
            var newLeft = header.newCount
            var oldNumber = header.oldStart
            var newNumber = header.newStart
            var lines: [Line] = []
            reading: while index < rows.count, oldLeft > 0 || newLeft > 0 || rows[index].hasPrefix("\\") {
                let line = rows[index]
                // 空の行は、中身が空の文脈の行として読む（git は空白を付けるが、付けない道具もある）
                let mark = line.first ?? " "
                let body = String(line.dropFirst())
                switch mark {
                case "\\":
                    lines.append(Line(kind: .noNewline, oldNumber: nil, newNumber: nil, text: ""))
                case " " where oldLeft > 0 && newLeft > 0:
                    lines.append(Line(kind: .context, oldNumber: oldNumber, newNumber: newNumber, text: body))
                    oldNumber += 1; newNumber += 1; oldLeft -= 1; newLeft -= 1
                case "+" where newLeft > 0:
                    lines.append(Line(kind: .added, oldNumber: nil, newNumber: newNumber, text: body))
                    newNumber += 1; newLeft -= 1
                case "-" where oldLeft > 0:
                    lines.append(Line(kind: .removed, oldNumber: oldNumber, newNumber: nil, text: body))
                    oldNumber += 1; oldLeft -= 1
                default:
                    // 数と合わない行（壊れた出力）で止まる
                    break reading
                }
                index += 1
            }
            hunks.append(Hunk(oldStart: header.oldStart, newStart: header.newStart, lines: lines))
        }
        if binary && hunks.isEmpty { return FileDiff(hunks: [], note: .binary) }
        return FileDiff(hunks: hunks, note: hunks.isEmpty ? .empty : nil)
    }

    /// 「@@ -元の頭[,数] +今の頭[,数] @@ …」。数が無いときは 1
    static func parseHunkHeader(_ row: String) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)? {
        let parts = row.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "@@", parts[3] == "@@" || parts[3].hasPrefix("@@"),
              parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ part: Substring) -> (Int, Int)? {
            let numbers = part.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let start = numbers.first.flatMap({ Int($0) }), start >= 0 else { return nil }
            if numbers.count == 1 { return (start, 1) }
            guard numbers.count == 2, let count = Int(numbers[1]), count >= 0 else { return nil }
            return (start, count)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}
