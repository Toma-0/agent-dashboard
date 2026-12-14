import DashboardCore
import SwiftUI

/// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）。
/// 読むだけと分かる許可の求めはアプリが許可するので（PermissionTriage）、ここに出るのは持ち主が決めるものだけ。
/// 実行許可は行ごとに反映する。質問には各ワークスペースの画面で答える。
struct HumanInboxSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var direct: DirectModel
    @State private var burstID: UUID?
    @State private var applying = Set<RequestKey>()
    @State private var feedback: String?
    let open: (PairState, PendingRequest) -> Void

    private struct Row: Identifiable {
        let pair: PairState
        let request: PendingRequest
        var id: RequestKey { request.key }
    }

    /// 気をつけてほしいもの → 古い順
    private var rows: [Row] {
        direct.pairs.flatMap { pair in pair.members.flatMap(\.pending).map { Row(pair: pair, request: $0) } }
            .sorted { a, b in
                let ra = Self.highRisk(a.request), rb = Self.highRisk(b.request)
                if ra != rb { return ra }
                return (a.request.date ?? .distantPast) < (b.request.date ?? .distantPast)
            }
    }

    static func highRisk(_ request: PendingRequest) -> Bool {
        if case .human(_, true)? = request.triage { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("判断待ち").font(.title2.bold())
            Text("許可は今回の1件だけに適用されます。質問には「開く」から回答できます。")
                .font(.caption)
                .foregroundStyle(DashboardTheme.muted)
            let list = rows
            if list.isEmpty {
                Text("判断待ちはありません。").foregroundStyle(DashboardTheme.muted)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(list) { row in rowView(row) }
                }
                .padding(.vertical, 6)
            }
            .padding(.horizontal, 10)
            .dashboardSurface()
            if let feedback { Text(feedback).font(.callout).foregroundStyle(DashboardTheme.muted) }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 760, height: 540)
        .onChange(of: direct.decisionBurst?.id) { _, id in burstID = id }
        .overlay {
            if let burstID {
                DecisionBurstOverlay()
                    .id(burstID)
                    .allowsHitTesting(false)
            }
        }
    }

    private func decide(_ row: Row, allow: Bool) {
        guard applying.insert(row.id).inserted else { return }
        feedback = nil
        Task {
            defer { applying.remove(row.id) }
            do {
                try await direct.decideCurrent(row.request, allow: allow)
            } catch PairHubError.staleRequest, PairHubError.staleTarget, PairHubError.notFound {
                feedback = "依頼が変わったため反映しませんでした。"
            } catch {
                feedback = "反映を確認できませんでした。会話で状態を確認してください。"
            }
        }
    }

    private func rowView(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if Self.highRisk(row.request) {
                        Text("注意").font(.caption.bold()).foregroundStyle(DashboardTheme.pink)
                    }
                    Text(verbatim: "\(row.pair.name) / \(row.pair.displayName(row.request.key.target))").font(.headline)
                }
                // 実行内容は詳細を展開したときだけ表示する。
                switch row.request.kind {
                case let .permission(tool, command, cwd, detail, _):
                    Text("実行許可待ち").font(.subheadline.bold())
                    DisclosureGroup("実行内容") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: tool)
                            if let cwd { Text(verbatim: cwd) }
                            if let command { Text(verbatim: command) }
                            if let detail { Text(verbatim: detail) }
                        }
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .question:
                    Text("ユーザーの入力待ち").font(.subheadline.bold()).foregroundStyle(DashboardTheme.pink)
                case .unsupported:
                    Text("このアプリでは答えられない依頼").font(.subheadline)
                }
                if case let .human(reason, _)? = row.request.triage {
                    Text(verbatim: reason).font(.caption).foregroundStyle(DashboardTheme.muted)
                }
            }
            Spacer()
            if case .permission(_, _, _, _, let allowable) = row.request.kind {
                Button("許可") { decide(row, allow: true) }
                    .disabled(!allowable || applying.contains(row.id))
                    .help("今回の1件だけ許可")
                Button("拒否") { decide(row, allow: false) }
                    .disabled(applying.contains(row.id))
            }
            Button("開く") {
                dismiss()
                open(row.pair, row.request)
            }
            .buttonStyle(DashboardButtonStyle(primary: false))
            .disabled(applying.contains(row.id))
        }
        .padding(.vertical, 4)
    }
}
