import DashboardCore
import SwiftUI

/// 残りの作業（選んでいるワークスペースのフォルダの GitHub リポジトリの、開いている issue）を、親 → 子の形で出す（#22）。読むだけ。
/// 読み込みは IssueBoard（#21）。gh を待つので、画面の外で読む
struct IssueBoardSheet: View {
    /// 開いたときに選んでいたワークスペース（無ければ nil）
    let workspaceName: String?
    let folder: String?
    @Environment(\.dismiss) private var dismiss
    @State private var repository: String?
    @State private var board: IssueBoard.Board?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("残りの作業").font(.title2.bold())
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("読み込み中") }
                Button("読み直す") { Task { await load() } }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .disabled(loading)
            }
            Text(verbatim: (workspaceName.map { $0 + " · " } ?? "") + "GitHub · " + (repository ?? "—") + " · 開いている issue（古い順）")
                .font(.caption)
                .foregroundStyle(DashboardTheme.muted)
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            if let board {
                if board.mayBeTruncated {
                    Text("\(board.limit) 件より多いかもしれません。続きは GitHub で見てください。")
                        .font(.caption)
                        .foregroundStyle(DashboardTheme.warning)
                }
                let rows = IssueBoardRows.make(board, repository: repository ?? "")
                if rows.isEmpty && !loading {
                    Text("開いている issue はありません。").foregroundStyle(DashboardTheme.muted)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in IssueBoardRowView(row: row) }
                    }
                    .padding(.vertical, 4)
                }
                .padding(.horizontal, 10)
                .dashboardSurface()
            }
            Spacer(minLength: 0)
            HStack {
                Text("「取りかかり済み」は親の作業の行のチェック。終わりは issue が閉じたこと")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.muted)
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 540)
        .task { await load() }
    }

    @MainActor
    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let folder = folder
            let repository = try await Task.detached(priority: .userInitiated) { try IssueBoard.repository(forFolder: folder) }.value
            if repository != self.repository { board = nil }
            self.repository = repository
            board = try await Task.detached(priority: .userInitiated) { try IssueBoard.list(state: .open, repository: repository) }.value
            error = nil
        } catch let failure as IssueBoard.Failure {
            error = failure.description
        } catch {
            self.error = "issue を読めませんでした。"
        }
    }
}

/// 一覧の1行
struct IssueBoardRow: Identifiable, Equatable {
    let number: Int
    let title: String
    /// 0 が頭。子は1つずつ深くなる
    let depth: Int
    let closed: Bool
    /// 親の本文の作業の行に、チェックが入っている
    let started: Bool
    /// 子の数（閉じた数 / 全部）。子が無ければ nil
    let progress: String?
    /// 子が全部は届いていない（GitHub で見る）
    let childrenTruncated: Bool
    let url: URL?

    var id: Int { number }
}

enum IssueBoardRows {
    /// 頭（Board.roots）を古い順に並べ、それぞれの下に子を GitHub の並び順で入れる。
    /// 一覧に居ない子（閉じた子など）は、親の子の一覧にある形だけで出す。同じ issue は2回出さない
    static func make(_ board: IssueBoard.Board, repository: String) -> [IssueBoardRow] {
        var rows: [IssueBoardRow] = []
        var seen: Set<Int> = []

        func started(_ number: Int, parent: IssueBoard.Issue?) -> Bool {
            parent?.tasks.contains { $0.issueNumber == number && $0.checked } ?? false
        }

        func add(_ issue: IssueBoard.Issue, depth: Int, parent: IssueBoard.Issue?) {
            guard seen.insert(issue.number).inserted else { return }
            rows.append(IssueBoardRow(
                number: issue.number, title: issue.title, depth: depth, closed: issue.state == .closed,
                started: started(issue.number, parent: parent),
                progress: issue.subIssuesTotal > 0 ? "\(issue.subIssuesCompleted)/\(issue.subIssuesTotal)" : nil,
                childrenTruncated: issue.subIssuesTruncated,
                url: issue.url ?? link(issue.number, repository: repository)))
            for child in issue.subIssues {
                if let full = board.issue(child.number) {
                    add(full, depth: depth + 1, parent: issue)
                } else if seen.insert(child.number).inserted {
                    rows.append(IssueBoardRow(
                        number: child.number, title: child.title, depth: depth + 1, closed: child.state == .closed,
                        started: started(child.number, parent: issue), progress: nil, childrenTruncated: false,
                        url: link(child.number, repository: repository)))
                }
            }
        }

        for root in board.roots.sorted(by: { $0.number < $1.number }) {
            add(root, depth: 0, parent: root.parent.flatMap { board.issue($0.number) })
        }
        return rows
    }

    static func link(_ number: Int, repository: String) -> URL? {
        repository.isEmpty ? nil : URL(string: "https://github.com/\(repository)/issues/\(number)")
    }
}

private struct IssueBoardRowView: View {
    let row: IssueBoardRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "#\(row.number)")
                .monospacedDigit()
                .foregroundStyle(row.closed ? DashboardTheme.muted : DashboardTheme.sky)
            Text(verbatim: row.title)
                .foregroundStyle(row.closed ? DashboardTheme.muted : DashboardTheme.ink)
                .strikethrough(row.closed)
                .lineLimit(2)
            Spacer(minLength: 8)
            if row.closed {
                badge("閉じた", color: DashboardTheme.muted)
            } else if row.started {
                badge("取りかかり済み", color: DashboardTheme.mint)
            }
            if let progress = row.progress {
                Text(verbatim: progress + (row.childrenTruncated ? "（一部）" : ""))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(DashboardTheme.muted)
                    .help("閉じた子の数 / 子の数")
            }
            if let url = row.url {
                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                    .help("GitHub で開く")
                    .accessibilityLabel("#\(row.number) を GitHub で開く")
            }
        }
        .padding(.leading, CGFloat(row.depth) * 18)
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(color.opacity(0.7)))
    }
}
