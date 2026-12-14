import AppKit
import SwiftUI
import DashboardCore

private let panel = DashboardTheme.terminal
private let paneHeader = DashboardTheme.terminalHeader
private let selectedHeading = DashboardTheme.marine
private let panelBorder = DashboardTheme.line

struct PaneColumns<Content: View>: View {
    let count: Int
    let size: CGSize
    let selectedRole: String
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        let spacing: CGFloat = 12
        let width = max(370, (size.width - CGFloat(max(0, count - 1)) * spacing) / CGFloat(max(1, count)))
        ScrollViewReader { reader in
            ScrollView(.horizontal) { HStack(spacing: spacing) { content(width) } }
                .onChange(of: selectedRole, initial: true) { _, role in reader.scrollTo(role) }
        }
    }
}

struct DirectPanePreview<Controls: View>: View {
    let member: MemberState
    let hub: PairHub
    let selected: Bool
    let draft: String
    /// 見出しの名前（同じ種類が2人なら「Claude（a）」。#27）。nil なら種類の名前
    var title: String? = nil
    let select: () -> Void
    @ViewBuilder let controls: () -> Controls
    @State private var rows: [String] = []

    var body: some View {
        var sections = ScreenSections.empty
        let prompt = member.target.agent == .claude ? "❯" : "›"
        sections.input = (prompt + " " + (selected ? draft : "")).components(separatedBy: "\n")
        return PanePreview(kind: member.target.agent, title: title, status: member.status, selected: selected,
                           titleDetail: member.task ?? "", watched: false, ctx: member.contextPercent,
                           fiveHour: member.fiveHour, sevenDay: member.sevenDay, progress: member.progress,
                           chat: rows, wrapsChat: true, marksHuman: true,
                           waitingLabel: PendingRequest.waitingLabel(for: member.pending),
                           sections: sections, select: select, controls: controls)
            .task(id: member.target) {
                while !Task.isCancelled {
                    let next: [String]
                    do { next = try await hub.readScreen(member.target, lines: 400) }
                    catch { next = ["画面の末尾を取得できませんでした"] }
                    guard !Task.isCancelled else { return }
                    if next != rows { rows = next }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

private struct PanePreview<Controls: View>: View {
    let kind: AgentKind
    /// 見出しの名前。nil なら種類の名前
    var title: String? = nil
    let status: AgentStatus
    let selected: Bool
    let titleDetail: String
    let watched: Bool
    let ctx, fiveHour, sevenDay: Double?
    let progress: TaskProgress?
    let chat: [String]
    var wrapsChat = false
    /// 人が送った文に色を付ける（直接のワークスペースだけ。#99）
    var marksHuman = false
    var waitingLabel: String? = nil
    let sections: ScreenSections
    let select: () -> Void
    @ViewBuilder let controls: () -> Controls
    @State private var hovering = false
    @State private var glitchTrigger = 0
    @State private var frameOffset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var frameState: (label: String, color: Color) {
        if kind == .watcher { return ("見張り中", DashboardTheme.violet) }
        if let waitingLabel { return (waitingLabel, DashboardTheme.pink) }
        switch status {
        case .waiting: return ("入力待ち", DashboardTheme.pink)
        case .running: return ("作業中", DashboardTheme.blue)
        case .idle: return ("待機中", DashboardTheme.mint)
        case .unknown: return ("取得できません", DashboardTheme.muted)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button(action: select) {
                    HStack(spacing: 6) {
                        if kind != .watcher {
                            PaneCat(kind: kind, status: status)
                        }
                        Text(title ?? kindName(kind)).fontWeight(.semibold).foregroundStyle(DashboardTheme.terminalInk)
                        if selected {
                            Text("選択中").fontWeight(.semibold).foregroundStyle(DashboardTheme.sky)
                        }
                        Text(titleDetail)
                            .foregroundStyle(DashboardTheme.terminalMuted)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .frame(height: 31)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(titleDetail.isEmpty ? "\(title ?? kindName(kind)) の画面を選ぶ" : "\(title ?? kindName(kind)) / \(titleDetail) の画面を選ぶ")
                .accessibilityValue(frameState.label)
                .help(titleDetail)
                if kind != .watcher {
                    controls()
                        .padding(.trailing, 8)
                }
            }
            .background {
                (selected ? selectedHeading : paneHeader)
                Canvas { context, size in
                    var traces = Path()
                    for y in stride(from: CGFloat(2), to: size.height, by: 4) {
                        traces.move(to: CGPoint(x: 0, y: y))
                        traces.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(traces, with: .color(DashboardTheme.sky.opacity(0.07)), lineWidth: 1)
                }
                .allowsHitTesting(false)
            }
            if let waitingLabel {
                Text(waitingLabel)
                    .font(.caption.bold())
                    .foregroundStyle(DashboardTheme.pink)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DashboardTheme.pink.opacity(0.12))
            }
            if kind != .watcher {
                GeometryReader { geometry in
                    UsageMeter(label: "ctx", value: ctx, tint: DashboardTheme.sky)
                        .frame(width: (geometry.size.width - 32) / 3)
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(DashboardTheme.surface)
            }

            GeometryReader { geometry in
                let height = geometry.size.height
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        PaneTerminal(lines: chat, kind: kind, muted: watched, wrapsLines: wrapsChat,
                                     marksHuman: marksHuman, select: select)
                            .frame(maxHeight: .infinity)
                            .accessibilityLabel("\(title ?? kindName(kind)) のチャット")
                        if kind != .watcher {
                            VStack(spacing: 4) {
                                if let progress = progress {
                                    TaskProgressRing(done: progress.done, total: progress.total)
                                }
                                HStack(spacing: 6) {
                                    LimitLevelMeter(label: "5h", value: fiveHour)
                                    LimitLevelMeter(label: "7d", value: sevenDay)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .background(DashboardTheme.surface)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(panelBorder).frame(width: 1).allowsHitTesting(false)
                            }
                        }
                    }

                    if !sections.input.isEmpty {
                        detail(sections.input, label: sections.isDialog ? "確認の選択肢" : "入力",
                               limit: height * (sections.isDialog ? 0.48 : 0.32),
                               accent: sections.isDialog ? DashboardTheme.pink : DashboardTheme.violet)
                            .background(sections.isDialog ? paneHeader : selectedHeading)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(sections.isDialog ? DashboardTheme.pink : DashboardTheme.violet)
                                    .frame(width: 2)
                                    .allowsHitTesting(false)
                            }
                    }

                }
            }
        }
        .background(panel)
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay {
            let done = sections.status.contains { PreviewTypography.tone(for: $0, kind: kind) == .done }
            if !reduceMotion && kind != .watcher && (status == .running || status == .waiting) {
                TimelineView(.animation(minimumInterval: 1.0 / 12)) { context in
                    frameLight(time: context.date.timeIntervalSinceReferenceDate, done: done)
                }
                .allowsHitTesting(false)
            } else {
                frameLight(time: nil, done: done)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !reduceMotion && frameOffset != 0 {
                Capsule().fill(DashboardTheme.pink)
                    .frame(width: 30, height: 2)
                    .overlay {
                        Capsule().fill(DashboardTheme.sky)
                            .offset(x: frameOffset, y: -2)
                    }
                    .shadow(color: DashboardTheme.sky, radius: 3)
                    .padding(.trailing, 18)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onHover { hovering = $0 }
        .onChange(of: status) { _, _ in
            if !reduceMotion { glitchTrigger += 1 }
        }
        .task(id: glitchTrigger) {
            guard glitchTrigger > 0, !reduceMotion else { return }
            frameOffset = 5
            try? await Task.sleep(for: .milliseconds(55))
            guard !Task.isCancelled else { return }
            frameOffset = -4
            try? await Task.sleep(for: .milliseconds(50))
            if !Task.isCancelled { frameOffset = 0 }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { frameOffset = 0 }
        }
    }

    private func frameLight(time: TimeInterval?, done: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        let color = frameState.color
        let pulse = status == .waiting ? time.map { (sin($0 * 2.5) + 1) * 0.5 } ?? 1 : 1
        let thickness: CGFloat = selected ? 2 : 1
        return shape.strokeBorder(color.opacity(0.54 + 0.3 * pulse), lineWidth: thickness)
            .shadow(color: color.opacity((selected || hovering ? 0.65 : 0.42) * pulse), radius: 5)
            .overlay {
                if status == .running, let time {
                    let angle = Angle.degrees(time.truncatingRemainder(dividingBy: 3) * 120)
                    shape.strokeBorder(
                        AngularGradient(colors: [.clear, .clear, DashboardTheme.sky, .clear],
                                        center: .center, angle: angle),
                        lineWidth: thickness + 0.5
                    )
                }
            }
            .overlay(alignment: .topTrailing) {
                if done {
                    Capsule().fill(DashboardTheme.mint)
                        .frame(width: 14, height: 2)
                        .shadow(color: DashboardTheme.mint, radius: 4)
                        .padding(.trailing, 12)
                }
            }
            .accessibilityHidden(true)
    }

    private func detail(_ lines: [String], label: String, limit: CGFloat, muted: Bool = false, accent: Color = DashboardTheme.terminalMuted) -> some View {
        HStack(spacing: 0) {
            Text(label == "確認の選択肢" ? "確認" : label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
                .shadow(color: accent.opacity(muted ? 0 : 0.42), radius: 4)
                .frame(width: 34)
                .accessibilityHidden(true)
                .onTapGesture(perform: select)
            PaneTerminal(lines: lines, kind: kind, muted: muted || watched, followsBottom: false, select: select)
        }
            .frame(height: min(limit, CGFloat(lines.count) * PreviewTypography.lineHeight + 6))
            .overlay(alignment: .top) {
                Rectangle().fill(DashboardTheme.terminalMuted.opacity(0.2))
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel(label)
    }

}

private let limitRed = DashboardTheme.color(0xFF626F)
private let limitYellow = DashboardTheme.color(0xFFD368)

struct RemainingLimits: View {
    let claudeFiveHour: Double?
    let claudeSevenDay: Double?
    let codexSevenDay: Double?

    init(pairs: [PairState]) {
        let connected = pairs.flatMap(\.members).filter { $0.connection == .connected }
        func remaining(_ agent: AgentKind, _ window: KeyPath<MemberState, Double?>) -> Double? {
            let used = connected.compactMap { member -> Double? in
                guard member.target.agent == agent, let value = member[keyPath: window], value.isFinite else { return nil }
                return value
            }.max()
            return used.map { min(100, max(0, 100 - $0)) }
        }
        claudeFiveHour = remaining(.claude, \.fiveHour)
        claudeSevenDay = remaining(.claude, \.sevenDay)
        codexSevenDay = remaining(.codex, \.sevenDay)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("残りの利用枠").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DashboardTheme.muted)
            row(.claude, "5h", claudeFiveHour)
            row(.claude, "7d", claudeSevenDay, showName: false)
            row(.codex, "7d", codexSevenDay)
        }
        .fixedSize(horizontal: false, vertical: true)
        .help("接続中の全担当から、期間ごとに使用率が最も高い人の残りを表示します。— は未取得です。")
    }

    private func row(_ agent: AgentKind, _ window: String, _ remaining: Double?, showName: Bool = true) -> some View {
        let readout = remaining.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—"
        let tint = remaining.map { $0 <= 10 ? limitRed : $0 <= 30 ? limitYellow : DashboardTheme.mint } ?? DashboardTheme.muted
        let active = remaining.map { Int(($0 / 5).rounded(.up)) } ?? 0
        return HStack(spacing: 6) {
            Text(showName ? kindName(agent) : "")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(agent == .claude ? DashboardTheme.violet : DashboardTheme.sky)
                .frame(width: 47, alignment: .leading)
            Text(window).foregroundStyle(DashboardTheme.muted)
            Canvas { context, size in
                let step = size.width / 20
                let gap = min(1.4, step * 0.3)
                for index in 0..<20 {
                    let rect = CGRect(x: CGFloat(index) * step, y: 0, width: step - gap, height: size.height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(index < active ? tint : tint.opacity(0.15)))
                }
            }
            .frame(height: 10)
            Text(readout).foregroundStyle(tint).frame(width: 43, alignment: .trailing)
        }
        .font(.system(size: 12, weight: .semibold, design: .monospaced))
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kindName(agent)) \(window) の残り")
        .accessibilityValue(remaining == nil ? "未取得" : readout)
    }
}

private struct LimitLevelMeter: View {
    let label: String
    let value: Double?

    private struct Peak: Equatable {
        let level: Int
        let expiry: ContinuousClock.Instant
    }

    @State private var peak: Peak?

    private var percent: Double? { value.flatMap { $0.isFinite ? $0 : nil } }

    private static func level(_ percent: Double) -> Int {
        Int((min(100, max(0, percent)) / 5).rounded(.up))
    }

    var body: some View {
        let active = percent.map(Self.level) ?? 0
        let readout = percent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—"

        VStack(spacing: 3) {
            Text(label).foregroundStyle(DashboardTheme.muted)
            Canvas { context, size in
                let step = size.height / 20
                let gap = min(1.4, step * 0.3)
                for index in 0..<20 {
                    let tint = segmentColor(index)
                    let rect = Path(roundedRect: CGRect(x: 3, y: CGFloat(19 - index) * step,
                                                        width: size.width - 6, height: step - gap),
                                    cornerRadius: 1)
                    if index < active {
                        context.fill(rect, with: .color(tint))
                    } else if percent != nil && peak?.level == index + 1 {
                        context.stroke(rect, with: .color(tint), lineWidth: 1)
                    } else {
                        context.fill(rect, with: .color(tint.opacity(0.13)))
                    }
                }
            }
            .frame(maxHeight: 100)
            Text(readout)
                .foregroundStyle(DashboardTheme.terminalInk)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(width: 34)
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(percent == nil ? "不明" : readout)
        .onChange(of: percent) { old, new in
            guard let new else {
                peak = nil
                return
            }
            let next = Self.level(new)
            let prior = old.map(Self.level) ?? 0
            if let peak, next >= peak.level {
                self.peak = nil
            }
            if prior > next && prior >= (peak?.level ?? 0) {
                peak = Peak(level: prior, expiry: ContinuousClock.now.advanced(by: .seconds(4)))
            }
        }
        .task(id: peak) {
            guard let held = peak else { return }
            try? await ContinuousClock().sleep(until: held.expiry)
            if !Task.isCancelled && peak == held { peak = nil }
        }
    }

    private func segmentColor(_ index: Int) -> Color {
        switch index {
        case 18...: return limitRed
        case 14...: return limitYellow
        default: return DashboardTheme.mint
        }
    }
}

struct PaneCat: View {
    let kind: AgentKind
    let status: AgentStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Each row is one row of pixels: # body, + highlight, o feature, . transparent.
    private static let running = [
        """
        ....................
        .............#..#...
        .............####...
        ..##.........####...
        .#..#.......##o###..
        ....##..###########.
        .....######++####...
        ......#+########....
        .......##...##......
        ........##...###....
        .........##...##....
        ....................
        ....................
        """,
        """
        ....................
        ....................
        ..............#..#..
        ..##..........####..
        .#..#........##o##..
        ....####..#########.
        .......####++####...
        .......#+########...
        ......###......##...
        .....###........##..
        ....##............#.
        ....................
        ....................
        """,
        """
        ....................
        ...............#..#.
        ...............####.
        ..###..........####.
        .#...##.......##o###
        .......###########..
        ......##+++######...
        .....############...
        ....##.........###..
        ..###...........###.
        ....................
        ....................
        ....................
        """,
        """
        ....................
        .............#..#...
        .............####...
        ...##........####...
        ..#..#......##o###..
        ......#############.
        .......####++####...
        .......##+#####.....
        ........###.###.....
        .......##.....##....
        ......##.......##...
        ....................
        ....................
        """,
    ].map(makePixels)

    private static let waiting = makePixels("""
        ....................
        ............#...#...
        ............##.##...
        ............#####...
        ..##.......##+#+##..
        .#..#......#o###o#..
        ....##....####o####.
        .....#######++###...
        .......#########....
        .......##....#.#....
        .......##....#.#....
        ......###...##.##...
        ....................
        """)

    private static let resting = makePixels("""
        ....................
        .............#..#...
        .............####...
        ............######..
        ............##o###..
        ...........########.
        .........####+####..
        .......##++######...
        ..##...##########...
        .#..#..##########...
        .#...############...
        ..###..###########..
        ....................
        """)

    private static func makePixels(_ drawing: String) -> (body: Path, highlights: Path, features: Path) {
        var body = Path()
        var highlights = Path()
        var features = Path()
        for (row, line) in drawing.split(separator: "\n").enumerated() {
            for (column, pixel) in line.enumerated() {
                let square = CGRect(x: column + 4, y: row + 5, width: 1, height: 1)
                switch pixel {
                case "#": body.addRect(square)
                case "+": highlights.addRect(square)
                case "o": features.addRect(square)
                default: break
                }
            }
        }
        return (body, highlights, features)
    }

    var body: some View {
        Group {
            if status == .running && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 12)) { context in
                    let ticks = Int(context.date.timeIntervalSince1970 * 12)
                    sprite(Self.running[ticks % Self.running.count])
                }
            } else if status == .running {
                sprite(Self.running[2])
            } else if status == .waiting {
                sprite(Self.waiting)
            } else {
                sprite(Self.resting)
            }
        }
        .frame(width: 28, height: 23)
        .accessibilityHidden(true)
    }

    private func sprite(_ pixels: (body: Path, highlights: Path, features: Path)) -> some View {
        let tint = kind == .claude ? DashboardTheme.violet : DashboardTheme.sky
        return Canvas { context, _ in
            context.fill(pixels.body, with: .color(tint), style: FillStyle(antialiased: false))
            context.fill(pixels.highlights, with: .color(DashboardTheme.terminalInk), style: FillStyle(antialiased: false))
            context.fill(pixels.features, with: .color(DashboardTheme.canvas), style: FillStyle(antialiased: false))
        }
    }
}

enum PreviewTypography {
    enum Tone: Equatable {
        case waiting, running, done, prompt, info
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let lineHeight: CGFloat = 16
    static let inset = NSSize(width: 7, height: 6)

    private static let rules: [AgentKind: [(NSRegularExpression, Tone)]] = [
        .claude: compile([
            (#"Tab to amend\s*·\s*esc to cancel\s*$"#, .waiting),
            (#"(?:[⏵▶]+.*?\b)?esc to cancel\s*$"#, .waiting),
            (#"[✻✽✶✳✢·*]\s+\w+\s+for\s+\d.*?(?:·\s*done\s+\d{1,2}:\d{2}\b|$)"#, .done),
            (#"[✻✽✶✳✢·*]\s+.+?…\s*\(\d+[hms]\b"#, .running),
            (#"(?:[⏵▶]+.*?\b)?esc to interrupt\s*$"#, .running),
            (#"❯(?:\s|$)"#, .prompt),
            (#"(?:Opus|Sonnet|Haiku)(?:\s[^│]+)?\s*│\s*ctx\b"#, .info),
        ]),
        .codex: compile([
            (#"Would you like to run the following command\?\s*$"#, .waiting),
            (#"Press enter to confirm(?: or esc to cancel)?\s*$|esc to cancel\s*$"#, .waiting),
            (#"[•▸◦─]\s+Worked for\s+\d"#, .done),
            (#"[•▸]\s+(?:Running\s+\S|Working(?:…|\.{3}|\b))"#, .running),
            (#"›(?:\s|$)"#, .prompt),
            (#"(?:GPT-[\w.-]+|o\d[\w.-]*|Codex[\w.-]*)(?:\s[^·]+)?\s*·\s*(?:~?/)"#, .info),
            (#"← for agents\s*·\s*\? for shortcuts\s*$"#, .info),
        ]),
    ]

    private static func compile(_ entries: [(String, Tone)]) -> [(NSRegularExpression, Tone)] {
        entries.compactMap { pattern, tone in
            (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)).map { ($0, tone) }
        }
    }

    static func tone(for line: String, kind: AgentKind) -> Tone? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return rules[kind]?.first { pattern, _ in
            pattern.firstMatch(in: trimmed, options: .anchored, range: range) != nil
        }?.1
    }

    /// 直接のワークスペースの画面で、人が送った文か（#99）。DirectSource は送った文を「› 」で始め、2行目からは「  」で字下げする。
    /// 「› 」で始まっても、取り次ぎ（[Claude から]・[相方から]）・作業表（[作業表から]）・つながりの確かめは AI かアプリが送った文
    static func humanBlock(starting line: String) -> Bool {
        guard line == "›" || line.hasPrefix("› ") else { return false }
        let body = line.dropFirst(2)
        return !(body.hasPrefix("[つながりの確かめ] ")
            || body.range(of: #"^\[[^\]\n]*から\] "#, options: .regularExpression) != nil)
    }

    /// marksHuman: 人が送った文のまとまりに背景の色を付ける（直接のワークスペースの画面だけ。#99）
    static func text(_ lines: [String], kind: AgentKind, muted: Bool, wrapsLines: Bool = false,
                     marksHuman: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.lineBreakMode = wrapsLines ? .byWordWrapping : .byClipping
        let bold = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        var human = false
        let code = ScreenCode.parse(lines)
        for (index, line) in lines.enumerated() {
            if marksHuman {
                // 印の行でまとまりが変わる。字下げの行は前のまとまりの続き
                if !line.hasPrefix("  ") { human = humanBlock(starting: line) }
                if human {
                    let value = line + (index == lines.count - 1 ? "" : "\n")
                    result.append(NSAttributedString(string: value, attributes: [
                        .font: line.hasPrefix("›") ? bold : font,
                        .foregroundColor: rgb(0xFFE3F6),
                        .backgroundColor: rgb(0x4A2452),
                        .paragraphStyle: paragraph,
                    ]))
                    continue
                }
            }
            // ``` で囲まれたコード（#126）: 背景の色を付け、開きの行に「コピー」を出す。``` の行そのものは見せない
            let newline = index == lines.count - 1 ? "" : "\n"
            let codeAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: rgb(0xEDF3FF),
                .backgroundColor: rgb(0x0B1220),
                .paragraphStyle: paragraph,
            ]
            switch code.rows[index] {
            case .open(let block):
                let prefix = line.hasPrefix("  ") ? "  " : String(line.prefix { $0 != " " }) + " "
                let language = code.blocks[block].language
                result.append(NSAttributedString(string: prefix, attributes: [.font: font, .paragraphStyle: paragraph]))
                var label = codeAttributes
                label[.foregroundColor] = rgb(0xA5B9E0)
                result.append(NSAttributedString(string: language.isEmpty ? "コード  " : "コード（\(language)）  ", attributes: label))
                var copy = codeAttributes
                copy[.foregroundColor] = rgb(0xABC8FF)
                copy[.link] = copyLink(block)
                result.append(NSAttributedString(string: "コピー", attributes: copy))
                result.append(NSAttributedString(string: newline, attributes: [.font: font, .paragraphStyle: paragraph]))
                continue
            case .code:
                result.append(NSAttributedString(string: line + newline, attributes: codeAttributes))
                continue
            case .close:
                result.append(NSAttributedString(string: (line.hasPrefix("  ") ? "  " : "") + newline,
                                                 attributes: [.font: font, .paragraphStyle: paragraph]))
                continue
            case .plain:
                break
            }
            let tone = tone(for: line, kind: kind)
            let foreground: NSColor
            switch tone {
            case .waiting: foreground = rgb(0x192542)
            case .running: foreground = rgb(0xABC8FF)
            case .done: foreground = rgb(0x9DDFC9)
            case .prompt: foreground = rgb(0xD3C5FF)
            case .info: foreground = rgb(0xA5B9E0)
            case nil: foreground = rgb(muted ? 0xA0ACC0 : 0xEDF3FF)
            }
            let value = line + (index == lines.count - 1 ? "" : "\n")
            var attributes: [NSAttributedString.Key: Any] = [
                .font: tone == .waiting || tone == .done || tone == .prompt ? bold : font,
                .foregroundColor: foreground,
                .paragraphStyle: paragraph,
            ]
            if tone == .waiting { attributes[.backgroundColor] = rgb(0xBCEAFF) }
            result.append(NSAttributedString(string: value, attributes: attributes))
        }
        return result
    }

    /// コードの「コピー」の行き先（#126）。押されたら PaneTerminal がそのコードを写す
    static func copyLink(_ block: Int) -> URL {
        URL(string: "agent-dashboard-copy:\(block)")!
    }

    /// 「コピー」の行き先から、コードの番号を読む。ほかの行き先なら nil
    static func copyBlock(_ link: Any) -> Int? {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, url.scheme == "agent-dashboard-copy" else { return nil }
        return Int(url.absoluteString.dropFirst("agent-dashboard-copy:".count))
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                blue: Double(hex & 255) / 255, alpha: 1)
    }
}
