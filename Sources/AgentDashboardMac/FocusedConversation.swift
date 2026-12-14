import AppKit
import DashboardCore
import SwiftUI

enum ReplyBlock: Equatable {
    case paragraph(String)
    case heading(Int, String)
    case item(String, String)
    case code(String, String)

    static func parse(_ source: String) -> [ReplyBlock] {
        var result: [ReplyBlock] = []
        var lines: [String] = []
        var fence: String?
        var language = ""
        func flush() {
            if !lines.isEmpty { result.append(.paragraph(lines.joined(separator: "\n"))) }
            lines.removeAll(keepingCapacity: true)
        }
        for line in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.count >= marker.count && trimmed.allSatisfy({ $0 == marker.first }) {
                    result.append(.code(language, lines.joined(separator: "\n")))
                    fence = nil
                    lines.removeAll(keepingCapacity: true)
                } else { lines.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = trimmed.prefix { $0 == trimmed.first }
                fence = String(marker)
                language = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            } else if trimmed.isEmpty {
                flush()
            } else if let space = trimmed.firstIndex(of: " ") {
                let prefix = trimmed[..<space]
                let rest = String(trimmed[trimmed.index(after: space)...])
                if (1...6).contains(prefix.count) && prefix.allSatisfy({ $0 == "#" }) {
                    flush()
                    result.append(.heading(prefix.count, rest))
                } else if ["-", "*", "+", "•"].contains(prefix) {
                    flush()
                    result.append(.item("•", rest))
                } else if (2...10).contains(prefix.count), prefix.last == "." || prefix.last == ")",
                          prefix.dropLast().allSatisfy(\.isNumber) {
                    flush()
                    result.append(.item(String(prefix), rest))
                } else { lines.append(line) }
            } else { lines.append(line) }
        }
        if fence != nil { result.append(.code(language, lines.joined(separator: "\n"))) }
        else { flush() }
        return result
    }
}

private struct CopyTextButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Label(copied ? "コピー済み" : "コピー", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(copied ? DashboardTheme.mint : DashboardTheme.blue)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct ReplyBody: View {
    let text: String

    private func inline(_ string: String) -> Text {
        guard var value = try? AttributedString(markdown: string, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return Text(verbatim: string) }
        for run in value.runs {
            if let link = run.link, !["https", "http"].contains(link.scheme?.lowercased() ?? "") {
                value[run.range].link = nil
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                value[run.range].font = .system(size: 14, design: .monospaced)
                value[run.range].backgroundColor = DashboardTheme.blueTint
            }
        }
        return Text(value)
    }

    var body: some View {
        let blocks = ReplyBlock.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .heading(let level, let title):
                    inline(title).font(.system(size: level == 1 ? 22 : level == 2 ? 19 : 17, weight: .semibold))
                        .padding(.top, index == 0 ? 0 : 10)
                case .paragraph(let paragraph):
                    inline(paragraph)
                case .item(let marker, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: marker).foregroundStyle(DashboardTheme.muted).fixedSize()
                        inline(content)
                    }.padding(.leading, 6)
                case .code(let language, let code):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(verbatim: language.isEmpty ? "コード" : language).font(.callout.weight(.medium)).lineLimit(1)
                            Spacer()
                            CopyTextButton(text: code)
                        }
                        .padding(.horizontal, 15).padding(.vertical, 10)
                        .foregroundStyle(DashboardTheme.sky)
                        .background(DashboardTheme.terminalHeader)
                        ScrollView(.horizontal) {
                            Text(verbatim: code).font(.system(size: 14, design: .monospaced))
                                .fixedSize().padding(16)
                        }
                    }
                    .background(DashboardTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashboardTheme.line))
                }
            }
        }
        .font(.system(size: 16))
        .lineSpacing(6)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
}

private struct ConversationEntry: View {
    let pair: PairState
    let message: PairMessage
    let openImage: (PairImage) -> Void
    let openFile: (PairFile) -> Void

    private func name(_ participant: PairMessage.Participant, _ role: String?) -> String {
        switch participant {
        case .user: return "あなた"
        case .unknown: return "お知らせ"
        case .agent(let kind):
            if let role, let member = pair.members.first(where: { $0.target.role == role && $0.target.agent == kind }) {
                return pair.displayName(member.target)
            }
            return kindName(kind)
        }
    }

