import AppKit
import DashboardCore
import SwiftUI

/// ニュース（NewsStore）の画面用のモデル。サイドバーの「ニュース」と「ニュース」シートだけが見る
/// （会話の画面を描き直さないよう、DirectModel とは別の ObservableObject にする）。
/// 取りに行く・AI を呼ぶ・ファイルを読む・書くのは画面の外で行う
@MainActor
final class NewsModel: ObservableObject {
    @Published private(set) var contents = NewsStore.Contents()
    @Published private(set) var collecting = false
    /// 読めないときの文（読めたら消す）
    @Published private(set) var readError: String?
    /// 書けなかったときの文（次に書けたら消す。読み直しでは消さない）
    @Published private(set) var writeError: String?
    var error: String? { writeError ?? readError }
    let store: NewsStore

    init(store: NewsStore = NewsStore()) {
        self.store = store
    }

    /// 読み直し、朝の時刻を過ぎていて今日の分がまだなら集める。10分ごとに確かめる
    func poll() async {
        while !Task.isCancelled {
            await reload()
            if NewsSchedule.isDue(now: Date(), lastCollected: contents.lastCollected) { await collect() }
            try? await Task.sleep(for: .seconds(600))
        }
    }

    func reload() async {
        let store = store
        let result = await Task.detached(priority: .utility) { () -> NewsStore.Contents? in try? store.load() }.value
        guard let result else {
            if readError == nil { readError = NewsStore.Failure.unreadable.description }
            return
        }
        if readError != nil { readError = nil }
        if contents != result { contents = result }
    }

    /// 今すぐ集める（朝の分と同じ）。集めている間は2回目を始めない
    func collect() async {
        guard !collecting else { return }
        collecting = true
        let store = store
        let failed = await Task.detached(priority: .utility) { () -> Bool in
            (try? await NewsCollector(store: store).collect()) == nil
        }.value
        collecting = false
        writeError = failed ? NewsStore.Failure.unwritable.description : nil
        await reload()
    }

    func toggleLike(_ id: String) async { await change { try $0.toggleLike(id) } }
    func toggleSave(_ id: String) async { await change { try $0.toggleSave(id) } }
    func markRead(_ id: String) async {
        guard !contents.isRead(id) else { return }
        await change { try $0.markRead([id]) }
    }

    private func change(_ body: @escaping @Sendable (NewsStore) throws -> Void) async {
        let store = store
        let failed = await Task.detached(priority: .utility) { () -> Bool in
            do { try body(store); return false } catch { return true }
        }.value
        writeError = failed ? NewsStore.Failure.unwritable.description : nil
        await reload()
    }
}

/// 左の一覧の「ニュース」の行。未読の数を出す
struct NewsSidebarButton: View {
    @ObservedObject var news: NewsModel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label("ニュース", systemImage: "newspaper")
                Spacer()
                if news.contents.unreadCount > 0 {
                    Text("\(news.contents.unreadCount)").monospacedDigit().foregroundStyle(DashboardTheme.sky)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(DashboardTheme.sky.opacity(0.14), in: Capsule())
                }
            }.padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
        }
    }
}

