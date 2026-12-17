import Foundation

/// ワークスペースのフォルダのコミットの履歴を、ブランチの線つき（Fork・VS Code の Git Graph のような形）で読む。
/// チェリーピック・リバートは、アプリが git を書き換えずに、ワークスペースの AI メンバーに頼む文を作る（ユーザーさんが選んだ形）。
/// 子はフォルダの .git を書き換えられるので、囲いの外のアプリが git を書き換えると、リンク・ハードリンク・設定を通して
/// フォルダの外に書かされることがある（Codex のセキュリティの指摘）。AI は自分の囲いの中で git を動かす
/// - 読むのは、ブランチ・リモートのブランチ・タグ・HEAD から届くコミット（stash は入れない）
/// - git は Worktree と同じ囲い（sandbox-exec・フックと fsmonitor を止める・フィルタを止める）の中で動かす
/// - git の出力・エラーの文は、失敗の文に入れない（決まった文だけ）
/// - ここで動かす git は読むだけ
/// git を待つので、画面の外から呼ぶ
public enum CommitGraph {
    /// 読むコミットの数の上限
    public static let maxCommits = 300

    public struct Commit: Identifiable, Equatable, Sendable {
        public let id: String
        /// 親のコミット（1つ目が元のブランチ側。マージなら2つ以上。最初のコミットは空）
        public let parents: [String]
        public let date: String
        public let author: String
        /// このコミットを指すブランチ・タグ（「HEAD -> main」「origin/main」「tag: v1」など、git の %D を , で分けたもの）
        public let refs: [String]
        /// refs と同じ並びで、ブランチなら名前（リモートの名前を外したもの。「origin/feat」なら「feat」）、ブランチでなければ nil
        public let branches: [String?]
        public let subject: String

        public init(id: String, parents: [String], date: String, author: String, refs: [String], branches: [String?]? = nil, subject: String) {
            self.id = id
            self.parents = parents
            self.date = date
            self.author = author
            self.refs = refs
            self.branches = branches ?? refs.map { _ in nil }
            self.subject = subject
        }
    }

    /// 1行の中の線。列の番号（左から 0）と、線の色の番号
    public struct Segment: Equatable, Sendable {
        public let from: Int
        public let to: Int
        public let color: Int

        public init(from: Int, to: Int, color: Int) {
            self.from = from
            self.to = to
            self.color = color
        }
    }

    /// 履歴の1行（1つのコミット）
    public struct Row: Identifiable, Equatable, Sendable {
        public let commit: Commit
        /// 点を置く列
        public let lane: Int
        public let color: Int
        /// 行の上の端から点の高さまでの線（from は上の端の列、to は点の高さの列）
        public let up: [Segment]
        /// 点の高さから行の下の端までの線（from は点の高さの列、to は下の端の列）
        public let down: [Segment]
        /// この行で使う列の数
        public let width: Int
        public var id: String { commit.id }
    }

    public struct Graph: Equatable, Sendable {
        public let rows: [Row]
        /// 今の HEAD（まだコミットが無ければ nil）
        public let head: String?
        /// 読んだコミットのうち、HEAD から届くもの（リバートできる。チェリーピックしても変わらない）
        public let inHead: Set<String>
        /// チェリーピック・リバートが途中で止まっているか
        public let stopped: Action?
        /// 積んだブランチ（stack）。コミット ID ごとに、そのコミットを指すブランチのうち積んであるものの名前
        public let stacked: [String: Set<String>]
    }

    public enum Action: String, Equatable, Sendable {
        case cherryPick, revert

        public var title: String {
            switch self {
            case .cherryPick: return "チェリーピック"
            case .revert: return "リバート"
            }
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case gitMissing
        case notRepository
        case readFailed

        public var description: String {
            switch self {
            case .gitMissing: return "git が見つかりません"
            case .notRepository: return "ワークスペースのフォルダは git のリポジトリではありません"
            case .readFailed: return "履歴を読み込めませんでした。"
            }
        }
    }

    // MARK: - 読む

    /// 線つきの履歴を読む
    public static func read(folder: URL) throws -> Graph {
        guard Worktree.gitAvailable else { throw Failure.gitMissing }
        guard Worktree.repositoryRoot(of: folder) != nil else { throw Failure.notRepository }
        let head = WorkspaceChanges.baseCommit(of: folder)
        let stopped = inProgress(folder: folder)
        // 今のブランチにまだコミットが無い（unborn）ときは HEAD を外して、ほかのブランチだけ読む
        let revisions = ["--branches", "--remotes", "--tags"] + (head == nil ? [] : ["HEAD"])
        let output: String
        do {
            output = try Worktree.runGit(["-C", folder.path, "log"] + revisions + [
                                         "--date-order", "--decorate=full", "--no-show-signature", "--no-color", "-z", "-n", String(maxCommits),
                                         "--format=%H%x00%P%x00%cs%x00%an%x00%D%x00%s", "--"], timeout: 15)
        } catch { throw Failure.readFailed }
        let commits = try parseLog(output)
        return Graph(rows: layout(commits), head: head, inHead: head.map { ancestors(of: $0, in: commits) } ?? [], stopped: stopped,
                     stacked: stacked(commits))
    }

