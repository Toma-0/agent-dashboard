import DashboardCore
import SwiftUI

/// 左の一覧で選んでいるもの: プロジェクト（計画1つ。RoadmapStore の鍵）か、どの計画にも入らないワークスペース
enum ProjectSelection: Hashable {
    case project(String)
    case unassigned
}

/// 計画の控え（roadmaps.json）を、プロジェクトの分け方のために読み続ける。ファイルは画面の外で読む
@MainActor
final class RoadmapRecords: ObservableObject {
    @Published private(set) var records: [String: RoadmapStore.Record] = [:]

    func poll() async {
        while !Task.isCancelled {
            await reload()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// 読めなければ前のまま（壊れたファイルで一覧が「プロジェクトなし」に崩れないように）
    func reload() async {
        guard let loaded = try? await Task.detached(priority: .utility, operation: { try RoadmapStore().load() }).value else { return }
        if loaded != records { records = loaded }
    }
}

// MARK: - 路線図（計画を上から下へ。同時に進むストーリーは線が分かれる）

struct ProjectRouteMap: View {
    let project: WorkspaceProject
    let roadmap: Roadmap
    let pairs: [PairState]
    let openWorkspace: (String) -> Void

    private static let rowHeight: CGFloat = 54
    private static let laneWidth: CGFloat = 28
    private static let laneColors = [DashboardTheme.sky, DashboardTheme.pink, DashboardTheme.violet, DashboardTheme.mint]

    /// タップしたストーリー（ワークスペースがまだ無いもの）。駅と、そこへ出入りする線と、行を光らせる。もう一度タップで消す
    @State private var lit: Int?

    private var lanes: [Int: Int] { WorkspaceProjects.lanes(roadmap) }
    private var mapWidth: CGFloat { CGFloat((lanes.values.max() ?? 0) + 1) * Self.laneWidth + 24 }

    var body: some View {
        let lanes = self.lanes
        let mapWidth = self.mapWidth
        let lit = self.lit
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let row = Self.rowHeight
                func point(_ number: Int) -> CGPoint {
                    CGPoint(x: 18 + CGFloat(lanes[number] ?? 0) * Self.laneWidth, y: (CGFloat(number) - 0.5) * row)
                }
                // 線: 前のストーリーから、このストーリーへ。色はこのストーリーの列の色。ほかの人の担当は点線
                for step in roadmap.steps {
                    let to = point(step.number)
                    let color = Self.laneColors[(lanes[step.number] ?? 0) % Self.laneColors.count]
                    for number in WorkspaceProjects.predecessors(of: step) {
                        let from = point(number)
                        var path = Path()
                        path.move(to: from)
                        if from.x == to.x {
                            path.addLine(to: to)
                        } else {
                            let middle = (from.y + to.y) / 2
                            path.addCurve(to: to, control1: CGPoint(x: from.x, y: middle), control2: CGPoint(x: to.x, y: middle))
                        }
                        let dash: [CGFloat] = step.owner == nil ? [] : [2, 7]
                        if lit != nil && (lit == step.number || lit == number) {
                            context.stroke(path, with: .color(color.opacity(0.35)),
                                           style: StrokeStyle(lineWidth: 22, lineCap: .round, dash: dash))
                        }
                        context.stroke(path, with: .color(color.opacity(0.25)),
                                       style: StrokeStyle(lineWidth: 10, lineCap: .round, dash: dash))
                        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: dash))
                    }
                }
                // 駅: 済み＝塗る、着手できる・進めている＝輪と点、依存待ち＝薄い輪、ほかの人＝列の色の輪
                for step in roadmap.steps {
                    let center = point(step.number)
                    let color = Self.laneColors[(lanes[step.number] ?? 0) % Self.laneColors.count]
                    let ring = Path(ellipseIn: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16))
                    if lit == step.number {
                        context.fill(Path(ellipseIn: CGRect(x: center.x - 22, y: center.y - 22, width: 44, height: 44)),
                                     with: .color(color.opacity(0.35)))
                    }
                    context.fill(Path(ellipseIn: CGRect(x: center.x - 13, y: center.y - 13, width: 26, height: 26)),
                                 with: .color(color.opacity(0.18)))
                    context.fill(ring, with: .color(DashboardTheme.terminal))
                    switch roadmap.state(of: step) {
                    case .done:
                        context.fill(ring, with: .color(color))
                    case .ready:
                        context.stroke(ring, with: .color(color), lineWidth: 4)
                        context.fill(Path(ellipseIn: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6)), with: .color(color))
                    case .blocked:
                        context.stroke(ring, with: .color(DashboardTheme.muted), lineWidth: 2)
                    case .others:
                        context.stroke(ring, with: .color(color), lineWidth: 2)
                    }
                }
                _ = size
            }
            .frame(width: mapWidth, height: CGFloat(roadmap.steps.count) * Self.rowHeight)
            .accessibilityHidden(true)
            // 行（駅と名前）のどこをタップしても: ワークスペースがあればその会話を開く、無ければ光らせる
            VStack(alignment: .leading, spacing: 0) {
                ForEach(roadmap.steps) { step in
                    label(step)
                        .padding(.horizontal, 6)
                        .background(lit == step.number ? DashboardTheme.sky.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(lit == step.number ? DashboardTheme.sky.opacity(0.7) : .clear))
                        .padding(.leading, mapWidth)
                        .frame(height: Self.rowHeight)
                        .contentShape(Rectangle())
                        .onTapGesture { open(step) }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func open(_ step: Roadmap.Step) {
        if let id = project.stepWorkspaces[step.number], pairs.contains(where: { $0.id == id }) {
            openWorkspace(id)
        } else {
            lit = lit == step.number ? nil : step.number
        }
    }

    private func label(_ step: Roadmap.Step) -> some View {
        let state = roadmap.state(of: step)
        let workspace = project.stepWorkspaces[step.number].flatMap { id in pairs.first { $0.id == id } }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(step.number)  \(step.title)")
                    .font(.system(size: 13, weight: state == .ready ? .bold : .regular, design: .monospaced))
                    .foregroundStyle(state == .blocked ? DashboardTheme.muted : DashboardTheme.ink)
                    .lineLimit(1)
                Text(Self.subtitle(step, state: state, workspace: workspace?.name))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(RoadmapSheet.color(state))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let workspace {
                Button("開く") { openWorkspace(workspace.id) }
                    .buttonStyle(DashboardButtonStyle(primary: false))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(step.number) \(step.title)、\(RoadmapSheet.label(state))")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(step) }
    }

    /// 決まった文（ワークスペースの名前と担当の名前は持ち主・AI が付けたもの）
    private static func subtitle(_ step: Roadmap.Step, state: Roadmap.StepState, workspace: String?) -> String {
        var parts = [RoadmapSheet.label(state)]
        if let owner = step.owner { parts.append("担当: \(owner)") }
        if let workspace { parts.append(workspace) }
        return parts.joined(separator: " · ")
    }
}

/// 路線図の箱（サイバーっぽく: 細い方眼・光る枠・等幅の見出し）
struct RouteMapCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: "// ROUTE_MAP  \(title)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(DashboardTheme.sky)
                    .shadow(color: DashboardTheme.sky.opacity(0.7), radius: 4)
                    .lineLimit(1)
                Spacer()
                Text("● 済み  ◉ 進められる  ○ まだ").font(.system(size: 11)).foregroundStyle(DashboardTheme.muted)
            }
            content
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background {
            ZStack {
                DashboardTheme.canvas
                Canvas { context, size in
                    var grid = Path()
                    for x in stride(from: CGFloat(0), to: size.width, by: 20) {
                        grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: CGFloat(0), to: size.height, by: 20) {
                        grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(DashboardTheme.sky.opacity(0.06)), lineWidth: 1)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DashboardTheme.sky.opacity(0.8)))
        .shadow(color: DashboardTheme.sky.opacity(0.25), radius: 10)
    }
}

