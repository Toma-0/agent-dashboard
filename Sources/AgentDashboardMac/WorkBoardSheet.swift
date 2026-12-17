import DashboardCore
import SwiftUI
import UniformTypeIdentifiers

/// 組をまたいだ共有の作業表を見る・置く（#59・#66）。表の中身と鍵は WorkBoard（#65）。
/// ファイルを待つので、読む・書くは画面の外で行う。子への写し（board.json）は DirectSource の見回りが作る
struct WorkBoardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [WorkBoard.Item]?
    @State private var error: String?
    @State private var loading = false
    @State private var adding = false
    @State private var exporting = false
    @State private var exported = false
    @State private var title = ""
    @State private var text = ""
    @State private var added: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("作業表").font(.title2.bold())
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("読み込み中") }
                Button("ダウンロード") { Task { await exportBoard() } }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .help("全件を未完了から順に、引き継ぎ用の Markdown（.md）で保存します")
                    .disabled(exporting || loading || adding || items == nil)
                Button("読み直す") { Task { await load() } }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .disabled(loading)
            }
            Text("ワークスペースをまたいで分け合う作業。子は board.sh で取る（古い順）")
                .font(.caption)
                .foregroundStyle(DashboardTheme.muted)
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            else if exported { Text("作業表を保存しました。").font(.caption).foregroundStyle(DashboardTheme.muted) }
            if let items {
                let rows = WorkBoardRow.make(items)
                if rows.isEmpty && !loading {
                    Text("作業表は空です。").foregroundStyle(DashboardTheme.muted)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            WorkBoardRowView(row: row)
                            if row.id != rows.last?.id { Divider().opacity(0.4) }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .padding(.horizontal, 10)
                .dashboardSurface()
            }
            addForm
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 600)
        .task { await load() }
    }

    /// 作業を置く欄（置いた人はユーザーさん）
    private var addForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("作業を置く").font(.headline)
            TextField("題", text: $title)
                .textFieldStyle(.roundedBorder)
            TextEditor(text: $text)
                .font(.body)
                .frame(height: 72)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(DashboardTheme.muted.opacity(0.4)))
                .accessibilityLabel("中身")
            HStack {
                if let added {
                    Text("#\(added) を置きました").font(.caption).foregroundStyle(DashboardTheme.muted)
                }
                Spacer()
                if adding { ProgressView().controlSize(.small).accessibilityLabel("置いています") }
                Button("置く") { Task { await add() } }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .disabled(adding || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @MainActor
    private func exportBoard() async {
        guard !exporting else { return }
        exporting = true
        exported = false
        defer { exporting = false }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "作業表の引き継ぎ.md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try WorkBoard().handoffMarkdown().write(to: url, atomically: true, encoding: .utf8)
            }.value
            error = nil
            exported = true
        } catch {
            self.error = (error as? WorkBoard.Failure)?.description ?? "作業表を保存できませんでした。"
        }
    }

    @MainActor
    private func load() async {
        exported = false
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            items = try await Task.detached(priority: .userInitiated) { try WorkBoard().load() }.value
            error = nil
        } catch let failure as WorkBoard.Failure {
            error = failure.description
        } catch {
            self.error = "作業表を読めませんでした。"
        }
    }

    @MainActor
    private func add() async {
        guard !adding else { return }
        adding = true
        let newTitle = title, newText = text
        do {
            let item = try await Task.detached(priority: .userInitiated) {
                try WorkBoard().add(title: newTitle, text: newText, by: nil)
            }.value
            // 置いているあいだに打ち直した文は消さない
            if title == newTitle && text == newText {
                title = ""
                text = ""
            }
            added = item.number
            error = nil
        } catch {
            // 置けなかった理由を残す（読み直すと消えるので、読み直さない）。前の「置きました」も消す
            added = nil
            self.error = (error as? WorkBoard.Failure)?.description ?? "作業を置けませんでした。"
            adding = false
            return
        }
        adding = false
        await load()
    }
}

/// 一覧の1行（番号の順）
struct WorkBoardRow: Identifiable, Equatable {
    let number: Int
    let title: String
    let text: String
    let state: WorkBoard.State
    /// 「待ち」「取った: 組（a）」「終わり: 組（a）」
    let status: String
    /// 「置いた: ユーザーさん」「置いた: 組（b）」
    let addedBy: String

    var id: Int { number }

    static func make(_ items: [WorkBoard.Item]) -> [WorkBoardRow] {
        items.sorted { $0.number < $1.number }.map { item in
            let taker = item.takenBy.map(name) ?? "?"
            let status: String
            switch item.state {
            case .waiting: status = "待ち"
            case .taken: status = "取った: " + taker
            case .done: status = "終わり: " + taker
            }
            return WorkBoardRow(number: item.number, title: item.title, text: item.text, state: item.state,
                                status: status, addedBy: "置いた: " + (item.addedBy.map(name) ?? "ユーザーさん"))
        }
    }

    private static func name(_ owner: WorkBoard.Owner) -> String {
        (owner.pairName.isEmpty ? "名前の無いワークスペース" : owner.pairName) + "（\(owner.role)）"
    }
}

/// Linear 風の1行: 状態の丸・番号・題を1行に。押すと中身・置いた人が下に開く
struct WorkBoardRowView: View {
    let row: WorkBoardRow
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(DashboardTheme.muted)
                        .frame(width: 10)
                    stateIcon
                    Text(verbatim: "#\(row.number)").font(.callout.monospacedDigit()).foregroundStyle(DashboardTheme.muted)
                    Text(verbatim: row.title).font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .strikethrough(row.state == .done)
                    Spacer(minLength: 8)
                    Text(verbatim: row.status).font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(row.state == .taken ? DashboardTheme.warning : DashboardTheme.muted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("#\(row.number) \(row.title)、\(row.status)")
            .accessibilityHint(expanded ? "中身を閉じる" : "中身を開く")
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if !row.text.isEmpty {
                        Text(verbatim: row.text).font(.caption).foregroundStyle(DashboardTheme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: row.addedBy).font(.caption2).foregroundStyle(DashboardTheme.muted)
                }
                .padding(.leading, 36)
                .padding(.bottom, 4)
            }
        }
        .opacity(row.state == .done ? 0.6 : 1)
        .padding(.vertical, 6)
    }

    /// 待ち = 空の丸、取った = 半分の丸、終わり = 塗った丸にチェック
    @ViewBuilder private var stateIcon: some View {
        switch row.state {
        case .waiting:
            Image(systemName: "circle").foregroundStyle(DashboardTheme.muted)
                .accessibilityHidden(true)
        case .taken:
            Image(systemName: "circle.lefthalf.filled").foregroundStyle(DashboardTheme.warning)
                .accessibilityHidden(true)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(DashboardTheme.mint)
                .accessibilityHidden(true)
        }
    }
}