    /// git log の出力（-z と %x00 で区切った 6 つの欄が 1 件）を読む。ID の形が違えば throw
    public static func parseLog(_ text: String) throws -> [Commit] {
        let fields = text.split(separator: "\0", omittingEmptySubsequences: false)
        var commits: [Commit] = []
        var i = 0
        while i + 5 < fields.count {
            let id = String(fields[i])
            let parents = fields[i + 1].split(separator: " ").map(String.init)
            guard WorkspaceChanges.isCommitId(id), parents.allSatisfy(WorkspaceChanges.isCommitId) else { throw Failure.readFailed }
            let refs = fields[i + 4].components(separatedBy: ", ").filter { !$0.isEmpty }.map(decoration)
            commits.append(Commit(id: id, parents: parents, date: String(fields[i + 2]), author: String(fields[i + 3].prefix(100)),
                                  refs: refs.map { String($0.display.prefix(100)) }, branches: refs.map { $0.branch },
                                  subject: String(fields[i + 5].prefix(300))))
            i += 6
        }
        return commits
    }

    /// %D の1つ（--decorate=full の形）を、見せる名前（「HEAD -> main」「origin/main」「tag: v1」）と、ブランチの名前に分ける。
    /// ブランチの名前は、ローカル（refs/heads/）はそのまま、リモート（refs/remotes/<リモート>/）はリモートの名前を外したもの。
    /// リモートの名前に / が入っていると、最初の / までをリモートの名前とみなす（推測で分ける）。ブランチでなければ nil
    public static func decoration(_ text: String) -> (display: String, branch: String?) {
        var name = text
        var prefix = ""
        if name.hasPrefix("tag: ") {
            name.removeFirst(5)
            if name.hasPrefix("refs/tags/") { name.removeFirst(10) }
            return ("tag: " + name, nil)
        }
        if name.hasPrefix("HEAD -> ") {
            prefix = "HEAD -> "
            name.removeFirst(8)
        }
        if name.hasPrefix("refs/heads/") {
            name.removeFirst(11)
            return (prefix + name, name.isEmpty ? nil : name)
        }
        if name.hasPrefix("refs/remotes/") {
            name.removeFirst(13)
            let parts = name.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, parts[1] != "HEAD" else { return (prefix + name, nil) }
            return (prefix + name, String(parts[1]))
        }
        if name.hasPrefix("refs/") { name.removeFirst(5) }
        return (prefix + name, nil)
    }

    /// 積む元にならないブランチ（ふつうの土台）
    public static let baseBranches: Set<String> = ["main", "master"]

    /// 積んだブランチ（stack）を git だけで決める（PR は見ない。ユーザーさんが選んだ形）。
    /// main・master 以外のほかのブランチの先のコミットが、親をたどって届くところにあれば、そのブランチは積んである。
    /// ただし main・master から届くコミット（もう土台に入ったもの）の上は積んだとみなさない。
    /// 同じ名前のローカルとリモート（feat と origin/feat）は同じブランチとみなす。読んだコミット（新しい 300 件）の中だけで決める
    public static func stacked(_ commits: [Commit]) -> [String: Set<String>] {
        var tips: [(id: String, branch: String)] = []
        for commit in commits {
            for branch in Set(commit.branches.compactMap { $0 }) { tips.append((commit.id, branch)) }
        }
        var reach: [String: Set<String>] = [:]
        func reachable(_ id: String) -> Set<String> {
            if let known = reach[id] { return known }
            let found = ancestors(of: id, in: commits)
            reach[id] = found
            return found
        }
        let base = tips.filter { baseBranches.contains($0.branch) }.reduce(into: Set<String>()) { $0.formUnion(reachable($1.id)) }
        let under = tips.filter { !baseBranches.contains($0.branch) && !base.contains($0.id) }
        var result: [String: Set<String>] = [:]
        for tip in tips where !baseBranches.contains(tip.branch) {
            let below = reachable(tip.id)
            if under.contains(where: { $0.branch != tip.branch && $0.id != tip.id && below.contains($0.id) }) {
                result[tip.id, default: []].insert(tip.branch)
            }
        }
        return result
    }