// MARK: - プロジェクトの画面（路線図と、プロジェクトのワークスペースから上がった判断）

struct ProjectOverview: View {
    @ObservedObject var direct: DirectModel
    @ObservedObject var watches: PullWatches
    /// nil は「プロジェクトなし」
    let project: WorkspaceProject?
    let workspaceIDs: [String]
    let toggleSidebar: () -> Void
    let openWorkspace: (String) -> Void
    let openQuestion: (PairState, PendingRequest) -> Void
    let openRoadmap: (String) -> Void
    let openWatch: (PairState) -> Void
    /// ワークスペースの、その担当の会話を開く（draft があれば入力欄に足す）
    let openMember: (_ pairID: String, _ role: String, _ draft: String?) -> Void
    /// プロジェクトなしのまとめ役のワークスペースを作る画面を開く
    let createCoordinator: () -> Void

    /// プロジェクトなしのまとめ役として作ったワークスペース（閉じたら作り直し）
    @AppStorage("unassignedCoordinatorWorkspace") private var unassignedPJM = ""

    private var workspaces: [PairState] { workspaceIDs.compactMap { id in direct.pairs.first { $0.id == id } } }
    private var fixWorkspaces: [PairState] { workspaces.filter { $0.preset == "fix" && $0.capabilities.contains(.manage) } }
    private var watchCount: Int { watches.items.filter { workspaceIDs.contains($0.pairID) }.count }

