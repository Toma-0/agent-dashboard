import DashboardCore
import SwiftUI

/// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）。
/// 読むだけと分かる許可の求めはアプリが許可するので（PermissionTriage）、ここに出るのは持ち主が決めるものだけ。
/// 実行許可は選んだ分だけ反映する。質問には各ワークスペースの画面で答える。
struct HumanInboxSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var direct: DirectModel
    @State private var choices: [RequestKey: (request: PendingRequest, allow: Bool)] = [:]
    @State private var applying = false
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
            Text("実行内容を確認して判断を選んでください。「保留」は送信しません。質問には「開く」から回答できます。")
                .font(.caption)
                .foregroundStyle(DashboardTheme.muted)
            let list = rows
            let selected = list.compactMap { choices[$0.id] }
            let allowed = selected.filter { $0.1 }.count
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
                Text("今回だけ許可 \(allowed) 件　拒否 \(selected.count - allowed) 件").monospacedDigit()
                Spacer()
                Button(applying ? "反映中…" : "まとめて反映") {
                    guard !applying else { return }
                    applying = true
                    feedback = nil
                    Task {
                        let result = await direct.applyDecisions(selected)
                        choices.removeAll()
                        feedback = "送信 \(result.sent) 件　対象外になった依頼 \(result.skipped) 件　送信を確認できない依頼 \(result.failed) 件"
                        applying = false
                    }
                }
                .buttonStyle(DashboardButtonStyle(primary: true))
                .disabled(selected.isEmpty)
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .disabled(applying)
        .interactiveDismissDisabled(applying)
        .onChange(of: rows.map(\.request)) { previous, current in
            guard !applying else { return }
            for old in previous where choices[old.key] != nil {
                let next = current.first { $0.key == old.key }
                if next?.date != old.date || next?.kind != old.kind || next?.triage != old.triage {
                    choices[old.key] = nil
                    feedback = "解決済み、または内容が変わった依頼を選択から外しました。"
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 540)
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
                    Text("質問への回答").font(.subheadline)
                case .unsupported:
                    Text("このアプリでは答えられない依頼").font(.subheadline)
                }
                if case let .human(reason, _)? = row.request.triage {
                    Text(verbatim: reason).font(.caption).foregroundStyle(DashboardTheme.muted)
                }
            }
            Spacer()
            if case .permission(_, _, _, _, let allowable) = row.request.kind {
                Picker("判断", selection: Binding<Bool?>(
                    get: { choices[row.id]?.allow },
                    set: { choices[row.id] = $0.map { (row.request, $0) }; feedback = nil }
                )) {
                    Text("保留").tag(Bool?.none)
                    Text("拒否").tag(Optional(false))
                    if allowable { Text("今回だけ許可").tag(Optional(true)) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
            Button("開く") {
                dismiss()
                open(row.pair, row.request)
            }
            .buttonStyle(DashboardButtonStyle(primary: false))
        }
        .padding(.vertical, 4)
    }
}