    /// 線の置き方を決める（新しい順・親より子が先の並びで渡す）。
    /// 列ごとに「次に来るはずのコミット」を覚えて、コミットはそれを待っている列に置く。
    /// 1つ目の親は同じ列で続け、2つ目からの親は空いた列（無ければ右に足した列）に分ける。
    /// 同じ親を待つ列が2つあれば、その親のところで1つにまとまる
    public static func layout(_ commits: [Commit]) -> [Row] {
        var lanes: [String?] = []
        var colors: [Int] = []
        var nextColor = 0
        var rows: [Row] = []
        func freeLane() -> Int {
            if let free = lanes.firstIndex(where: { $0 == nil }) { return free }
            lanes.append(nil)
            colors.append(0)
            return lanes.count - 1
        }
        for commit in commits {
            let before = lanes
            let beforeColors = colors
            let node: Int
            if let waiting = lanes.firstIndex(where: { $0 == commit.id }) {
                node = waiting
            } else {
                // どの列も待っていない（ブランチの先頭）。新しい色で置く
                node = freeLane()
                colors[node] = nextColor
                nextColor += 1
            }
            let color = colors[node]
            var up: [Segment] = []
            var through: [Segment] = []
            for (index, waiting) in before.enumerated() {
                guard let waiting else { continue }
                if waiting == commit.id {
                    up.append(Segment(from: index, to: node, color: beforeColors[index]))
                    lanes[index] = nil
                } else {
                    // このコミットを通り過ぎる列
                    up.append(Segment(from: index, to: index, color: beforeColors[index]))
                    through.append(Segment(from: index, to: index, color: beforeColors[index]))
                }
            }
            lanes[node] = nil
            var down: [Segment] = []
            for (n, parent) in commit.parents.enumerated() {
                if let existing = lanes.firstIndex(where: { $0 == parent }) {
                    // ほかの列がもう待っている親には、その列へつなぐ
                    down.append(Segment(from: node, to: existing, color: colors[existing]))
                } else if n == 0 {
                    lanes[node] = parent
                    down.append(Segment(from: node, to: node, color: color))
                } else {
                    let lane = freeLane()
                    lanes[lane] = parent
                    colors[lane] = nextColor
                    nextColor += 1
                    down.append(Segment(from: node, to: lane, color: colors[lane]))
                }
            }
            while let last = lanes.last, last == nil {
                lanes.removeLast()
                colors.removeLast()
            }
            rows.append(Row(commit: commit, lane: node, color: color, up: up, down: through + down,
                            width: max(before.count, lanes.count, node + 1)))
        }
        return rows
    }

    /// 読んだコミットのうち、head から親をたどって届くもの（head も入る）
    public static func ancestors(of head: String, in commits: [Commit]) -> Set<String> {
        let parents = Dictionary(commits.map { ($0.id, $0.parents) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        var stack = [head]
        while let id = stack.popLast() {
            guard parents[id] != nil, seen.insert(id).inserted else { continue }
            stack.append(contentsOf: parents[id] ?? [])
        }
        return seen
    }

    // MARK: - チェリーピック・リバート（AI に頼む）

    /// チェリーピック・リバートが途中で止まっているか（止まっていない・読めないときは nil）
    public static func inProgress(folder: URL) -> Action? {
        if exists("CHERRY_PICK_HEAD", folder: folder) { return .cherryPick }
        if exists("REVERT_HEAD", folder: folder) { return .revert }
        return nil
    }

    private static func exists(_ ref: String, folder: URL) -> Bool {
        (try? Worktree.runGit(["-C", folder.path, "rev-parse", "--verify", "--quiet", ref], timeout: 10)) != nil
    }

    /// AI メンバーに頼む文。ID の形でないものは入れない（nil）。題は入れない（子が書いた文を頼む文に混ぜない）。
    /// マージのコミットは 1 つ目の親と比べた変更を使う（-m 1。履歴の差分と同じ見方）
    public static func request(_ action: Action, commit: String, merge: Bool) -> String? {
        guard WorkspaceChanges.isCommitId(commit) else { return nil }
        let command = (action == .cherryPick ? "git cherry-pick" : "git revert --no-edit") + (merge ? " -m 1 " : " ") + commit
        let what = action == .cherryPick ? "今のブランチに取り込んで" : "打ち消すコミットを今のブランチに作って"
        return """
        このワークスペースのフォルダで、コミット \(commit) を\(what)ください（\(action.title)。`\(command)`）。
        - コミット前の変更があれば、始める前に教えてください（勝手に片づけない）。
        - ぶつかったら直さずに止めて、ぶつかったファイルを教えてください。
        """
    }

    /// 途中で止まったチェリーピック・リバートを中止してもらう文
    public static func abortRequest(_ action: Action) -> String {
        let command = action == .cherryPick ? "git cherry-pick --abort" : "git revert --abort"
        return "このワークスペースのフォルダで途中で止まっている\(action.title)を中止して、始める前に戻してください（`\(command)`）。"
    }
}