    private struct Decision: Identifiable {
        let pair: PairState
        let request: PendingRequest
        var id: RequestKey { request.key }
    }

    private var decisions: [Decision] {
        workspaces.flatMap { pair in pair.members.flatMap(\.pending).map { Decision(pair: pair, request: $0) } }
            .sorted { ($0.request.date ?? .distantPast) < ($1.request.date ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(DashboardTheme.sky.opacity(0.35))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    chatCard
                    if let project, let roadmap = project.roadmap {
                        RouteMapCard(title: "計画（上から下へ・分かれた線は同時に進む）") {
                            ProjectRouteMap(project: project, roadmap: roadmap, pairs: direct.pairs, openWorkspace: openWorkspace)
                        }
                        if project.isHub {
                            Text("始められるストーリーのワークスペースは、PJM の計画にそってアプリが作り、実装係に頼みます。")
                                .font(.caption).foregroundStyle(DashboardTheme.muted)
                        }
                    } else if project != nil {
                        Text("案内役が話をまとめ、PJM が計画を書くと、ここに路線図が出ます。")
                            .font(.callout).foregroundStyle(DashboardTheme.muted)
                    }
                    if decisions.isEmpty {
                        Text(project == nil ? "このまとまりのワークスペースに、判断待ちはありません。"
                             : "このプロジェクトに、判断待ちはありません。")
                            .font(.callout).foregroundStyle(DashboardTheme.muted)
                    }
                    ForEach(decisions) { decision in card(decision) }
                }
                .padding(20)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private static func members(_ pair: PairState) -> [(role: String, duty: String?)] {
        pair.members.compactMap { member in member.target.role.map { (role: $0, duty: member.duty) } }
    }

    /// まとめ役: 計画があれば計画を持つワークスペースの PJM、なければ PdM とやりたいことから始める
    @ViewBuilder private var chatCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("// まとめ役").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(DashboardTheme.sky)
            if let project, project.isHub, let pair = direct.pairs.first(where: { $0.id == project.planPairID }) {
                // 新しいプロジェクト: 持ち主は案内役と1対1で話す。案内役が PdM に渡し、PdM・PJM が役の型を決めて計画を書く（PdM・PJM は裏で）
                let members = Self.members(pair)
                let presetName = pair.projectPreset.flatMap { id in RolePresets.builtIn.first { $0.id == id }?.name ?? id }
                Text(presetName.map { "役の型: \($0)" } ?? "役の型は、PdM・PJM が決めます")
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 10) {
                    if members.contains(where: { $0.role == ProjectChat.guideRole }) {
                        Button("案内役と話す") { openMember(pair.id, ProjectChat.guideRole, nil) }
                            .buttonStyle(DashboardButtonStyle(primary: true))
                    } else {
                        Button("プロジェクトの会話を開く") { openWorkspace(pair.id) }
                            .buttonStyle(DashboardButtonStyle(primary: true))
                    }
                }
                Text("PdM・PJM は案内役から受けて裏で動きます").font(.caption).foregroundStyle(DashboardTheme.muted)
            } else if let project {
                if let pair = direct.pairs.first(where: { $0.id == project.planPairID }),
                   let role = ProjectChat.partnerRole(Self.members(pair), hasPlan: true) {
                    Text("計画は PJM が持っています · \(pair.name)").font(.system(size: 14, weight: .semibold))
                    Button("PJM と話す") { openMember(pair.id, role, nil) }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                } else {
                    Text("計画を作ったワークスペースに PJM がいません").font(.callout).foregroundStyle(DashboardTheme.muted)
                }
            } else {
                // プロジェクトなし: まとめ役として作ったワークスペースの PJM と話す
                if let pair = direct.pairs.first(where: { $0.id == unassignedPJM }),
                   let role = ProjectChat.partnerRole(Self.members(pair), hasPlan: true) {
                    Text("まとめ役は PJM · \(pair.name)").font(.system(size: 14, weight: .semibold))
                    Button("PJM と話す") { openMember(pair.id, role, nil) }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                } else {
                    Text("プロジェクトなしのワークスペースをまとめる PJM を作ると、ここから話せます。")
                        .font(.callout).foregroundStyle(DashboardTheme.muted)
                    Button("まとめ役の PJM を作る") { createCoordinator() }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                        .disabled(direct.composing || direct.sending)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DashboardTheme.sky.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashboardTheme.sky.opacity(0.6)))
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button(action: toggleSidebar) {
                Image(systemName: "sidebar.left").font(.system(size: 17)).frame(width: 24, height: 28)
            }
            .buttonStyle(.plain).help("一覧の表示を切り替える")
            .accessibilityLabel("一覧の表示を切り替える")
            if let project {
                Text(verbatim: project.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                WorkspaceProgressBar(done: project.doneCount, total: project.stepCount, compact: true)
                    .frame(width: 140)
            } else {
                Text("プロジェクトなし").font(.system(size: 17, weight: .semibold))
            }
            Spacer(minLength: 4)
            watchButton
            if let project, project.roadmap != nil {
                Button { openRoadmap(project.planPairID) } label: {
                    Label("計画の操作", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .help("ストーリーからワークスペースを作る・リマインドを OK する")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 18).frame(height: 52)
        .background(LinearGradient(colors: [DashboardTheme.marine, DashboardTheme.terminalHeader, DashboardTheme.surface],
                                   startPoint: .leading, endPoint: .trailing))
    }

    @ViewBuilder private var watchButton: some View {
        let label = Label(watchCount > 0 ? "PR 監視 \(watchCount)" : "PR 監視", systemImage: "eye")
        if fixWorkspaces.count > 1 {
            Menu {
                ForEach(fixWorkspaces) { pair in Button(pair.name) { openWatch(pair) } }
            } label: { label }
            .menuStyle(.borderlessButton).fixedSize()
        } else {
            Button { if let pair = fixWorkspaces.first { openWatch(pair) } } label: { label }
                .disabled(fixWorkspaces.isEmpty)
                .help(fixWorkspaces.isEmpty ? "このまとまりに修正ワークスペースがありません" : "PR の監視を見る・足す")
        }
    }

    private func card(_ decision: Decision) -> some View {
        let name = decision.pair.displayName(decision.request.key.target)
        return VStack(alignment: .leading, spacing: 8) {
            Text("判断してほしいこと · \(decision.pair.name)")
                .font(.system(size: 12, weight: .bold)).foregroundStyle(DashboardTheme.pink)
            Text("\(name) · \(PendingRequest.waitingLabel(for: [decision.request]) ?? "確認待ち")")
                .font(.system(size: 14, weight: .semibold))
            Button("答える") { openQuestion(decision.pair, decision.request) }
                .buttonStyle(DashboardButtonStyle(primary: true))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DashboardTheme.pink.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashboardTheme.pink.opacity(0.8)))
    }
}

// MARK: - ルール（今あるルールのファイルを読むだけ）

struct RulesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let folders: [String]
    @State private var files: [RuleFile] = []
    @State private var selected: String?
    @State private var text: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ルール").font(.title2.bold())
            Text("今あるルールのファイルを読むだけです。直すときは、ファイルを直接直してください。")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
            HStack(alignment: .top, spacing: 12) {
                List(selection: $selected) {
                    section("Swift / Kotlin などのルール", .language)
                    section("AI の使い方ルール", .ai)
                }
                .frame(width: 260)
                ScrollView {
                    Group {
                        if let text {
                            Text(verbatim: text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        } else if selected != nil {
                            Text("読めませんでした（大きすぎる・文字ではないファイルは出しません）").foregroundStyle(DashboardTheme.muted)
                        } else if loaded && files.isEmpty {
                            Text("ルールのファイルが見つかりませんでした。").foregroundStyle(DashboardTheme.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .dashboardSurface()
            }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 860, height: 600)
        .task {
            let folders = self.folders
            let home = FileManager.default.homeDirectoryForCurrentUser
            files = await Task.detached(priority: .userInitiated) { RuleFiles.list(home: home, folders: folders) }.value
            loaded = true
            if selected == nil { selected = files.first?.id }
        }
        .task(id: selected) {
            text = nil
            guard let path = selected else { return }
            let read = await Task.detached(priority: .userInitiated) { RuleFiles.read(path) }.value
            if selected == path { text = read }
        }
    }

    @ViewBuilder private func section(_ title: String, _ group: RuleFile.Group) -> some View {
        let items = files.filter { $0.group == group }
        Section(title) {
            if items.isEmpty {
                Text("なし").foregroundStyle(DashboardTheme.muted)
            }
            ForEach(items) { file in
                Text(verbatim: file.title).lineLimit(1).truncationMode(.middle).tag(file.id)
            }
        }
    }
}
