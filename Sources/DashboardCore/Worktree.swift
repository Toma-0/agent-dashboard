import Foundation

/// 直接の組の worktree（#59・#67）。組を作るときに、選んだリポジトリの隣に作る。
/// - 置き場所: <リポジトリ>/../<リポジトリ名>-worktrees/<組の名前>
/// - ブランチ: 今の HEAD から新しく agent/<組の名前> を作る（同じ名前があれば -2・-3 … を付ける）
/// - 組を外すときは、まだ commit していない変更が無ければ worktree を消す。ブランチは残す
/// git の出力はファイルの名前などを含むので、エラーの文には使わない（決まった文だけ）
public enum Worktree {
    static let git = "/usr/bin/git"
    /// アプリが動かす git では、リポジトリに置かれたフックと fsmonitor を動かさない（#67。セキュリティの指摘）。
    /// 子は作業のフォルダ（.git を含む）を書き換えられるので、それを隔離の外のアプリから動かさないため
    static let safety = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]

    static let sandboxExec = "/usr/bin/sandbox-exec"

    /// git と、git を包む sandbox-exec のどちらも使えるか
    static var gitAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: git) && FileManager.default.isExecutableFile(atPath: sandboxExec)
    }

    /// アプリが動かす git は、sandbox-exec の囲いの中で、git のほかの命令を起動させずに動かす（#83）。
    /// フィルタの名前を読んでから git が設定を読むまでのあいだに、子がフィルタを足しても、
    /// その命令（/bin/sh などから起動する）は囲いに断られて動かない。git 自身（/usr/bin/git と、開発ツールの中の git）だけ起動を許す
    private static func runGit(_ args: [String], filters: [String] = [], timeout: TimeInterval) throws -> String {
        try runProcess(sandboxExec, ["-p", try sandboxProfile(), git] + safety + filters + args, timeout: timeout)
    }

    /// 開発ツールの場所（xcode-select -p。Command Line Tools か Xcode の中。/usr/bin/git はここの git を起動する）。読めなければ throw
    private static func developerDirectory() throws -> String {
        let printed = try runProcess("/usr/bin/xcode-select", ["-p"], timeout: 10).trimmingCharacters(in: .whitespacesAndNewlines)
        // 囲いは実体の場所で比べるので、リンク（Xcode.app の別名など）をたどる
        let out = URL(fileURLWithPath: printed).resolvingSymlinksInPath().path
        guard printed.hasPrefix("/"), out.hasPrefix("/"), !out.contains("\""), !out.contains("\\"), !out.contains("\n") else { throw Failure.createFailed }
        return out
    }

    /// 囲いの決まり: 起動だけを断り、git の起動だけを許す（読み書きは今のまま）。
    /// 開発ツールの場所の中には python3 などもあるので、場所ごとではなく、git の実体（bin/git と、git が自分の命令を起動する
    /// libexec/git-core/git）だけを1つずつ許す（Codex の指摘）
    static func sandboxProfile() throws -> String {
        let developer = try developerDirectory()
        let allowed = [git, "/usr/bin/xcrun", developer + "/usr/bin/git", developer + "/usr/libexec/git-core/git"]
        return """
        (version 1)
        (allow default)
        (deny process-exec*)
        (allow process-exec* \(allowed.map { "(literal \"\($0)\")" }.joined(separator: " ")))
        """
    }

    /// 設定にあるフィルタ（filter.<名前>.smudge・clean・process）を、どれも動かさない指定にする（#67。セキュリティの指摘）。
    /// フィルタは checkout・status のときに動き、子は .git/config と .gitattributes を書き換えられるので、隔離の外のアプリからは動かさない。
    /// git の -c では「全部止める」が書けないので、設定にある名前を読んで、名前ごとに空にする（空のコマンドは動かさない）。
    /// 読めない・-c で書けない名前（= を含む）があるときは throw する（動かさずに断る）
    static func filterOverrides(in dir: URL) throws -> [String] {
        let list = try runGit(["-C", dir.path, "config", "--null", "--list"], timeout: 10)
        var names: [String] = []
        for entry in list.split(separator: "\0") {
            // 1件は「キー\n値」。キーは filter.<名前>.<項目>（名前に . を含むことがある）
            let key = String(entry.prefix { $0 != "\n" })
            guard key.lowercased().hasPrefix("filter."), let dot = key.lastIndex(of: "."),
                  dot > key.index(key.startIndex, offsetBy: 6) else { continue }
            let name = String(key[key.index(key.startIndex, offsetBy: 7)..<dot])
            guard !name.contains("=") else { throw Failure.createFailed }
            if !names.contains(name) { names.append(name) }
        }
        return names.flatMap { name in
            ["smudge=", "clean=", "process=", "required=false"].flatMap { ["-c", "filter.\(name).\($0)"] }
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notRepository
        case createFailed
        case gitMissing

        public var description: String {
            switch self {
            case .notRepository: return "選んだフォルダは git のリポジトリではありません"
            case .createFailed: return "worktree を作れませんでした"
            case .gitMissing: return "git が見つかりません"
            }
        }
    }

    /// フォルダが入っているリポジトリの一番上。リポジトリでなければ nil（画面の外で呼ぶ。git を待つ）
    public static func repositoryRoot(of folder: URL) -> URL? {
        guard gitAvailable,
              let out = try? runGit(["-C", folder.path, "rev-parse", "--show-toplevel"], timeout: 10) else { return nil }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    /// フォルダのリポジトリの origin の URL（git remote get-url）。無ければ nil（画面の外で呼ぶ。git を待つ）。
    /// URL には token が入ることがあるので、画面・記録には出さない
    static func originURL(in folder: URL) -> String? {
        guard gitAvailable,
              let out = try? runGit(["-C", folder.path, "remote", "get-url", "origin"], timeout: 10) else { return nil }
        let url = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    /// 組の名前から、フォルダとブランチに使える短い名前を作る（英数字・-・_ 以外は - にする。空なら pair）
    static func slug(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = name.unicodeScalars.map { allowed.contains($0) && $0.isASCII ? Character($0) : "-" }
        let collapsed = String(mapped).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return collapsed.isEmpty ? "pair" : String(collapsed.prefix(40))
    }

    /// worktree を作る。作ったフォルダとブランチを返す
    public static func create(in folder: URL, name: String) throws -> (folder: URL, repository: URL, branch: String) {
        guard gitAvailable else { throw Failure.gitMissing }
        guard let repo = repositoryRoot(of: folder) else { throw Failure.notRepository }
        let parent = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-worktrees")
        let base = slug(name)
        let filters: [String]
        do { filters = try filterOverrides(in: repo) } catch { throw Failure.createFailed }
        // 使われていないフォルダとブランチの名前を探す
        for n in 1...50 {
            let suffix = n == 1 ? "" : "-\(n)"
            let path = parent.appendingPathComponent(base + suffix)
            let branch = "agent/" + base + suffix
            let branchExists = (try? runGit(["-C", repo.path, "rev-parse", "--verify", "--quiet",
                                                      "refs/heads/" + branch], timeout: 10)) != nil
            guard !FileManager.default.fileExists(atPath: path.path), !branchExists else { continue }
            // フォルダを先に作って、この試しのものとして押さえる。すでにあれば作れない（mkdir）ので、
            // 同じ名前で同時に作っても、押さえられるのは片方だけ（もう片方は次の名前に進む。Codex の指摘）
            do { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) } catch { throw Failure.createFailed }
            do { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) } catch {
                if FileManager.default.fileExists(atPath: path.path) { continue }
                throw Failure.createFailed
            }
            do {
                // 押さえた空のフォルダに作る（git は空のフォルダになら作れる）
                _ = try runGit(["-C", repo.path, "worktree", "add", "-b", branch, path.path, "HEAD"], filters: filters, timeout: 60)
            } catch {
                discardFailed(path, branch: branch, repository: repo, filters: filters)
                throw Failure.createFailed
            }
            return (path, repo, branch)
        }
        throw Failure.createFailed
    }

    /// worktree add が失敗しても、途中の失敗で、worktree とブランチは作られていることがある。この試しで作ったものだけ片づける。
    /// - フォルダ: この試しが mkdir で押さえたものなので、中身ごと片づける
    /// - ブランチ: 押さえたフォルダの worktree でそのブランチが出ているときだけ消す（-b はブランチがすでにあれば何も作らずに止まるので、
    ///   そのときはこの試しが作ったもの）。確かめられなければ残す（同時に作ったほかの試しのブランチを消さない。Codex の指摘）
    private static func discardFailed(_ path: URL, branch: String, repository repo: URL, filters: [String]) {
        var ownsBranch = false
        if FileManager.default.fileExists(atPath: path.appendingPathComponent(".git").path) {
            let head = try? runGit(["-C", path.path, "symbolic-ref", "--quiet", "HEAD"], timeout: 10)
            ownsBranch = head?.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/" + branch
            _ = try? runGit(["-C", repo.path, "worktree", "remove", "--force", path.path], filters: filters, timeout: 60)
        }
        // 登録されていないフォルダだけが残ったとき（押さえただけの空のフォルダも）
        if FileManager.default.fileExists(atPath: path.path) { try? FileManager.default.removeItem(at: path) }
        if ownsBranch {
            _ = try? runGit(["-C", repo.path, "branch", "-D", branch], timeout: 10)
        }
    }

    /// worktree に Git LFS で扱うファイル（属性 filter=lfs）があるか（#84）。読めないときは false。
    /// 属性を見るだけで、LFS もフィルタも動かさない
    public static func usesLFS(_ folder: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: git),
              let out = try? runGit(["-C", folder.path, "ls-files", "-z", "--", ":(attr:filter=lfs)"], timeout: 30) else { return false }
        return !out.isEmpty
    }

    /// まだ commit していない変更（追跡していないファイル・git が無視するファイルを含む）が無ければ、worktree を消す。消せたら true。
    /// 変更がある・読めない・消せないときは何もしない（false）。ブランチは消さない。
    /// repository（作ったときの元のリポジトリ）は外すのには使わない（元が別の worktree で、先に消えていることがあるため）
    @discardableResult
    public static func removeIfClean(_ folder: URL, repository: URL) -> Bool {
        guard gitAvailable,
              let filters = try? filterOverrides(in: folder),
              let status = try? runGit(["-C", folder.path, "status", "--porcelain", "--untracked-files=all", "--ignored"],
                                       filters: filters, timeout: 30),
              status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hasHiddenEdits(folder) else { return false }
        // 追跡していないファイルを出さない設定（status.showUntrackedFiles=no）があっても、必ず数える。
        // git が無視するファイル（.env など）も数える（worktree remove は無視するファイルを黙って消すため）。
        // --force を付けない（変更があれば git も断る）
        // worktree 自身の中から外す。元にしたリポジトリが別の worktree で、もう無いことがあるため
        return (try? runGit(["-C", folder.path, "worktree", "remove", folder.path], filters: filters, timeout: 60)) != nil
    }

    /// --skip-worktree・--assume-unchanged の印が付いたファイルは、書き換えても status に出ない（Codex の指摘）。
    /// 印が付いたファイルが、フォルダにあって中身が index と違えば true。確かめられないときも true（消さずに残す）。
    /// フォルダに無いもの（sparse checkout で出していないものなど）は、中身が index に残っているので数えない
    static func hasHiddenEdits(_ folder: URL) -> Bool {
        // 1件は「印 mode object stage\tパス」。印が小文字なら assume-unchanged、S なら skip-worktree
        guard let list = try? runGit(["-C", folder.path, "ls-files", "-v", "-s", "-z"], timeout: 30) else { return true }
        for entry in list.split(separator: "\0") {
            guard let tab = entry.firstIndex(of: "\t") else { return true }
            let fields = entry[..<tab].split(separator: " ")
            let path = String(entry[entry.index(after: tab)...])
            guard fields.count == 4, let tag = fields.first?.first else { return true }
            guard tag.isLowercase || tag == "S" else { continue }
            let file = folder.appendingPathComponent(path)
            // 印のあるファイルがフォルダに無い（リンクも含めて、たどらずに見る）
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { continue }
            // 普通のファイルだけ中身を比べる（フィルタを通さずに）。それ以外（リンク・中のリポジトリ）は残す
            guard attributes[.type] as? FileAttributeType == .typeRegular, fields[1].hasPrefix("100"),
                  let object = try? runGit(["-C", folder.path, "hash-object", "--no-filters", "--", path], timeout: 30),
                  object.trimmingCharacters(in: .whitespacesAndNewlines) == String(fields[2]) else { return true }
        }
        return false
    }
}