    var body: some View {
        let human = message.from == .user
        let relay = message.from != .user && message.to != .user
        let tint = message.from == .agent(.claude) ? DashboardTheme.violet : DashboardTheme.sky
        VStack(alignment: human ? .trailing : .leading, spacing: 9) {
            HStack(spacing: 8) {
                if !human {
                    Image(systemName: relay ? "arrow.triangle.2.circlepath" : "sparkle")
                        .foregroundStyle(tint)
                        .shadow(color: tint.opacity(0.55), radius: 4)
                }
                Text(verbatim: name(message.from, message.fromRole) + (relay ? " → " + name(message.to, message.toRole) : ""))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(human ? DashboardTheme.ink : tint)
                if let date = message.date {
                    Text(date, style: .time).font(.system(size: 12)).foregroundStyle(DashboardTheme.muted)
                }
            }
            if !message.text.isEmpty {
                if human {
                    Text(verbatim: message.text).font(.system(size: 16)).lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.vertical, 13).padding(.horizontal, 18)
                        .background(DashboardTheme.blueTint, in: RoundedRectangle(cornerRadius: 19))
                        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(DashboardTheme.blue.opacity(0.32)))
                        .padding(.leading, 46)
                } else {
                    ReplyBody(text: message.text)
                }
            }
            ForEach(message.images.indices, id: \.self) { i in
                Button { openImage(message.images[i]) } label: {
                    Label("画像 \(i + 1) を開く", systemImage: "photo")
                }
            }
            ForEach(message.files.indices, id: \.self) { i in
                DeliverableFileRow(file: message.files[i], maker: nil) { openFile(message.files[i]) }
            }
            if !human && !message.text.isEmpty { CopyTextButton(text: message.text) }
        }
        .foregroundStyle(DashboardTheme.ink)
        .frame(maxWidth: .infinity, alignment: human ? .trailing : .leading)
    }
}

struct FocusedConversation: View {
    let pair: PairState
    let member: MemberState
    let messages: [PairMessage]
    let openImage: (PairImage) -> Void
    let openFile: (PairFile) -> Void
    @State private var atEnd = true

    var body: some View {
        let entries = messages.filter { $0.involves(member.target) }
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(entries.indices, id: \.self) { index in
                        ConversationEntry(pair: pair, message: entries[index], openImage: openImage, openFile: openFile)
                    }
                    if let waiting = PendingRequest.waitingLabel(for: member.pending) {
                        Label(waiting, systemImage: "bubble.left.and.bubble.right").foregroundStyle(DashboardTheme.pink)
                    } else if member.connection == .connected && member.status == .running {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(member.task ?? "作業中…").lineLimit(2)
                        }.foregroundStyle(DashboardTheme.muted)
                    }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { atEnd = true }.onDisappear { atEnd = false }
                }
                .padding(.top, 24)
                .padding(.horizontal, 28)
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .overlay {
                if entries.isEmpty && member.status != .running && member.pending.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 30)).foregroundStyle(DashboardTheme.blue)
                        Text(pair.displayName(member.target)).font(.title2.weight(.semibold))
                        Text(member.connection == .connected ? "下の入力欄から話しかけてください。" : "接続すると会話を始められます。")
                            .foregroundStyle(DashboardTheme.muted)
                    }.allowsHitTesting(false)
                }
            }
            .onChange(of: entries.count) { _, _ in
                if atEnd { reader.scrollTo("end", anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !atEnd && !entries.isEmpty {
                    Button { reader.scrollTo("end", anchor: .bottom) } label: {
                        Image(systemName: "arrow.down").frame(width: 30, height: 30)
                            .background(DashboardTheme.surface, in: Circle())
                            .overlay(Circle().stroke(DashboardTheme.line))
                    }
                    .buttonStyle(.plain).help("最新の発言へ").padding(.bottom, 8)
                }
            }
        }
    }
}

struct ActivityDetails: View {
    let hub: PairHub
    let member: MemberState
    @State private var expanded = false
    @State private var lines: [String] = []

    var body: some View {
        Button { expanded.toggle() } label: {
            Label("実行の詳細", systemImage: "terminal")
        }
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("実行の詳細").font(.headline)
                HStack {
                    UsageMeter(label: "ctx", value: member.contextPercent, tint: DashboardTheme.sky)
                    UsageMeter(label: "5h", value: member.fiveHour, tint: DashboardTheme.blue)
                    UsageMeter(label: "7d", value: member.sevenDay, tint: DashboardTheme.violet)
                }
                PaneTerminal(lines: lines, kind: member.target.agent, muted: false, wrapsLines: true, marksHuman: true, select: {})
                    .background(DashboardTheme.terminal)
            }
            .padding(16).frame(width: 540, height: 360)
            .task(id: member.target) {
                while !Task.isCancelled {
                    let result = (try? await hub.readScreen(member.target, lines: 400)) ?? ["実行記録を取得できませんでした"]
                    guard !Task.isCancelled else { return }
                    if lines != result { lines = result }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}
