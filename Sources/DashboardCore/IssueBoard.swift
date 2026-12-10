import Foundation

/// 残りの作業を、ワークスペースのフォルダの GitHub リポジトリ（git の origin）の issue から読む（#21）。gh を使い、読むだけ。
/// gh の出力・エラーの文は、失敗の文にも記録にも入れない（トークンなどが混ざるおそれがあるため）。
/// gh を待つので、画面の外から呼ぶ（1回の読み込みで gh を最大2回起こし、最長で約45秒）
public enum IssueBoard {
    public static let repository = Feedback.repository
    /// 一度に読む数。gh の既定（30）では足りないので、必ず指定する
    public static let defaultLimit = 200
    static let fields = "number,title,state,labels,body,url,parent,subIssues,subIssuesSummary"
    static let readTimeout: TimeInterval = 30
    static let authTimeout: TimeInterval = 15

    public enum State: String, Sendable {
        case open, closed
    }

    /// 読む範囲（gh issue list の --state）
    public enum Filter: String, Sendable {
        case open, all
    }

    /// ほかの issue を指す短い形（親・子）。閉じた子は一覧に居ないことがあるので、これだけで出せるようにする
    public struct Ref: Equatable, Sendable {
        public let number: Int
        public let title: String
        public let state: State

        public init(number: Int, title: String, state: State) {
            self.number = number
            self.title = title
            self.state = state
        }
    }

    /// 本文の `- [ ]`・`- [x]` の行。この運用では、チェックは「取りかかった」で、終わりは issue が閉じたこと（別の意味）
    public struct TaskLine: Equatable, Sendable {
        public let checked: Bool
        /// 行の頭の #番号（無ければ nil）
        public let issueNumber: Int?
        /// チェックと頭の #番号を除いた残り
        public let text: String

        public init(checked: Bool, issueNumber: Int?, text: String) {
            self.checked = checked
            self.issueNumber = issueNumber
            self.text = text
        }
    }

    public struct Issue: Equatable, Sendable, Identifiable {
        public let number: Int
        public let title: String
        public let state: State
        /// 札の名前
        public let labels: [String]
        public let url: URL?
        public let parent: Ref?
        /// 子（GitHub の並び順）。閉じた子も入る
        public let subIssues: [Ref]
        /// GitHub が数えた子の数・閉じた子の数
        public let subIssuesTotal: Int
        public let subIssuesCompleted: Int
        public let tasks: [TaskLine]

        public var id: Int { number }
        /// 子が全部は届いていない（subIssues が subIssuesTotal より少ない）
        public var subIssuesTruncated: Bool { subIssues.count < subIssuesTotal }

        public init(number: Int, title: String, state: State, labels: [String], url: URL?, parent: Ref?,
                    subIssues: [Ref], subIssuesTotal: Int, subIssuesCompleted: Int, tasks: [TaskLine]) {
            self.number = number
            self.title = title
            self.state = state
            self.labels = labels
            self.url = url
            self.parent = parent
            self.subIssues = subIssues
            self.subIssuesTotal = subIssuesTotal
            self.subIssuesCompleted = subIssuesCompleted
            self.tasks = tasks
        }
    }

    /// 読んだ一覧。子は、一覧にも親の subIssues にも出る
    public struct Board: Equatable, Sendable {
        /// gh が返した順
        public let issues: [Issue]
        public let limit: Int

        public init(issues: [Issue], limit: Int) {
            self.issues = issues
            self.limit = limit
        }

        /// 件数が読む数と同じ（続きがあるかもしれない）
        public var mayBeTruncated: Bool { issues.count >= limit }

