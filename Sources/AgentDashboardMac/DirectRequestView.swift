import DashboardCore
import SwiftUI

struct DirectRequestView: View {
    let request: PendingRequest
    let answer: (RequestKey, [String: [String]]) async throws -> Void
    let decide: (RequestKey, Bool) async throws -> Void
    /// 「このワークスペースでは許可」（#130）
    let allowInWorkspace: (RequestKey) async throws -> Void

    let close: () -> Void

    var body: some View {
        Contents(request: request, answer: answer, decide: decide, allowInWorkspace: allowInWorkspace, close: close).id(request.key)
    }

    private struct Contents: View {
        let request: PendingRequest
        let answer: (RequestKey, [String: [String]]) async throws -> Void
        let decide: (RequestKey, Bool) async throws -> Void
        let allowInWorkspace: (RequestKey) async throws -> Void
        let close: () -> Void
        @State private var selections: [String: [String]] = [:]
        @State private var other: [String: String] = [:]
        @State private var busy = false
        @State private var submitted = false
        @State private var failure: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                switch request.kind {
                case .unsupported(let name): Text(verbatim: name)
                case let .permission(tool, command, cwd, detail, allowable):
                    Text("\(tool) の実行を許可しますか？").font(.headline)
                    if let cwd { Text(verbatim: cwd).font(.caption.monospaced()) }
                    if let command { Text(verbatim: command).font(.body.monospaced()).textSelection(.enabled) }
                    if let detail { Text(verbatim: detail).foregroundStyle(.secondary) }
                    // アプリが決めずに持ち主に回した理由（PermissionTriage。決まった文）
                    if case let .human(reason, highRisk)? = request.triage {
                        Label { Text(verbatim: reason) } icon: { Image(systemName: highRisk ? "exclamationmark.triangle" : "person") }
                            .font(.caption)
                            .foregroundStyle(highRisk ? DashboardTheme.pink : DashboardTheme.muted)
                    }
                    // AI の説明（PermissionJudge）。AI の文なので、一覧には出さず、ここだけに出す
                    if let advice = request.advice { AdviceView(advice: advice) }
                    HStack {
                        Button("拒否") { run { try await decide(request.key, false) } }
                        Button("今回だけ許可") { run { try await decide(request.key, true) } }.disabled(!allowable)
                        // 同じ種類を、このワークスペースでは次から許可する（注意・作業フォルダの外のものには出さない）
                        if let rule = request.workspaceRule {
                            Button("このワークスペースでは許可") { run { try await allowInWorkspace(request.key) } }
                                .help("今回を許可し、このワークスペースでは次から「\(rule)」の確認をアプリが許可します（アプリを開き直すと忘れます。見出しの「許可した種類」から外せます）")
                        }
                    }
                case .question(let questions):
                    ForEach(questions, id: \.id) { q in
                        if let header = q.header { Text(header).font(.caption) }
                        Text(verbatim: q.text).font(.headline)
                        ForEach(q.options, id: \.self) { option in
                            let chosen = selections[q.id] ?? []
                            Button {
                                other[q.id] = nil
                                if q.multiSelect {
                                    selections[q.id] = chosen.contains(option) ? chosen.filter { $0 != option } : chosen + [option]
                                } else { selections[q.id] = [option] }
                            } label: {
                                Label(option, systemImage: chosen.contains(option) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        if q.allowsOther {
                            let binding = Binding(get: { other[q.id] ?? "" }, set: { other[q.id] = $0; selections[q.id] = nil })
                            if q.isSecret { SecureField("回答", text: binding) }
                            else { TextField(q.options.isEmpty ? "回答" : "選択肢のほかの答えを書く", text: binding) }
                        }
                    }
                    let values = selections.merging(other.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.mapValues { [$0] }) { _, new in new }
                    Button("回答を送信") { run { try await answer(request.key, values) } }
                        .disabled(!questions.allSatisfy { values[$0.id]?.isEmpty == false })
                }
                if let failure { Text(failure).foregroundStyle(DashboardTheme.pink) }
                Button("閉じる (Esc)", action: close)
                    .buttonStyle(DashboardButtonStyle(primary: false))
            }
            .disabled(busy || submitted)
            .background {
                ConfirmationKeys(confirm: nil, cancel: close, canCancel: {
                    !busy && !submitted && (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                })
            }
        }

        private func run(_ action: @escaping () async throws -> Void) {
            guard !busy && !submitted else { return }
            busy = true
            Task {
                defer { busy = false }
                do { try await action(); submitted = true; other.removeAll() }
                catch { failure = (error as? PairHubError)?.description ?? "要求に回答できませんでした。" }
            }
        }
    }
}

/// AI の説明（なぜ持ち主に回したか・許可したときのよいところと気をつけるところ）
private struct AdviceView: View {
    let advice: PermissionAdvice

    var body: some View {
        switch advice.state {
        case .judging:
            Label("AI が見ています…", systemImage: "sparkles").font(.caption).foregroundStyle(DashboardTheme.muted)
        case .failed:
            Label("AI の説明を得られませんでした", systemImage: "sparkles").font(.caption).foregroundStyle(DashboardTheme.muted)
        case .done:
            VStack(alignment: .leading, spacing: 4) {
                Label("AI の説明（AI が書いた文です。うのみにしないでください）", systemImage: "sparkles")
                    .font(.caption).foregroundStyle(DashboardTheme.muted)
                if let why = advice.why { Text(verbatim: why) }
                if !advice.pros.isEmpty {
                    Text("許可したときのよいところ").font(.caption.bold())
                    ForEach(Array(advice.pros.enumerated()), id: \.offset) { Text(verbatim: "・" + $0.element).font(.caption) }
                }
                if !advice.cons.isEmpty {
                    Text("許可したときに気をつけるところ").font(.caption.bold()).foregroundStyle(DashboardTheme.pink)
                    ForEach(Array(advice.cons.enumerated()), id: \.offset) { Text(verbatim: "・" + $0.element).font(.caption) }
                }
            }
        }
    }
}
