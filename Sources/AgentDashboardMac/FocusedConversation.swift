import AppKit
import DashboardCore
import SwiftUI

enum ReplyBlock: Equatable {
    case paragraph(String)
    case heading(Int, String)
    case item(String, String)
    case code(String, String)
    case table([String], [[String]])

    private static func displayLine(_ raw: String, escaped: Bool) -> String {
        guard escaped else { return raw }
        var line = raw
        if line.hasSuffix("\\"), !line.hasSuffix("\\\\") { line.removeLast() }
        for space in ["&#x20;", "&#32;"] where line.hasPrefix(space) {
            line = " " + line.dropFirst(space.count)
        }
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("\\|") {
            line = line.replacingOccurrences(of: "\\|", with: "|", options: [], range: line.range(of: "\\|"))
        }
        if let split = line.firstIndex(of: " "), line[..<split].hasSuffix("\\."),
           line[..<split].dropLast(2).allSatisfy(\.isNumber) {
            line.remove(at: line.index(split, offsetBy: -2))
        }
        for mark in ["`", "*", "(", ")", ":"] where line.contains("\\") {
            line = line.replacingOccurrences(of: "\\" + mark, with: mark)
        }
        return line
    }

    private static func cells(_ line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        var cells = [""]
        var inCode = false
        var escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if !escaped && c == "`" { inCode.toggle() }
            if !escaped && !inCode && c == "|" { cells.append("") }
            else { cells[cells.count - 1].append(c) }
            escaped = !escaped && c == "\\"
        }
        guard cells.count > 1 else { return nil }
        if cells.last == "" { cells.removeLast() }
        if cells.first == "" { cells.removeFirst() }
        return cells.isEmpty ? nil : cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static let digest = try! NSRegularExpression(
        pattern: #"https?://[^\s]+|(?<![A-Za-z0-9_])([0-9a-fA-F]{64}|[0-9a-fA-F]{40})(?![A-Za-z0-9_])"#,
        options: .caseInsensitive)

