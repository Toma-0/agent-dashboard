import DashboardCore
import SwiftUI

/// AI が plan.sh で見せた予定の命令を、1件ずつ見てチェックし、まとめて承認する（#132）。
/// - 先に承認できるのは、オートモードと同じ範囲（注意・作業フォルダの外でない）ものだけ。ほかは「その時に聞く」と出し、チェックできない
/// - チェックは、はじめは全部外す（持ち主が1件ずつ見て入れる）。承認済みのものだけ、はじめから入れて出す
/// - 承認すると、前の承認は置き換わる。字まで同じ命令の確認だけ、アプリが許可する
struct PlanButton: View {
    let member: MemberState
    let title: String
    let approve: (TargetKey, [String], [String]) async throws -> Void
    @State private var showing = false

    var body: some View {
        if !member.plan.isEmpty {
            let approved = member.plan.filter(\.approved).count
            Button { showing = true } label: {
                Label("予定 \(approved)/\(member.plan.count)", systemImage: approved > 0 ? "checklist.checked" : "checklist")
            }
            .help("AI がこれからやる予定の命令を見て、まとめて承認する")
            .accessibilityLabel("\(title) の予定の命令を見る")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                PlanApprovalView(member: member, title: title, approve: approve) { showing = false }
            }
        }
    }
}

struct PlanApprovalView: View {
    let member: MemberState
    let title: String
    let approve: (TargetKey, [String], [String]) async throws -> Void
    let close: () -> Void
    @State private var checked: Set<String>
    @State private var busy = false
    @State private var failure: String?

    init(member: MemberState, title: String, approve: @escaping (TargetKey, [String], [String]) async throws -> Void, close: @escaping () -> Void) {
        self.member = member
        self.title = title
        self.approve = approve
        self.close = close
        _checked = State(initialValue: Set(member.plan.filter(\.approved).map(\.command)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(title) の予定の命令").font(.headline)
            Text("1件ずつ見て、先に許可してよいものにチェックを入れてください。字まで同じ命令の確認だけ、アプリが許可します。注意のもの・作業フォルダの外のものは、その時に聞きます")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(member.plan, id: \.command) { item in
                        if item.approvable {
                            Toggle(isOn: Binding(get: { checked.contains(item.command) },
                                                 set: { on in if on { checked.insert(item.command) } else { checked.remove(item.command) } })) {
                                Text(verbatim: item.command).font(.body.monospaced()).textSelection(.enabled)
                            }
                            .toggleStyle(.checkbox)
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "person").foregroundStyle(DashboardTheme.pink)
                                Text(verbatim: item.command).font(.body.monospaced()).foregroundStyle(DashboardTheme.muted)
                                Text("その時に聞く").font(.caption).foregroundStyle(DashboardTheme.pink)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
            if let failure { Text(failure).foregroundStyle(DashboardTheme.pink) }
            HStack {
                Button("閉じる", action: close).buttonStyle(DashboardButtonStyle(primary: false))
                Spacer()
                Button(checked.isEmpty ? "承認を外す" : "チェックした \(checked.count) 件を承認") {
                    guard !busy else { return }
                    busy = true
                    // 予定の順に並べて渡す
                    let commands = member.plan.map(\.command).filter(checked.contains)
                    Task {
                        defer { busy = false }
                        do { try await approve(member.target, commands, member.plan.map(\.command)); close() }
                        catch { failure = (error as? PairHubError)?.description ?? "承認できませんでした。" }
                    }
                }
                .buttonStyle(DashboardButtonStyle(primary: true))
            }
        }
        .disabled(busy)
        .padding(16)
        .frame(width: 460)
    }
}
