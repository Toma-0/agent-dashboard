import Foundation

/// ワークスペースのフォルダの中のファイルを、持ち主がアプリの中で開いて書き換える（変更ビューアの段階2）。
/// - 開けるのは、フォルダの中の、隠しファイルでない（場所のどこにも . で始まる名前が無い）、リンクでない普通のファイルで、
///   UTF-8 の文字（NUL を含まない）・大きさが maxBytes までのものだけ。リンクで外に出る場所は開かない
/// - 書くときは、開いたときの中身と今のディスクの中身を比べ、AI などが先に変えていたら書かない（changedOnDisk）。
///   持ち主が「上書き」を選んだときだけ、比べずに書く
/// - 失敗の文は決まった文だけ（ファイルの中身・場所・システムのエラーの文は入れない）
/// ファイル・git を待つので、画面の外から呼ぶ
public enum WorkspaceFile {
    public static let maxBytes = 1024 * 1024
    /// 開く候補の一覧に出す数の上限
    public static let maxListed = 20_000

    public struct Loaded: Equatable, Sendable {
        /// フォルダからの場所（/ 区切り）
        public let path: String
        public let text: String
        /// 開いたとき（書いたとき）のディスクの中身。書く前に今の中身と比べる
        public let snapshot: Data

        public init(path: String, text: String, snapshot: Data) {
            self.path = path
            self.text = text
            self.snapshot = snapshot
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case outsideFolder
        case hidden
        case notRegularFile
        case tooLarge
        case notText
        case readFailed
        /// 開いたあとに、ほかから書き換えられた・消された
        case changedOnDisk
        case writeFailed
        case gitMissing
        case notRepository

        public var description: String {
            switch self {
            case .outsideFolder: return "ワークスペースのフォルダの外のファイルは開けません"
            case .hidden: return "隠しファイル（. で始まる名前）は、アプリの中では開きません"
            case .notRegularFile: return "普通のファイルではない（リンク・フォルダなど）ので開けません"
            case .tooLarge: return "大きすぎるので、アプリの中では開きません（1MB まで）"
            case .notText: return "文字のファイル（UTF-8）ではないので開けません"
            case .readFailed: return "ファイルを読めませんでした"
            case .changedOnDisk: return "開いたあとに、このファイルがほかで書き換えられました"
            case .writeFailed: return "ファイルを書けませんでした"
            case .gitMissing: return "git が見つかりません"
            case .notRepository: return "ワークスペースのフォルダは git のリポジトリではありません"
            }
        }
    }

    /// 場所に、. で始まる名前（隠しファイル・隠しフォルダ）があるか
    public static func isHidden(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// 開いてよい場所か確かめて、その URL を返す（ファイルがあるかは見ない）
    static func editableURL(folder: URL, path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !parts.contains(""), !parts.contains(".."), !path.contains("\0") else {
            throw Failure.outsideFolder
        }
        guard !isHidden(path) else { throw Failure.hidden }
        let url = folder.appendingPathComponent(path)
        // 途中のフォルダがリンクで外（や隠しフォルダ）を指していないか、実体の場所で比べる。
        // ファイル自身は消されていることがあるので、親のフォルダをたどって名前を足す（ファイルがリンクかは currentData で見る）
        let root = folder.resolvingSymlinksInPath().path
        let real = url.deletingLastPathComponent().resolvingSymlinksInPath().path + "/" + url.lastPathComponent
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard real.hasPrefix(prefix) else { throw Failure.outsideFolder }
        guard !isHidden(String(real.dropFirst(prefix.count))) else { throw Failure.hidden }
        return url
    }

    /// 今のディスクの中身。無ければ nil。リンク・普通でないファイル・大きすぎるものは throw
    static func currentData(_ url: URL) throws -> Data? {
        // リンクはたどらずに見る（attributesOfItem）。読めず、ファイルも無いときは「無い」
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            if FileManager.default.fileExists(atPath: url.path) { throw Failure.readFailed }
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.notRegularFile }
        guard let size = attributes[.size] as? Int, size <= maxBytes else { throw Failure.tooLarge }
        guard let data = FileManager.default.contents(atPath: url.path) else { throw Failure.readFailed }
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        return data
    }

    /// ファイルを開く
    static func activityPath(_ raw: String, folder: URL) -> String? {
        let path: String
        if raw.hasPrefix("/") {
            let root = folder.standardizedFileURL.path
            let prefix = raw.hasPrefix(root + "/") ? root + "/" : folder.resolvingSymlinksInPath().path + "/"
            guard raw.hasPrefix(prefix) else { return nil }
            path = String(raw.dropFirst(prefix.count))
        } else {
            path = raw.hasPrefix("./") ? String(raw.dropFirst(2)) : raw
        }
        guard let url = try? editableURL(folder: folder, path: path),
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return nil }
        return path
    }

    public static func load(folder: URL, path: String) throws -> Loaded {
        let url = try editableURL(folder: folder, path: path)
        guard let data = try currentData(url) else { throw Failure.readFailed }
        guard let text = WorkspaceChanges.textContent(data) else { throw Failure.notText }
        return Loaded(path: path, text: text, snapshot: data)
    }

    /// 開いたあとに、ディスクの中身が変わったか（消えたも変わった）。確かめられないときも true
    public static func changedOnDisk(folder: URL, loaded: Loaded) -> Bool {
        guard let url = try? editableURL(folder: folder, path: loaded.path),
              let data = try? currentData(url) else { return true }
        return data != loaded.snapshot
    }

    /// 書く。overwrite が false なら、ディスクの中身が開いたときと同じときだけ書く。書いたあとの中身を返す
    public static func save(folder: URL, loaded: Loaded, text: String, overwrite: Bool) throws -> Loaded {
        let url = try editableURL(folder: folder, path: loaded.path)
        let data = Data(text.utf8)
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        let current = try currentData(url)
        if !overwrite {
            guard current == loaded.snapshot else { throw Failure.changedOnDisk }
        }
        // 元の権限（実行できる、など）を残す。消えていたら、親のフォルダがあるときだけ作り直す
        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
        do {
            try data.write(to: url, options: .atomic)
            if let permissions { try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
        } catch { throw Failure.writeFailed }
        return Loaded(path: loaded.path, text: text, snapshot: data)
    }

    /// 開く候補: フォルダの中の、git が追跡しているファイルと、無視していない新しいファイル（隠しファイルを除く・場所の順）
    public static func candidates(folder: URL) throws -> [String] {
        guard Worktree.gitAvailable else { throw Failure.gitMissing }
        guard Worktree.repositoryRoot(of: folder) != nil else { throw Failure.notRepository }
        let out: String
        do {
            let filters = try Worktree.filterOverrides(in: folder)
            out = try Worktree.runGit(["-C", folder.path, "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
                                      filters: filters, timeout: 60)
        } catch { throw Failure.readFailed }
        return Array(Set(out.split(separator: "\0").map(String.init)).filter { !isHidden($0) }.sorted().prefix(maxListed))
    }
}