    private static func shortened(_ line: String, hashes: inout [String]) -> String {
        guard line.utf8.count >= 40 else { return line }
        var output = ""
        var start = line.startIndex
        for match in digest.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let range = Range(match.range(at: 1), in: line) else { continue }
            let hash = String(line[range])
            if !hashes.contains(hash) { hashes.append(hash) }
            output += line[start..<range.lowerBound] + hash.prefix(8) + "…" + hash.suffix(4)
            start = range.upperBound
        }
        return output.isEmpty ? line : output + line[start...]
    }

    static func parse(_ source: String) -> [ReplyBlock] {
        var hashes: [String] = []
        return parse(source, hashes: &hashes)
    }

    static func parse(_ source: String, hashes: inout [String]) -> [ReplyBlock] {
        var result: [ReplyBlock] = []
        var lines: [String] = []
        var fence: String?
        var language = ""
        func flush() {
            if !lines.isEmpty { result.append(.paragraph(lines.joined(separator: "\n"))) }
            lines.removeAll(keepingCapacity: true)
        }
        let raw = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let escaped = source.contains("]\\(http") || source.contains("&#x20;") ||
            source.contains("\\\n") || source.contains("\\*\\*") && source.contains("\\`")
        func display(_ index: Int) -> String { displayLine(raw[index], escaped: escaped) }
        var index = 0
        while index < raw.count {
            let original = raw[index]
            index += 1
            if let marker = fence {
                let trimmed = original.trimmingCharacters(in: .whitespaces)
                if trimmed.count >= marker.count && trimmed.allSatisfy({ $0 == marker.first }) {
                    result.append(.code(language, lines.joined(separator: "\n")))
                    fence = nil
                    lines.removeAll(keepingCapacity: true)
                } else { lines.append(original) }
                continue
            }
            let line = shortened(display(index - 1), hashes: &hashes)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = trimmed.prefix { $0 == trimmed.first }
                fence = String(marker)
                language = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            } else if index < raw.count, let header = cells(line), let separator = cells(display(index)),
                      header.count == separator.count,
                      separator.allSatisfy({ $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil }) {
                flush()
                index += 1
                var rows: [[String]] = []
                while index < raw.count, let row = cells(display(index)), row.count == header.count {
                    rows.append(row.map { shortened($0, hashes: &hashes) })
                    index += 1
                }
                result.append(.table(header, rows))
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

private struct ReplyBody: View, Equatable {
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

    private func table(_ header: [String], _ rows: [[String]]) -> some View {
        let all = [header] + rows
        let widths = header.indices.map { col -> CGFloat in
            let longest = all.map { $0[col].utf8.count }.max() ?? 0
            return min(col == 0 ? 166 : 390, max(92, CGFloat(longest) * 7 + 28))
        }
        return ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(all.indices, id: \.self) { row in
                    GridRow {
                        ForEach(header.indices, id: \.self) { col in
                            inline(all[row][col])
                                .font(.system(size: 14, weight: row == 0 ? .semibold : .regular))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .frame(width: widths[col], alignment: .leading)
                        }
                    }
                    .background(row == 0 ? DashboardTheme.terminalHeader : row.isMultiple(of: 2) ? DashboardTheme.blueTint : Color.clear)
                    .overlay(alignment: .bottom) { Divider().overlay(DashboardTheme.line) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(DashboardTheme.line))
        }
    }

    var body: some View {
        var hashes: [String] = []
        let blocks = ReplyBlock.parse(text, hashes: &hashes)
        return VStack(alignment: .leading, spacing: 10) {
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
                case .table(let header, let rows):
                    table(header, rows)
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
            if !hashes.isEmpty {
                DisclosureGroup("SHA の全文（\(hashes.count)件）") {
                    ForEach(hashes, id: \.self) { hash in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(verbatim: hash).font(.system(size: 13, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            CopyTextButton(text: hash).fixedSize()
                        }.padding(.vertical, 5)
                    }
                }.font(.callout).tint(DashboardTheme.sky)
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
    let team: Bool
    let openImage: (PairImage) -> Void
    let openFile: (PairFile) -> Void
    let reply: (PairMessage) -> Void

    private func name(_ participant: PairMessage.Participant, _ role: String?) -> String {
        switch participant {
        case .user: return "あなた"
        case .unknown: return "お知らせ"
        case .agent(let kind):
            if let role, let member = pair.members.first(where: { $0.target.role == role && $0.target.agent == kind }) {
                if team, let duty = member.duty, pair.members.filter({ $0.duty == duty }).count == 1 {
                    return duty
                }
                return pair.displayName(member.target)
            }
            return kindName(kind)
        }
    }

    var body: some View {
        let human = message.from == .user
        let relay = message.to != .user && (!human || team)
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
                if !message.text.isEmpty {
                    CopyTextButton(text: message.text).fixedSize()
                    if case .agent = message.from, message.fromRole != nil {
                        Button { reply(message) } label: {
                            Label("返信", systemImage: "arrowshape.turn.up.left").font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DashboardTheme.blue)
                        .fixedSize()
                        .help("宛先をこの発言をした担当にして、本文を引用で入力欄に入れる")
                    }
                }
            }
            if !message.text.isEmpty {
                if human || team {
                    ReplyBody(text: message.text).equatable()
                        .padding(.vertical, 13).padding(.horizontal, 18)
                        .background(human ? DashboardTheme.blueTint : DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder((human ? DashboardTheme.blue : tint).opacity(0.28)))
                        .padding(human ? .leading : .trailing, 42)
                } else {
                    ReplyBody(text: message.text).equatable()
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
        }
        .foregroundStyle(DashboardTheme.ink)
        .frame(maxWidth: .infinity, alignment: human ? .trailing : .leading)
    }
}

struct FocusedConversation: View {
    let pair: PairState
    let member: MemberState?
    let messages: [PairMessage]
    let conversationOrder: [Int]
    let openImage: (PairImage) -> Void
    let openFile: (PairFile) -> Void
    let reply: (PairMessage) -> Void
    @State private var atEnd = true
    /// 並べる発言の数（新しい方から）。VStack は全部の行を作るので、長い会話でメモリを使いすぎないよう区切る
    @State private var shownCount = FocusedConversation.pageSize

    /// 一度に並べる発言の数と、「前の発言を表示」で増やす数
    static let pageSize = 200

    var body: some View {
        let entries = member.map { selected in messages.indices.filter { messages[$0].involves(selected.target) } } ?? conversationOrder
        let hidden = max(0, entries.count - shownCount)
        let participants = member.map { [$0] } ?? pair.members
        let active = participants.filter { $0.connection == .connected && $0.status == .running }
        let waiting = PendingRequest.waitingLabel(for: participants.flatMap(\.pending))
        ScrollViewReader { reader in
            ScrollView {
                // LazyVStack だと、ワークスペースや会話の切り替えで行の高さの見積もりと配置が収束せず、
                // 画面が固まりメモリが増え続けた（v0.2.3〜v0.2.5）。見積もりを使わない VStack で全部の行を並べる
                VStack(alignment: .leading, spacing: 28) {
                    if hidden > 0 {
                        Button { shownCount += Self.pageSize } label: {
                            Label("前の発言を表示（あと \(hidden) 件）", systemImage: "arrow.up")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(DashboardTheme.blue)
                        .frame(maxWidth: .infinity)
                    }
                    ForEach(entries.suffix(shownCount), id: \.self) { index in
                        ConversationEntry(pair: pair, message: messages[index], team: member == nil,
                                          openImage: openImage, openFile: openFile, reply: reply)
                    }
                    if let waiting {
                        Label(waiting, systemImage: "bubble.left.and.bubble.right").foregroundStyle(DashboardTheme.pink)
                    }
                    ForEach(active, id: \.target) { worker in
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            if member == nil { Text(pair.displayName(worker.target)).fontWeight(.medium) }
                            Text(worker.task ?? "作業中…").lineLimit(2)
                        }.foregroundStyle(DashboardTheme.muted)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.top, 24)
                .padding(.horizontal, 28)
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            // 高さの見積もりが揺れても追従が反転しないよう、末尾から8pt以内で再開し、40ptを超えたら解除する。
            .onScrollGeometryChange(for: Bool.self) { geometry in
                let distance = geometry.contentSize.height - geometry.containerSize.height - geometry.contentOffset.y
                AtEndFlipProbe.lastDistance = distance
                return atEnd ? distance <= 40 : distance <= 8
            } action: { _, visible in
                AtEndFlipProbe.record(visible)
                if atEnd != visible { atEnd = visible }
            }
            .overlay {
                if entries.isEmpty && active.isEmpty && waiting == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 30)).foregroundStyle(DashboardTheme.blue)
                        Text(member.map { pair.displayName($0.target) } ?? "全体の会話").font(.title2.weight(.semibold))
                        Text(participants.contains { $0.connection == .connected }
                             ? (member == nil ? "下の入力欄で宛先を選んで話しかけてください。" : "下の入力欄から話しかけてください。")
                             : "接続すると会話を始められます。")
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

/// 【確認用】会話欄の下端判定（atEnd）が反転し続けていないかを数える（v0.2.3 の応答停止の確認）。
/// 1秒ごとに、その1秒の反転回数と最後に測った下端までの距離を NSLog に出す（Console.app で「AtEndFlipProbe」で絞る）。
/// 値は @State に置かない（置くと書き込みで画面の作り直しが増え、確認そのものが結果を変えるため）
@MainActor
enum AtEndFlipProbe {
    nonisolated(unsafe) static var lastDistance: CGFloat = 0
    private static var flips = 0
    private static var last: Bool?
    private static var windowStart = Date()

    static func record(_ visible: Bool) {
        if let last, last != visible { flips += 1 }
        last = visible
        let now = Date()
        if now.timeIntervalSince(windowStart) >= 1 {
            NSLog("AtEndFlipProbe flips=%d visible=%d distance=%.1f", flips, visible ? 1 : 0, Double(lastDistance))
            flips = 0
            windowStart = now
        }
    }
}