        /// 頭に並べるもの。親の subIssues からたどれない課題を、すべて入れる（落とさない。317番 必須1）:
        /// 親が無いもの、親が一覧に無いもの、親の子の一覧が欠けていて、そこに入っていないもの。
        /// 頭から subIssues をたどると、一覧のどの課題にもちょうど1回届く
        public var roots: [Issue] {
            let byNumber = Dictionary(issues.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
            return issues.filter { issue in
                guard let parent = issue.parent.flatMap({ byNumber[$0.number] }) else { return true }
                return !parent.subIssues.contains { $0.number == issue.number }
            }
        }

        public func issue(_ number: Int) -> Issue? {
            issues.first { $0.number == number }
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case ghNotFound
        case notLoggedIn
        case timedOut
        case failed(exitCode: Int32)
        /// gh の返事が、思った形ではなかった（gh が古く、欄が無いときなど）
        case unreadable
        /// ワークスペースを選んでいない（読むリポジトリが決まらない）
        case noWorkspace
        /// フォルダが git のリポジトリでない・origin が無い
        case noRemote
        /// origin が github.com のリポジトリではない
        case notGitHub

        public var description: String {
            switch self {
            case .ghNotFound: return "gh が見つかりません。gh を入れてください（例: brew install gh）"
            case .notLoggedIn: return "gh が GitHub にログインしていません。ターミナルで gh auth login を実行してください"
            case .timedOut: return "GitHub からの返事が時間内に来ませんでした"
            case .failed(let code): return "issue を読めませんでした（gh の終了コード \(code)）"
            case .unreadable: return "issue の返事の形を読めませんでした（gh が古いかもしれません）"
            case .noWorkspace: return "ワークスペースを選ぶと、そのフォルダの GitHub リポジトリの issue を出します"
            case .noRemote: return "このワークスペースのフォルダに、git の origin がありません（git のリポジトリでないか、origin が無い）"
            case .notGitHub: return "このワークスペースの origin は github.com のリポジトリではないので、issue を読めません"
            }
        }
    }

    /// ワークスペースのフォルダから、読むリポジトリ（owner/name）を決める。origin の URL は画面・記録に出さない（token が入ることがある）。
    /// git を待つので、画面の外から呼ぶ
    public static func repository(forFolder folder: String?) throws -> String {
        guard let folder, !folder.isEmpty else { throw Failure.noWorkspace }
        guard let remote = Worktree.originURL(in: URL(fileURLWithPath: folder)) else { throw Failure.noRemote }
        guard let repository = repository(fromRemote: remote) else { throw Failure.notGitHub }
        return repository
    }

    /// origin の URL から owner/name を読む。github.com の https・ssh（scp の形も）・git の形だけ。それ以外は nil
    public static func repository(fromRemote remote: String) -> String? {
        let text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        var path: Substring
        if let range = text.range(of: #"^(https|ssh|git)://([^@/]+@)?github\.com/"#, options: [.regularExpression, .caseInsensitive]) {
            path = text[range.upperBound...]
        } else if let range = text.range(of: #"^([^@/:]+@)?github\.com:"#, options: [.regularExpression, .caseInsensitive]) {
            path = text[range.upperBound...]
        } else {
            return nil
        }
        if path.hasSuffix("/") { path = path.dropLast() }
        if path.lowercased().hasSuffix(".git") { path = path.dropLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            part.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
                && !part.hasPrefix("-") && part != "." && part != ".."
        }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// 一覧を読む
    public static func list(state: Filter = .open, limit: Int = defaultLimit, gh: String? = Feedback.findGh(),
                            repository: String = repository) throws -> Board {
        let out = try run(gh, ["issue", "list", "--repo", "github.com/\(repository)", "--state", state.rawValue,
                               "--limit", String(limit), "--json", fields])
        return Board(issues: try parse(listJSON: Data(out.utf8)), limit: limit)
    }

    /// 1件を読む
    public static func view(_ number: Int, gh: String? = Feedback.findGh(), repository: String = repository) throws -> Issue {
        let out = try run(gh, ["issue", "view", String(number), "--repo", "github.com/\(repository)", "--json", fields])
        return try parse(issueJSON: Data(out.utf8))
    }

    /// gh を動かす。失敗したら、ログインしているかを確かめて、画面に出せる理由に直す（gh の出力は使わない）
    static func run(_ gh: String?, _ args: [String]) throws -> String {
        guard let gh else { throw Failure.ghNotFound }
        do {
            return try runProcess(gh, args, timeout: readTimeout)
        } catch CmuxError.timedOut {
            throw Failure.timedOut
        } catch CmuxError.launchFailed {
            // 場所はあるが起動できない（消えた・実行できない）。ログインの確かめも起動できないので、見つからない扱い
            throw Failure.ghNotFound
        } catch {
            let code: Int32
            if case CmuxError.failed(let c) = error { code = c } else { code = -1 }
            do { _ = try runProcess(gh, ["auth", "status", "--hostname", "github.com"], timeout: authTimeout) }
            catch CmuxError.timedOut { throw Failure.timedOut }
            catch { throw Failure.notLoggedIn }
            throw Failure.failed(exitCode: code)
        }
    }

    /// gh issue list --json の返事（配列）を読む。1件でも形が違えば unreadable
    public static func parse(listJSON data: Data) throws -> [Issue] {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { throw Failure.unreadable }
        return try array.map { try issue($0) }
    }

    /// gh issue view --json の返事（1件）を読む
    public static func parse(issueJSON data: Data) throws -> Issue {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw Failure.unreadable }
        return try issue(object)
    }

    static func issue(_ value: Any) throws -> Issue {
        guard let d = value as? [String: Any], let me = ref(d) else { throw Failure.unreadable }
        var parent: Ref?
        if let p = d["parent"], !(p is NSNull) {
            guard let r = ref(p) else { throw Failure.unreadable }
            parent = r
        }
        var children: [Ref] = []
        var total = 0
        if let s = d["subIssues"], !(s is NSNull) {
            guard let s = s as? [String: Any], let nodes = s["nodes"] as? [Any] else { throw Failure.unreadable }
            children = try nodes.map { guard let r = ref($0) else { throw Failure.unreadable }; return r }
            total = s["totalCount"] as? Int ?? children.count
        }
        let completed = (d["subIssuesSummary"] as? [String: Any])?["completed"] as? Int ?? 0
        let labels = (d["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        return Issue(number: me.number, title: me.title, state: me.state, labels: labels,
                     url: (d["url"] as? String).flatMap(URL.init(string:)), parent: parent,
                     subIssues: children, subIssuesTotal: max(total, children.count), subIssuesCompleted: completed,
                     tasks: taskLines(d["body"] as? String ?? ""))
    }

    /// 番号・題・状態（OPEN・CLOSED）があれば Ref。ほかの形は nil
    static func ref(_ value: Any) -> Ref? {
        guard let d = value as? [String: Any], let number = d["number"] as? Int, number > 0,
              let title = d["title"] as? String,
              let state = (d["state"] as? String).flatMap({ State(rawValue: $0.lowercased()) }) else { return nil }
        return Ref(number: number, title: title, state: state)
    }

    /// 本文から `- [ ]`・`- [x]`（`*`・`+`、字下げ、`[X]` も）の行を読む。コードの囲みの中は読まない。
    /// 囲みは、開いた記号（` か ~ を3つ以上）と長さを覚え、同じ記号が同じ長さ以上並ぶだけの行で閉じる（317番 必須2）
    public static func taskLines(_ body: String) -> [TaskLine] {
        var result: [TaskLine] = []
        var fence: (mark: Character, length: Int)?
        for raw in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                let run = line.prefix { $0 == open.mark }.count
                if run >= open.length, line.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
                continue
            }
            if let mark = line.first, mark == "`" || mark == "~" {
                let run = line.prefix { $0 == mark }.count
                if run >= 3 { fence = (mark, run); continue }
            }
            guard line.count >= 5, ["-", "*", "+"].contains(line.first!) else { continue }
            let afterBullet = line.dropFirst()
            guard afterBullet.hasPrefix(" [") else { continue }
            let mark = afterBullet.dropFirst(2).first
            guard let mark, [" ", "x", "X"].contains(mark), afterBullet.dropFirst(3).hasPrefix("]") else { continue }
            var rest = String(afterBullet.dropFirst(4))
            guard rest.isEmpty || rest.first == " " else { continue }
            rest = rest.trimmingCharacters(in: .whitespaces)
            var number: Int?
            if rest.hasPrefix("#") {
                let digits = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
                let after = rest.dropFirst(1 + digits.count)
                if !digits.isEmpty, after.isEmpty || after.first == " ", let n = Int(digits), n > 0 {
                    number = n
                    rest = after.trimmingCharacters(in: .whitespaces)
                }
            }
            result.append(TaskLine(checked: mark != " ", issueNumber: number, text: rest))
        }
        return result
    }
}
