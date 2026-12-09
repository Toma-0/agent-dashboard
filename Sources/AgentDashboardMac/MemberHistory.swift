import DashboardCore
import SwiftUI

struct MemberHistoryButton: View {
    let kind: AgentKind
    var panes: [Agent] = []
    var path: String?
    var messages: [PairMessage]? = nil
    /// 直接の組の人（役で絞り込む。#27）
    var target: TargetKey? = nil
    /// 名前（同じ種類が2人なら「Claude（a）」）。nil なら種類の名前
    var title: String? = nil
    /// 同じ種類が2人いる組か（話した人の名前に役を添える）
    var sameKind = false
    @EnvironmentObject private var direct: DirectModel
    @State private var history: PaneHistory?

    var body: some View {
        Group {
            if panes.count > 1 {
                Menu("History") {
                    ForEach(panes) { pane in
                        Button("\(pane.surfaceTitle) · \(pane.surfaceRef)") {
                            history = PaneHistory(kind: kind, title: kindName(kind), path: pane.historyPath, messages: nil, pairID: nil)
                        }
                    }
                }.fixedSize()
            } else {
                Button("History") {
                    let memberMessages = messages?.filter { message in
                        target.map { message.involves($0) }
                            ?? (message.source == kind || message.from == .agent(kind) || message.to == .agent(kind))
                    }
                    history = PaneHistory(kind: kind, title: title ?? kindName(kind), path: path, messages: memberMessages,
                                          pairID: memberMessages == nil ? nil : direct.selectedPairID, sameKind: sameKind)
                }
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(DashboardTheme.sky)
        .accessibilityLabel("\(title ?? kindName(kind)) の履歴")
        .sheet(item: $history) { PaneHistoryView(history: $0) }
    }
}

private struct PaneHistory: Identifiable {
    let id = UUID()
    let kind: AgentKind
    let title: String
    let path: String?
    let messages: [PairMessage]?
    let pairID: String?
    var sameKind = false
}

private struct PaneHistoryView: View {
    let history: PaneHistory
    @EnvironmentObject private var direct: DirectModel
    @State private var openedImage: ConversationImageSelection?
    @Environment(\.dismiss) private var dismiss
    private struct Entry {
        let speaker: String
        let date: Date?
        let text: String
        var images: [PairImage] = []
    }
    @State private var items: [Entry] = []
    @State private var more = false
    @State private var loading = true
    @State private var maxBytes = 512 * 1024

    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let withoutFraction = Date.ISO8601FormatStyle()
    private static let japanTime = Date.FormatStyle(
        date: .abbreviated, time: .standard,
        locale: Locale(identifier: "ja_JP"), timeZone: TimeZone(identifier: "Asia/Tokyo") ?? .gmt
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(history.title) の履歴").font(.headline)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !loading && items.isEmpty && !more {
                Text("表示できる会話履歴がありません。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if more {
                                Button("もっと前を読む") {
                                    loading = true
                                    maxBytes *= 2
                                }
                                .disabled(loading)
                            }
                            if loading { ProgressView() }
                            ForEach(-items.count..<0, id: \.self) { index in
                                let item = items[items.count + index]
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(verbatim: item.speaker)
                                            .fontWeight(.semibold)
                                        if let date = item.date {
                                            Text("\(date.formatted(Self.japanTime)) JST")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .font(.caption)
                                    Text(verbatim: item.text)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let pairID = history.pairID {
                                        ConversationImages(images: item.images) { image in
                                            openedImage = ConversationImageSelection(image: image, pairID: pairID)
                                        }
                                    }
                                }
                            }
                            Color.clear.frame(height: 1).id("latest")
                        }
                        .padding(12)
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: loading) { _, isLoading in
                        if !isLoading && maxBytes == 512 * 1024 {
                            proxy.scrollTo("latest", anchor: .bottom)
                        }
                    }
                }
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(18)
        .frame(minWidth: 460, idealWidth: 620, minHeight: 360, idealHeight: 520)
        .sheet(item: $openedImage) { selection in
            ConversationImageSheet(selection: selection, model: direct)
        }
        .task(id: maxBytes) {
            if let messages = history.messages {
                items = messages.map {
                    Entry(speaker: participant($0.from, role: $0.fromRole) + " → " + participant($0.to, role: $0.toRole), date: $0.date,
                          text: $0.text, images: $0.images)
                }
                loading = false
                return
            }
            guard let path = history.path else { loading = false; return }
            let kind = history.kind
            let limit = maxBytes
            let result = await Task.detached(priority: .userInitiated) {
                History.read(kind: kind, path: path, maxBytes: limit)
            }.value
            guard !Task.isCancelled else { return }
            items = result.items.map { item in
                let date = item.timestamp.flatMap { (try? Self.withFraction.parse($0)) ?? (try? Self.withoutFraction.parse($0)) }
                return Entry(speaker: item.role == .user ? "あなた" : kindName(kind), date: date, text: item.text)
            }
            more = result.more
            loading = false
        }
    }

    private func participant(_ person: PairMessage.Participant, role: String?) -> String {
        switch person {
        case .user: "あなた"
        case .unknown: "送信元不明"
        case .agent(let kind): history.sameKind ? role.map { "\(kindName(kind))（\($0)）" } ?? kindName(kind) : kindName(kind)
        }
    }
}
