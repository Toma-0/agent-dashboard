import DashboardCore
import SwiftUI

/// 工数の記録（EffortLog）の画面用のモデル。サイドバーの「今月の時間」と「工数」シートだけが見る
/// （会話の画面を描き直さないよう、DirectModel とは別の ObservableObject にする）。
/// ファイルを読む・書くのは画面の外で行う
@MainActor
final class EffortModel: ObservableObject {
    @Published private(set) var contents = EffortLog.Contents()
    /// 今月のワークスペースごとの秒数（キーは頭なしの UUID）
    @Published private(set) var thisMonth: [String: Double] = [:]
    @Published private(set) var error: String?
    let log: EffortLog

    init(log: EffortLog = EffortLog()) {
        self.log = log
    }

    /// はじめに過去の分を1回推し量り、そのあとは30秒ごとに読み直す
    func poll() async {
        let log = log
        await Task.detached(priority: .utility) {
            let pairs = (try? PairStore().load()) ?? []
            let accounts = (try? AccountStore().load()) ?? []
            EffortBackfill.run(pairs: pairs, accounts: accounts, log: log)
        }.value
        while !Task.isCancelled {
            await reload()
            try? await Task.sleep(for: .seconds(30))
        }
    }

    func reload() async {
        let log = log
        let result = await Task.detached(priority: .utility) { () -> EffortLog.Contents? in try? log.load() }.value
        guard let result else {
            if error == nil { error = EffortLog.Failure.unreadable.description }
            return
        }
        if error != nil { error = nil }
        if contents != result { contents = result }
        let month = EffortLog.totalsByPair(result.segments, in: EffortLog.Month(Date()))
        if thisMonth != month { thisMonth = month }
    }

    /// 区切りのタグを付け替える。失敗は決まった文で返す
    func retag(_ segment: String, to tag: String) async -> String? {
        let log = log
        let failure = await Task.detached(priority: .utility) { () -> EffortLog.Failure? in
            do { try log.retag(segment: segment, to: tag); return nil }
            catch { return error as? EffortLog.Failure ?? .unwritable }
        }.value
        await reload()
        return failure?.description
    }
}

/// サイドバーのワークスペースの行に出す、今月の時間。押すと「工数」シートを開く
struct EffortMonthBadge: View {
    @ObservedObject var effort: EffortModel
    let pairID: String
    let open: () -> Void

    var body: some View {
        if let key = EffortLog.pairKey(pairID), let seconds = effort.thisMonth[key], seconds > 0 {
            Button(action: open) {
                Label("今月 \(EffortLog.durationText(seconds))", systemImage: "clock")
                    .font(.system(size: 11)).foregroundStyle(DashboardTheme.muted)
                    .lineLimit(1).fixedSize()
            }
            .buttonStyle(.plain)
            .help("工数を開く")
            .accessibilityLabel("今月の工数 \(EffortLog.durationText(seconds))。押すと工数を開く")
        }
    }
}

/// 工数（機能ごとの開発時間）を月ごとに見る。タグ（機能）ごとの合計と、区切りごとのタグの付け替え
struct EffortSheet: View {
    @ObservedObject var effort: EffortModel
    @Environment(\.dismiss) private var dismiss
    @State private var month = EffortLog.Month(Date())
    @State private var expanded: Set<String> = []
    @State private var retagging: EffortLog.Segment?
    @State private var newTag = ""
    @State private var failure: String?
    @State private var working = false

    private var monthSegments: [EffortLog.Segment] {
        EffortLog.segments(effort.contents.segments, in: month).sorted { $0.start > $1.start }
    }

    var body: some View {
        let totals = EffortLog.totalsByTag(effort.contents.segments, in: month)
        let segments = monthSegments
        let knownTags = Array(Set(effort.contents.segments.map(\.tag))).sorted()
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("工数").font(.title2.bold())
                Spacer()
                Button { month = month.adding(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("前の月")
                Text(verbatim: "\(month.year)年\(month.month)月").font(.headline).monospacedDigit()
                Button { month = month.adding(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("次の月")
                    .disabled(month >= EffortLog.Month(Date()))
            }
            .buttonStyle(.borderless)
            Text("AI のだれかが作業中だった時間を、タグ（機能）ごとにまとめています。タグは AI がつけます。違っていたら区切りごとに付け替えられます。「推定」は記録を始める前の分を会話の記録の時刻から推し量ったものです。")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let error = effort.error ?? failure { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            if totals.isEmpty {
                Text("この月の記録はありません。").foregroundStyle(DashboardTheme.muted)
                Spacer()
            } else {
                HStack {
                    Text("合計").font(.headline)
                    Spacer()
                    Text(EffortLog.durationText(totals.reduce(0) { $0 + $1.seconds })).font(.headline).monospacedDigit()
                }
                .padding(.horizontal, 10)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(totals, id: \.tag) { total in
                            tagRow(total.tag, seconds: total.seconds, segments: segments.filter { $0.tag == total.tag }, knownTags: knownTags)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .padding(.horizontal, 10)
                .dashboardSurface()
            }
            HStack {
                if working { ProgressView().controlSize(.small).accessibilityLabel("書いています") }
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 600)
        .task { await effort.reload() }
        .alert("新しいタグ", isPresented: Binding(get: { retagging != nil }, set: { if !$0 { retagging = nil } }),
               presenting: retagging) { segment in
            TextField("機能の名前", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("付け替える") { apply(segment, newTag) }
        } message: { _ in
            Text("この区切りのタグを付け替えます（\(EffortLog.maxTagLength)文字まで）。")
        }
    }

    private func tagRow(_ tag: String, seconds: Double, segments: [EffortLog.Segment], knownTags: [String]) -> some View {
        let open = expanded.contains(tag)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if open { expanded.remove(tag) } else { expanded.insert(tag) }
            } label: {
                HStack {
                    Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 12)
                    Text(verbatim: tag).lineLimit(1)
                    Spacer()
                    Text(EffortLog.durationText(seconds)).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(tag) \(EffortLog.durationText(seconds))。\(open ? "閉じる" : "区切りを見る")")
            if open {
                ForEach(segments) { segment in
                    segmentRow(segment, knownTags: knownTags)
                }
                .padding(.leading, 20)
            }
        }
        .padding(.vertical, 4)
    }

    private func segmentRow(_ segment: EffortLog.Segment, knownTags: [String]) -> some View {
        HStack(spacing: 8) {
            Text(segment.start.formatted(.dateTime.month().day().hour().minute()) + "〜"
                 + segment.end.formatted(.dateTime.hour().minute()))
                .monospacedDigit()
            Text(verbatim: segment.pairName).lineLimit(1).foregroundStyle(DashboardTheme.muted)
            if segment.source == .estimated {
                Text("推定").font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            if segment.tagOrigin == .human {
                Text("手で付け替え").font(.caption).foregroundStyle(DashboardTheme.muted)
            } else if segment.tagOrigin == .workspace {
                Text("仮のタグ").font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            Spacer()
            Text(EffortLog.durationText(segment.seconds)).monospacedDigit()
            Menu("付け替え") {
                ForEach(knownTags.filter { $0 != segment.tag }, id: \.self) { tag in
                    Button(tag) { apply(segment, tag) }
                }
                Divider()
                Button("新しいタグ…") {
                    newTag = ""
                    retagging = segment
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .disabled(working)
        }
        .font(.system(size: 12))
    }

    private func apply(_ segment: EffortLog.Segment, _ tag: String) {
        working = true
        Task {
            failure = await effort.retag(segment.id, to: tag)
            working = false
        }
    }
}
