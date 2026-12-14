import AppKit
import QuartzCore
import SwiftUI
import DashboardCore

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
                RunningCat(kind: kind).allowsHitTesting(false)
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

    // 一覧や担当欄を毎コマ更新せず、猫の絵だけを切り替える。
    private struct RunningCat: NSViewRepresentable {
        let kind: AgentKind
        private static let claude = frames(DashboardTheme.violet)
        private static let codex = frames(DashboardTheme.sky)

        private static func frames(_ tint: Color) -> [CGImage] {
            PaneCat.running.compactMap { pixels in
                guard let context = CGContext(data: nil, width: 28, height: 23, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.translateBy(x: 0, y: 23)
                context.scaleBy(x: 1, y: -1)
                context.setShouldAntialias(false)
                for (path, color) in [(pixels.body, tint), (pixels.highlights, DashboardTheme.terminalInk),
                                      (pixels.features, DashboardTheme.canvas)] {
                    context.setFillColor(NSColor(color).cgColor)
                    context.addPath(path.cgPath)
                    context.fillPath()
                }
                return context.makeImage()
            }
        }

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.layer = CALayer()
            view.wantsLayer = true
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            guard let layer = view.layer, layer.animation(forKey: kind.rawValue) == nil else { return }
            let frames = kind == .claude ? Self.claude : Self.codex
            layer.removeAllAnimations()
            layer.contents = frames.first
            layer.magnificationFilter = .nearest
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = frames
            animation.calculationMode = .discrete
            animation.duration = Double(frames.count) / 12
            animation.repeatCount = .infinity
            layer.add(animation, forKey: kind.rawValue)
        }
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