/// ニュースの一覧（Twitter のようなカード）。記事の文と AI の要約は外から来た文なので Text(verbatim:) で出す
struct NewsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var news: NewsModel
    @State private var tab: Tab = .all

    enum Tab: Hashable, CaseIterable {
        case all, ai, ios, kotlin, madamis, liked, saved

        var label: String {
            switch self {
            case .all: return "すべて"
            case .ai: return "AI"
            case .ios: return "iOS"
            case .kotlin: return "Kotlin"
            case .madamis: return "マダミス"
            case .liked: return "いいね"
            case .saved: return "保存"
            }
        }

        var category: NewsCategory? {
            switch self {
            case .ai: return .ai
            case .ios: return .ios
            case .kotlin: return .kotlin
            case .madamis: return .madamis
            default: return nil
            }
        }
    }

    private var shown: [NewsItem] {
        let contents = news.contents
        switch tab {
        case .liked:
            return contents.items.filter { contents.isLiked($0.id) }
                .sorted { ($0.published ?? $0.collectedAt) > ($1.published ?? $1.collectedAt) }
        case .saved:
            return contents.items.filter { contents.isSaved($0.id) }
                .sorted { ($0.published ?? $0.collectedAt) > ($1.published ?? $1.collectedAt) }
        default:
            let items = tab.category.map { category in contents.items.filter { $0.category == category } } ?? contents.items
            return NewsSchedule.ordered(items)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("ニュース").font(.title2.bold())
                Spacer()
                if let last = news.contents.lastCollected {
                    Text("最後に集めた時刻: \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(DashboardTheme.muted)
                }
                Button(news.collecting ? "集めています…" : "今すぐ集める") { Task { await news.collect() } }
                    .disabled(news.collecting)
            }
            Text("毎朝\(NewsSchedule.morningHour)時を過ぎたら集め、Claude が日本語で短くまとめます。いいねした記事に近いものが上に来ます。いいね・保存はこの Mac の中だけに残ります。")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            if let error = news.error {
                Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            let failed = news.contents.failedSources.compactMap { id in NewsSource.defaults.first { $0.id == id }?.name }
            if !failed.isEmpty {
                Text("前回取れなかった取得元: " + failed.joined(separator: "、"))
                    .font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(shown) { item in
                        NewsCard(item: item, liked: news.contents.isLiked(item.id), saved: news.contents.isSaved(item.id),
                                 read: news.contents.isRead(item.id),
                                 like: { Task { await news.toggleLike(item.id) } },
                                 save: { Task { await news.toggleSave(item.id) } },
                                 open: {
                                     if let url = item.openableURL { NSWorkspace.shared.open(url) }
                                     Task { await news.markRead(item.id) }
                                 })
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
        .task { await news.reload() }
    }

    private var emptyText: String {
        switch tab {
        case .liked: return "いいねした記事はまだありません。"
        case .saved: return "保存した記事はまだありません。"
        default: return news.contents.lastCollected == nil ? "まだ集めていません。「今すぐ集める」で集められます。" : "記事はありません。"
        }
    }
}

/// 1つの記事のカード（取得元・時刻・題・要約・いいね・保存・開く）
struct NewsCard: View {
    let item: NewsItem
    let liked: Bool
    let saved: Bool
    let read: Bool
    let like: () -> Void
    let save: () -> Void
    let open: () -> Void

    private var color: Color {
        switch item.category {
        case .ai: return DashboardTheme.violet
        case .ios: return DashboardTheme.blue
        case .kotlin: return DashboardTheme.mint
        case .madamis: return DashboardTheme.pink
        }
    }

    private var symbol: String {
        switch item.category {
        case .ai: return "sparkles"
        case .ios: return "apple.logo"
        case .kotlin: return "k.circle"
        case .madamis: return "magnifyingglass"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                .frame(width: 36, height: 36).background(color.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(verbatim: item.sourceName).font(.system(size: 13, weight: .semibold))
                    Text(item.category.label).font(.caption).foregroundStyle(color)
                    if let date = item.published {
                        Text("· " + date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
                    Spacer()
                    if !read {
                        Circle().fill(DashboardTheme.sky).frame(width: 7, height: 7).accessibilityLabel("未読")
                    }
                }
                Text(verbatim: item.title).font(.system(size: 14, weight: .semibold)).lineLimit(3)
                if let summary = item.summary {
                    Text(verbatim: summary).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                } else if !item.excerpt.isEmpty {
                    Text(verbatim: item.excerpt).font(.system(size: 12)).foregroundStyle(DashboardTheme.muted).lineLimit(3)
                }
                HStack(spacing: 18) {
                    Spacer()
                    Button(action: like) {
                        Label("いいね", systemImage: liked ? "heart.fill" : "heart")
                            .foregroundStyle(liked ? DashboardTheme.pink : DashboardTheme.muted)
                    }
                    Button(action: save) {
                        Label("保存", systemImage: saved ? "bookmark.fill" : "bookmark")
                            .foregroundStyle(saved ? DashboardTheme.sky : DashboardTheme.muted)
                    }
                    Button(action: open) {
                        Label("開く", systemImage: "arrow.up.right.square").foregroundStyle(DashboardTheme.muted)
                    }
                    .disabled(item.openableURL == nil)
                    .help(item.openableURL == nil ? "https のリンクではないので開きません" : "ブラウザで開く")
                }
                .font(.system(size: 12)).buttonStyle(.plain).padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardSurface()
        .opacity(read ? 0.75 : 1)
    }
}
