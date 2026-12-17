import AppKit
import DashboardCore
import SwiftUI

/// 自分宛てのタスク（MentionTaskStore）の画面用のモデル。サイドバーの「自分宛てのタスク」とそのシートだけが見る
/// （会話の画面を描き直さないよう、DirectModel とは別の ObservableObject にする）。
/// AI を呼ぶ・ファイルを読む・書くのは画面の外で行う
@MainActor
final class MentionTasksModel: ObservableObject {
    @Published private(set) var contents = MentionTaskStore.Contents()
    @Published private(set) var collecting = false
    /// 前に集めようとして読めなかった（AI を呼べない・答えの形が違う）
    @Published private(set) var lastFailed = false
    /// 読めないときの文（読めたら消す）
    @Published private(set) var readError: String?
    /// 書けなかったときの文（次に書けたら消す。読み直しでは消さない）
    @Published private(set) var writeError: String?
    var error: String? { writeError ?? readError }
    let store: MentionTaskStore

    init(store: MentionTaskStore = MentionTaskStore()) {
        self.store = store
    }

    /// 読み直し、集める時刻の枠を過ぎていて、その枠の分がまだなら集める。10分ごとに確かめる
    func poll() async {
        while !Task.isCancelled {
            await reload()
            if MentionSchedule.isDue(now: Date(), lastTried: contents.lastTried) { await collect() }
            try? await Task.sleep(for: .seconds(600))
        }
    }

    func reload() async {
        let store = store
        let result = await Task.detached(priority: .utility) { () -> MentionTaskStore.Contents? in try? store.load() }.value
        guard let result else {
            if readError == nil { readError = MentionTaskStore.Failure.unreadable.description }
            return
        }
        if readError != nil { readError = nil }
        if contents != result { contents = result }
    }

    /// 今すぐ集める（時刻の枠の分と同じ）。集めている間は2回目を始めない
    func collect() async {
        guard !collecting else { return }
        collecting = true
        let store = store
        let outcome = await Task.detached(priority: .utility) { () -> (wrote: Bool, read: Bool) in
            do {
                let report = try await MentionCollector(store: store).collect()
                return (true, report != nil)
            } catch {
                return (false, false)
            }
        }.value
        collecting = false
        writeError = outcome.wrote ? nil : MentionTaskStore.Failure.unwritable.description
        lastFailed = outcome.wrote && !outcome.read
        await reload()
    }

    func setState(_ id: String, _ state: MentionTask.State) async {
        let store = store
        let failed = await Task.detached(priority: .utility) { () -> Bool in
            do { try store.setState(id, state); return false } catch { return true }
        }.value
        writeError = failed ? MentionTaskStore.Failure.unwritable.description : nil
        await reload()
    }
}

/// 左の一覧の「自分宛てのタスク」の行。まだ決めていない候補の数を出す
struct MentionTasksSidebarButton: View {
    @ObservedObject var tasks: MentionTasksModel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label("自分宛てのタスク", systemImage: "at")
                Spacer()
                if tasks.contents.candidateCount > 0 {
                    Text("\(tasks.contents.candidateCount)").monospacedDigit().foregroundStyle(DashboardTheme.pink)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(DashboardTheme.pink.opacity(0.14), in: Capsule())
                }
            }.padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
        }
    }
}

