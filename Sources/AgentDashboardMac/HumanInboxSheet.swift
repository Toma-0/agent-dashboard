import DashboardCore
import SwiftUI

/// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）。
/// 読むだけと分かる許可の求めはアプリが許可するので（PermissionTriage）、ここに出るのは持ち主が決めるものだけ。
/// 答えるのは今までどおり各ワークスペースの画面（DirectRequestView）で行う。ここは並べて、開くだけ
struct HumanInboxSheet: View {
    @Environment(\.dismiss) private var dismiss
    let pairs: [PairState]
    let open: (PairState, PendingRequest) -> Void

    private struct Row: Identifiable {
        let pair: PairState
        let request: PendingRequest
        var id: RequestKey { request.key }
    }

    /// 気をつけてほしいもの → 古い順
    private var rows: [Row] {
        pairs.flatMap { pair in pair.members.flatMap(\.pending).map { Row(pair: pair, request: $0) } }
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
            Text("読むだけと分かる許可はアプリが済ませています。ここには、持ち主が決めるものだけが並びます")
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
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 520)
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
                // 一覧には決まった文だけを出す（命令・場所・道具の名前は子が渡す値なので、中身は「開く」で今までの確かめる画面で見る。AGENTS.md 10・PR #77 の指摘）
                switch row.request.kind {
                case .permission:
                    Text("実行の許可").font(.subheadline)
                case .question:
                    Text("質問への回答").font(.subheadline)
                case .unsupported:
                    Text("このアプリでは答えられない依頼").font(.subheadline)
                }
                if case let .human(reason, _)? = row.request.triage {
                    Text(verbatim: reason).font(.caption).foregroundStyle(DashboardTheme.muted)
                }
            }
            Spacer()
            Button("開く") {
                dismiss()
                open(row.pair, row.request)
            }
            .buttonStyle(DashboardButtonStyle(primary: false))
        }
        .padding(.vertical, 4)
    }
}
