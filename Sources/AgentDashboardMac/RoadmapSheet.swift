import DashboardCore
import SwiftUI

/// 全体の予定から AI が作った計画を、コミットログのように上から下へ見る。
/// - 計画は AI が roadmap.sh で書く（PairState.roadmap）。ここでは読むだけで、計画の中身は変えない
/// - 持ち主の担当のストーリーは、持ち主が OK したものだけワークスペースを作る（作成の画面を開き、入力欄にストーリーを入れる。送るのは持ち主）
/// - ほかの人の担当のストーリーは、AI にリマインドの下書きを頼み、持ち主が OK した下書きだけ Slack に送ってもらう
/// - 持ち主が決めたこと（作ったワークスペース・OK したリマインド）は RoadmapStore に控える。ファイルは画面の外で読み書きする
struct RoadmapSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var direct: DirectModel
    @State private var pairID: String?
    @State private var records: [String: RoadmapStore.Record] = [:]
    @State private var error: String?
    @State private var creating: CreateRequest?
    /// 新しいプロジェクトの場所（App と同じ控え）。その計画のワークスペースは PJM が作る
    @AppStorage("projectHubs") private var projectHubsText = ""
    /// 送るよう頼んでいる途中の下書き（計画の鍵＋番号）。押してすぐ（待つ前に）入れ、同じ下書きを二つの手順で送らない
    @State private var reserving: Set<String> = []
    /// 控えを読めたか。読めるまでは、送るよう頼むボタンを押せない（OK 済みの下書きが押せるように見えないように）
    @State private var loaded = false

    private struct CreateRequest: Identifiable {
        let pairId: String
        let roadmap: Roadmap
        let step: Roadmap.Step
        let folder: URL?
        var id: String { "\(pairId)#\(step.number)" }
    }

    /// 「開く」: 見ている画面をそのワークスペースの会話に切り替える（同じワークスペースを選び直すときも）
    private let open: (String) -> Void

    init(direct: DirectModel, pairID: String?, open: @escaping (String) -> Void) {
        self.direct = direct
        self.open = open
        _pairID = State(initialValue: pairID)
    }

    private var planned: [PairState] { direct.pairs.filter { $0.roadmap != nil } }
    private var pair: PairState? { planned.first { $0.id == pairID } ?? planned.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("計画").font(.title2.bold())
                Spacer()
                if planned.count > 1 {
                    Picker("ワークスペース", selection: Binding(get: { pair?.id }, set: { pairID = $0 })) {
                        ForEach(planned) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .frame(maxWidth: 260)
                }
            }
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            else if let feedback = direct.feedback { Text(feedback).font(.caption).foregroundStyle(DashboardTheme.muted) }
            if let pair, let roadmap = pair.roadmap {
                header(roadmap)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(roadmap.steps) { step in
                            row(pair: pair, roadmap: roadmap, step: step, last: step.number == roadmap.steps.count)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .padding(.horizontal, 10)
                .dashboardSurface()
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("まだ計画はありません。").foregroundStyle(DashboardTheme.muted)
                    Text("ワークスペースの AI に「この全体の予定から計画を立てて」と、ページの URL を送ると、ここに順番に出ます。")
                        .font(.caption).foregroundStyle(DashboardTheme.muted)
                }
                Spacer()
            }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 640)
        .task { await loadRecords() }
        .sheet(item: $creating) { request in
            PairNameSheet(initialName: request.step.title, initialFolder: request.folder) { name, folder, plan, worktree in
                guard let folder else { throw PairHubError.failed("フォルダを選んでください") }
                let id = try await direct.create(name: name, folder: folder, plan: plan, worktree: worktree)
                direct.appendDraft(RoadmapStore.workspaceDraft(request.roadmap, request.step), pairId: id)
                await remember(pairId: request.pairId, roadmap: request.roadmap) { $0.workspaces[String(request.step.number)] = id; return true }
            }
        }
    }

    private func header(_ roadmap: Roadmap) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: roadmap.title).font(.headline)
                Spacer()
                Text("\(roadmap.doneCount)/\(roadmap.steps.count) 済み").monospacedDigit().font(.callout)
                    .foregroundStyle(DashboardTheme.muted)
            }
            ProgressView(value: Double(roadmap.doneCount), total: Double(max(roadmap.steps.count, 1))).tint(DashboardTheme.mint)
            if !roadmap.source.isEmpty {
                Text(verbatim: roadmap.source).font(.caption).foregroundStyle(DashboardTheme.muted).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }

    // MARK: - 1行（コミットログの形: 左に線と丸、右に中身）

    private func row(pair: PairState, roadmap: Roadmap, step: Roadmap.Step, last: Bool) -> some View {
        let state = roadmap.state(of: step)
        let record = records[RoadmapStore.key(pairId: pair.id, roadmap: roadmap)] ?? RoadmapStore.Record()
        return HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Image(systemName: Self.symbol(state))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Self.color(state))
                    .frame(width: 22, height: 22)
                Rectangle().fill(DashboardTheme.line).frame(width: 2).frame(maxHeight: .infinity).opacity(last ? 0 : 1)
            }
            .frame(width: 22)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("#\(step.number)").monospacedDigit().foregroundStyle(DashboardTheme.muted)
                    Text(verbatim: step.title).font(.body.weight(.semibold))
                        .strikethrough(step.done, color: DashboardTheme.muted)
                    Spacer()
                    Text(Self.label(state)).font(.caption).foregroundStyle(Self.color(state))
                }
                HStack(spacing: 10) {
                    Text("担当: \(step.owner ?? "自分")").font(.caption).foregroundStyle(DashboardTheme.muted)
                    if let preset = step.preset {
                        Text("型: \(preset)").font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
                    if !step.depends.isEmpty {
                        Text("依存: " + step.depends.map { "#\($0)" }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
                }
                if !step.text.isEmpty {
                    Text(verbatim: step.text).font(.callout).foregroundStyle(DashboardTheme.ink.opacity(0.85))
                        .lineLimit(4).textSelection(.enabled)
                }
                actions(pair: pair, roadmap: roadmap, step: step, state: state, record: record)
            }
            .padding(.bottom, 14)
        }
        // 左の線を、その行の中身の高さまで伸ばす
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("#\(step.number) \(step.title)、\(Self.label(state))")
    }

    @ViewBuilder
    private func actions(pair: PairState, roadmap: Roadmap, step: Roadmap.Step, state: Roadmap.StepState,
                         record: RoadmapStore.Record) -> some View {
        if step.owner == nil {
            if RoadmapStore.isStarting(record.workspace(for: step.number)) {
                Text("PJM がワークスペースを作っています").font(.caption).foregroundStyle(DashboardTheme.sky)
            } else if let id = record.workspace(for: step.number) {
                let name = direct.pairs.first(where: { $0.id == id })?.name ?? "外したワークスペース"
                HStack {
                    Text("ワークスペース「\(name)」で進めています")
                        .font(.caption).foregroundStyle(DashboardTheme.sky)
                    if direct.pairs.contains(where: { $0.id == id }) {
                        Button("開く") { open(id); dismiss() }.buttonStyle(DashboardButtonStyle(primary: false))
                    }
                }
            } else if state == .ready && projectHubsText.split(separator: "\n").contains(Substring(pair.id)) {
                // 新しいプロジェクトの計画は、PJM が作る（持ち主の決め）
                Text("PJM がワークスペースを作ります").font(.caption).foregroundStyle(DashboardTheme.muted)
            } else if state == .ready {
                Button("OK してワークスペースを作る") {
                    creating = CreateRequest(pairId: pair.id, roadmap: roadmap, step: step,
                                             folder: pair.folder.map { URL(fileURLWithPath: $0) })
                }
                .buttonStyle(DashboardButtonStyle(primary: true))
                .help("作成の画面を開きます。作ったワークスペースの入力欄に、このストーリーを入れます（送るのは自分）")
                .disabled(direct.composing || direct.sending)
            }
        } else if !step.done {
            reminder(pair: pair, roadmap: roadmap, step: step, record: record)
        }
    }

    @ViewBuilder
    private func reminder(pair: PairState, roadmap: Roadmap, step: Roadmap.Step, record: RoadmapStore.Record) -> some View {
        let role = Self.slackRole(pair)
        if let reminder = step.reminder {
            VStack(alignment: .leading, spacing: 4) {
                Text("Slack のリマインドの下書き（相手: \(reminder.to)・チャンネル: \(reminder.channel)）")
                    .font(.caption.weight(.semibold))
                Text(verbatim: reminder.text).font(.callout).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(DashboardTheme.blueTint.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                if record.uncertain(step) {
                    Text(direct.sending ? "送るよう頼んでいます…"
                         : "OK しましたが、頼んだ文が届いたか分かりません。二重に送らないよう、送り直していません。Slack を確かめてください")
                        .font(.caption).foregroundStyle(DashboardTheme.warning)
                } else if record.approved(step) {
                    Text("OK して、送るよう頼みました").font(.caption).foregroundStyle(DashboardTheme.mint)
                } else {
                    HStack {
                        let reservation = RoadmapStore.key(pairId: pair.id, roadmap: roadmap) + "#\(step.number)"
                        Button("OK して Slack に送ってもらう") {
                            // 待つ前に取る。取れた手順だけが控えの印を書き・外す
                            // 押した時点の相手を控える（待つあいだに開き直されたら、新しいつなぎには送らない）
                            guard let role, !reserving.contains(reservation),
                                  let target = pair.members.first(where: { $0.target.role == role })?.target else { return }
                            reserving.insert(reservation)
                            Task {
                                defer { reserving.remove(reservation) }
                                // 送る前に「OK した・届いたか分からない」を控えに書く。書けない・もう OK した下書きなら送らない（二度送らないため）。
                                // 送れたら「分からない」だけ外し、届いていないと分かったときだけ両方外す
                                let number = String(step.number), at = reminder.at.timeIntervalSince1970
                                guard await reserve(pairId: pair.id, roadmap: roadmap, step: step.number, at: at) else { return }
                                let result = await direct.instruct(RoadmapStore.sendText(step, reminder), to: target)
                                guard result != .uncertain else { return }
                                let sent = result == .sent
                                await remember(pairId: pair.id, roadmap: roadmap) { record in
                                    record.uncertainReminders?[number] = nil
                                    if !sent { record.approvedReminders[number] = nil }
                                    return true
                                }
                            }
                        }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                        .disabled(role == nil || direct.sending || reserving.contains(reservation) || !loaded)
                        Button("下書きを作り直してもらう") { requestDraft(pair: pair, step: step, role: role) }
                            .buttonStyle(DashboardButtonStyle(primary: false))
                            .disabled(role == nil || direct.sending)
                    }
                }
            }
        } else {
            Button("リマインドの下書きを頼む") { requestDraft(pair: pair, step: step, role: role) }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("AI が Slack で相手とチャンネルを決めて下書きを作ります。送るのは、ここで OK したあと（Codex は Slack の MCP を設定してあるときだけ）")
                .disabled(role == nil || direct.sending)
        }
        if role == nil {
            Text("このワークスペースには、Slack を頼める AI がいません").font(.caption).foregroundStyle(DashboardTheme.warning)
        }
    }

    private func requestDraft(pair: PairState, step: Roadmap.Step, role: String?) {
        guard let role, let target = pair.members.first(where: { $0.target.role == role })?.target else { return }
        Task { await direct.instruct(RoadmapStore.draftRequestText(step, role: role), to: target) }
    }

    /// Slack を頼む人: PJM の Claude、いなければ最初の Claude。Claude がいなければ PJM の Codex、いなければ最初の Codex
    /// （Codex は Slack の MCP を設定してあるときだけ送れる。無ければ AI が「Slack の道具がありません」と返す）
    static func slackRole(_ pair: PairState) -> String? {
        for kind in [AgentKind.claude, .codex] {
            let members = pair.members.filter { $0.target.agent == kind }
            if let member = members.first(where: { $0.duty == "PJM" }) ?? members.first { return member.target.role }
        }
        return nil
    }

    static func symbol(_ state: Roadmap.StepState) -> String {
        switch state {
        case .done: "checkmark.circle.fill"
        case .ready: "circle.inset.filled"
        case .blocked: "circle.dotted"
        case .others: "person.crop.circle"
        }
    }

    static func color(_ state: Roadmap.StepState) -> Color {
        switch state {
        case .done: DashboardTheme.mint
        case .ready: DashboardTheme.sky
        case .blocked: DashboardTheme.muted
        case .others: DashboardTheme.pink
        }
    }

    static func label(_ state: Roadmap.StepState) -> String {
        switch state {
        case .done: "済み"
        case .ready: "着手できる"
        case .blocked: "依存待ち"
        case .others: "ほかの人の担当"
        }
    }

    // MARK: - 控え（画面の外で読み書きする）

    @MainActor
    private func loadRecords() async {
        do {
            records = try await Task.detached(priority: .userInitiated) { try RoadmapStore().load() }.value
            loaded = true
            error = nil
        } catch {
            self.error = "計画の控え（roadmaps.json）を読めませんでした。ファイルはそのままにしています。"
        }
    }

    /// 書けたら true
    @MainActor
    @discardableResult
    private func remember(pairId: String, roadmap: Roadmap, _ change: @escaping @Sendable (inout RoadmapStore.Record) -> Bool) async -> Bool {
        let key = RoadmapStore.key(pairId: pairId, roadmap: roadmap)
        do {
            if let record = try await Task.detached(priority: .userInitiated, operation: { try RoadmapStore().update(key, change) }).value {
                records[key] = record
            }
            error = nil
            return true
        } catch {
            self.error = "計画の控え（roadmaps.json）に書けませんでした。"
            return false
        }
    }

    /// リマインドを送る前の印を書く。書けて、まだ OK していない下書きだったときだけ true
    @MainActor
    private func reserve(pairId: String, roadmap: Roadmap, step: Int, at: Double) async -> Bool {
        let key = RoadmapStore.key(pairId: pairId, roadmap: roadmap)
        do {
            guard let record = try await Task.detached(priority: .userInitiated, operation: {
                try RoadmapStore().reserve(key, step: step, at: at)
            }).value else {
                // ほかで OK 済み。読み直して、押せないことを画面に出す
                await loadRecords()
                return false
            }
            records[key] = record
            error = nil
            return true
        } catch {
            self.error = "計画の控え（roadmaps.json）に書けなかったので、送るよう頼んでいません。"
            return false
        }
    }
}