/// 自分宛てのタスクの一覧。候補は OK したものだけタスクになる。
/// 題・中身・名前は Slack・Notion から来た文を AI がまとめたものなので Text(verbatim:) で出し、リンクは https だけ開く
struct MentionTasksSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var tasks: MentionTasksModel
    @State private var tab: Tab = .candidates

    enum Tab: Hashable, CaseIterable {
        case candidates, open, done

        var label: String {
            switch self {
            case .candidates: return "候補"
            case .open: return "タスク"
            case .done: return "済み"
            }
        }

        var states: Set<MentionTask.State> {
            switch self {
            case .candidates: return [.candidate]
            case .open: return [.accepted]
            case .done: return [.done]
            }
        }
    }

    private var shown: [MentionTask] {
        MentionSchedule.ordered(tasks.contents.filtered(tab.states))
    }

    private var hoursText: String {
        MentionSchedule.hours.map { "\($0)時" }.joined(separator: "・")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("自分宛てのタスク").font(.title2.bold())
                Spacer()
                if let last = tasks.contents.lastCollected {
                    Text("最後に読めた時刻: \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(DashboardTheme.muted)
                }
                Button(tasks.collecting ? "集めています…" : "今すぐ集める") { Task { await tasks.collect() } }
                    .disabled(tasks.collecting)
            }
            Text("毎日\(hoursText)を過ぎたら、Slack と Notion で自分に @メンションされた内容を Claude が読み、やることの候補を出します。タスクになるのは、OK した候補だけです。見るのは前に読めたとき以降（はじめは\(MentionSchedule.firstDays)日前から）です。記録はこの Mac の中だけに残ります。")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Text(label(for: tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            if let error = tasks.error {
                Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            if tasks.lastFailed {
                Text("Claude に読んでもらえませんでした。Claude Code にログインしているか、Slack・Notion のコネクタがつながっているかを確かめてください。次の時刻に、同じ範囲から読み直します。")
                    .font(.caption).foregroundStyle(DashboardTheme.warning)
            } else if !tasks.contents.failedSources.isEmpty {
                Text("前回読めなかった出どころ: " + tasks.contents.failedSources.map(\.label).joined(separator: "、") + "（次の時刻に、同じ範囲から読み直します）")
                    .font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(shown) { task in
                        MentionTaskCard(task: task,
                                        setState: { state in Task { await tasks.setState(task.id, state) } },
                                        open: { if let url = task.openableURL { NSWorkspace.shared.open(url) } })
                    }
                    if shown.isEmpty {
                        Text(emptyText).foregroundStyle(DashboardTheme.muted).padding(.top, 40)
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 720)
        .task { await tasks.reload() }
    }

    private func label(for tab: Tab) -> String {
        let count = tasks.contents.filtered(tab.states).count
        return tab == .done || count == 0 ? tab.label : "\(tab.label) \(count)"
    }

    private var emptyText: String {
        switch tab {
        case .candidates:
            return tasks.contents.lastCollected == nil && tasks.contents.lastTried == nil
                ? "まだ集めていません。「今すぐ集める」で集められます。" : "まだ決めていない候補はありません。"
        case .open: return "OK したタスクはありません。"
        case .done: return "済みにしたタスクはありません。"
        }
    }
}

/// 1つの候補・タスクのカード（出どころ・誰から・時刻・題・中身・ボタン）
struct MentionTaskCard: View {
    let task: MentionTask
    let setState: (MentionTask.State) -> Void
    let open: () -> Void

    private var color: Color {
        switch task.source {
        case .slack: return DashboardTheme.violet
        case .notion: return DashboardTheme.sky
        }
    }

    private var symbol: String {
        switch task.source {
        case .slack: return "number"
        case .notion: return "doc.text"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                .frame(width: 36, height: 36).background(color.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(task.source.label).font(.caption).foregroundStyle(color)
                    if !task.from.isEmpty {
                        Text(verbatim: task.from).font(.system(size: 13, weight: .semibold))
                    }
                    if let date = task.mentionedAt {
                        Text("· " + date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
                    Spacer()
                }
                Text(verbatim: task.title).font(.system(size: 14, weight: .semibold)).lineLimit(3)
                if !task.detail.isEmpty {
                    Text(verbatim: task.detail).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 18) {
                    Spacer()
                    switch task.state {
                    case .candidate:
                        Button { setState(.dismissed) } label: {
                            Label("いらない", systemImage: "xmark").foregroundStyle(DashboardTheme.muted)
                        }
                        Button { setState(.accepted) } label: {
                            Label("タスクにする", systemImage: "checkmark").foregroundStyle(DashboardTheme.mint)
                        }
                    case .accepted:
                        Button { setState(.candidate) } label: {
                            Label("候補に戻す", systemImage: "arrow.uturn.backward").foregroundStyle(DashboardTheme.muted)
                        }
                        Button { setState(.done) } label: {
                            Label("済みにする", systemImage: "checkmark.circle").foregroundStyle(DashboardTheme.mint)
                        }
                    case .done:
                        Button { setState(.accepted) } label: {
                            Label("タスクに戻す", systemImage: "arrow.uturn.backward").foregroundStyle(DashboardTheme.muted)
                        }
                    case .dismissed:
                        EmptyView()
                    }
                    Button(action: open) {
                        Label("開く", systemImage: "arrow.up.right.square").foregroundStyle(DashboardTheme.muted)
                    }
                    .disabled(task.openableURL == nil)
                    .help(task.openableURL == nil ? "https のリンクではないので開きません" : "ブラウザで開く")
                }
                .font(.system(size: 12)).buttonStyle(.plain).padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardSurface()
        .opacity(task.state == .done ? 0.75 : 1)
    }
}
