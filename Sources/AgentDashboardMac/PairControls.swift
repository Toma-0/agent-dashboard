import AppKit
import DashboardCore
import SwiftUI

/// 作るときに選ぶ、人数・種類・役の型・担当。何も選ばなければ Claude ＋ Codex の2人（今までの決まった形）
struct PairPlan: Equatable {
    struct Member: Equatable {
        var kind: AgentKind
        /// 担当の役の名前（役の型の役）。nil は担当なし
        var duty: String?
    }
    /// 役の型の名前。nil は型なし（担当の決まりを渡さない）
    var preset: String?
    /// 役 a・b・c… の順（2〜5 人。RolePresets.maxMembers）
    var members: [Member] = [Member(kind: .claude), Member(kind: .codex)]
}

/// 作成時はフォルダを選ぶ。名前変更時は対象の組を開いた時点で固定する。
struct PairNameSheet: View {
    let pair: PairState?
    /// 名前・フォルダ・人数と担当・worktree を作るか（名前のほかは作るときだけ使う。#27・#67）
    let save: (String, URL?, PairPlan, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var folder: URL?
    @State private var plan = PairPlan()
    /// 選べる役の型（アプリに入っている型と、型のフォルダの型）。読み終わるまでは、アプリに入っている型だけ
    @State private var presets: [RolePreset] = RolePresets.builtIn
    /// 型のフォルダで使わなかった型の知らせ
    @State private var presetProblems: [RolePresets.Problem] = []
    /// 選んだフォルダが git のリポジトリか（nil は確かめ中・未選択）
    @State private var isRepository: Bool?
    @State private var worktree = false
    @State private var busy = false
    @State private var error: String?

    init(pair: PairState? = nil, save: @escaping (String, URL?, PairPlan, Bool) async throws -> Void) {
        self.pair = pair
        self.save = save
        _name = State(initialValue: pair?.name ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(pair == nil ? "ワークスペースを作成する" : "ワークスペースの名前を変更").font(.headline)
            TextField("ワークスペースの名前", text: $name)
            if pair == nil {
                HStack {
                    Button("フォルダを選ぶ") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            folder = url
                            if name.isEmpty { name = url.lastPathComponent }
                            checkRepository(url)
                        }
                    }
                    Text(folder?.path ?? "未選択").lineLimit(2).truncationMode(.middle)
                }
                memberPicker
                // リポジトリの隣に、このワークスペース用の worktree を作る（#67）
                Toggle("worktree を作る（リポジトリの隣に、このワークスペース用のフォルダとブランチを作る）", isOn: $worktree)
                    .disabled(isRepository != true)
                if folder != nil && isRepository == false {
                    Text("選んだフォルダは git のリポジトリではないので、worktree は作れません")
                        .font(.caption).foregroundStyle(DashboardTheme.muted)
                }
            }
            if let error { Text(error).foregroundStyle(DashboardTheme.pink) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(pair == nil ? "作成" : "変更") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await save(name.trimmingCharacters(in: .whitespacesAndNewlines), folder, plan,
                                           worktree && isRepository == true)
                            dismiss()
                        }
                        catch { self.error = (error as? PairHubError)?.description ?? "保存できませんでした。" }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (pair == nil && folder == nil))
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy).padding(20).frame(width: 460)
        .task {
            // 型のフォルダはファイルを読むので、画面の外で読む（作るときだけ）
            guard pair == nil else { return }
            let loaded = await Task.detached(priority: .userInitiated) { RolePresets.load() }.value
            presets = loaded.presets
            presetProblems = loaded.problems
        }
    }

    /// 役の型・人数・1人ずつの種類と担当
    @ViewBuilder private var memberPicker: some View {
        Picker("役の型", selection: Binding(get: { plan.preset }, set: { choosePreset($0) })) {
            Text("なし").tag(String?.none)
            ForEach(presets, id: \.id) { Text($0.name).tag(Optional($0.id)) }
        }
        Stepper("人数: \(plan.members.count) 人", value: Binding(get: { plan.members.count }, set: { resize($0) }),
                in: 2...RolePresets.maxMembers)
        ForEach(plan.members.indices, id: \.self) { index in
            HStack {
                // 役の名前（a〜e。ほかの人への送り方の宛先）
                Text(MemberRole.allCases[index].rawValue).font(.system(.body, design: .monospaced)).frame(width: 16)
                Picker("種類", selection: Binding(get: { member(index).kind }, set: { chooseKind($0, at: index) })) {
                    Text("Claude").tag(AgentKind.claude)
                    Text("Codex").tag(AgentKind.codex)
                }
                .labelsHidden().frame(width: 110)
                if let preset = selectedPreset {
                    Picker("担当", selection: Binding(get: { member(index).duty }, set: { if plan.members.indices.contains(index) { plan.members[index].duty = $0 } })) {
                        Text("担当なし").tag(String?.none)
                        ForEach(preset.roles.filter { $0.allows(member(index).kind) }, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                }
            }
        }
        ForEach(presetProblems, id: \.description) { problem in
            Text(problem.description).font(.caption).foregroundStyle(DashboardTheme.muted)
        }
    }

    /// 人数を減らした直後に、消えた行の値を読まれても落ちないように（範囲の外は担当なしの Claude として読む）
    private func member(_ index: Int) -> PairPlan.Member {
        plan.members.indices.contains(index) ? plan.members[index] : PairPlan.Member(kind: .claude)
    }

    private var selectedPreset: RolePreset? {
        plan.preset.flatMap { id in presets.first { $0.id == id } }
    }

    /// 型を選んだら、型の役を上から1人ずつ割り当てる（5人まで。Codex だけが担える役は Codex、ほかは Claude）。
    /// 役が1つの型では、担当なしの Codex を足して2人にする。「なし」に戻したら、種類は残して担当を外す
    private func choosePreset(_ id: String?) {
        plan.preset = id
        guard let preset = presets.first(where: { $0.id == id }) else {
            for index in plan.members.indices { plan.members[index].duty = nil }
            return
        }
        var members = preset.roles.prefix(RolePresets.maxMembers).map { role in
            PairPlan.Member(kind: role.allows(.claude) ? .claude : .codex, duty: role.id)
        }
        if members.count < 2 { members.append(PairPlan.Member(kind: .codex)) }
        plan.members = members
    }

    /// 人数を変える。増やした人は担当なしの Claude、減らすときは後ろから外す
    private func resize(_ count: Int) {
        let count = min(max(count, 2), RolePresets.maxMembers)
        while plan.members.count < count { plan.members.append(PairPlan.Member(kind: .claude)) }
        if plan.members.count > count { plan.members.removeLast(plan.members.count - count) }
    }

    /// 種類を変える。今の担当をその種類が担えなければ、担当を外す
    private func chooseKind(_ kind: AgentKind, at index: Int) {
        guard plan.members.indices.contains(index) else { return }
        plan.members[index].kind = kind
        if let duty = plan.members[index].duty, selectedPreset?.roles.first(where: { $0.id == duty })?.allows(kind) != true {
            plan.members[index].duty = nil
        }
    }

    /// git を待つので、画面の外で確かめる。確かめているあいだに別のフォルダを選んだら、前の答えは使わない
    private func checkRepository(_ url: URL) {
        isRepository = nil
        worktree = false
        Task {
            let root = await Task.detached(priority: .userInitiated) { Worktree.repositoryRoot(of: url) }.value
            if folder == url { isRepository = root != nil }
        }
    }
}

enum PairManagementAction { case open, remove, rename }

struct PairManagementMenu: View {
    let pair: PairState
    let perform: (PairManagementAction) -> Void
    @State private var confirmation: PairManagementAction?

    var body: some View {
        if pair.capabilities.contains(.manage) {
            Menu("ワークスペース設定") {
                Button("名前を変更") { perform(.rename) }
                let active = pair.members.contains { $0.connection == .connected || $0.connection == .connecting }
                if active {
                    Button("つなぎ直す…") { confirmation = .open }
                } else {
                    Button("開く") { perform(.open) }
                }
                Button("一覧から外す…") { confirmation = .remove }
            }
            .alert("「\(pair.name)」\(prompt)", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { action in
                Button("取消", role: .cancel) {}
                Button(action == .remove ? "一覧から外す" : "つなぎ直す", role: .destructive) { perform(action) }
            } message: { _ in Text("ワークスペースの接続を終了します。会話の記録は残ります。") }
        }
    }

    private var prompt: String {
        confirmation == .remove ? "を一覧から外しますか？" : "をつなぎ直しますか？"
    }
}

struct MemberActivity: View {
    let member: MemberState
    let reconnect: () -> Void
    let interrupt: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let task = member.task, !task.isEmpty { Text(task).font(.callout) }
            HStack {
                switch member.connection {
                case .connecting: ProgressView().controlSize(.small); Text("起動中")
                case .failed(let reason), .disconnected(let reason):
                    Text(reason).foregroundStyle(.secondary)
                    if member.target.pane == nil { Button("つなぎ直す", action: reconnect) }
                case .connected:
                    if member.target.pane == nil && member.status == .running {
                        Button("作業を止める", action: interrupt)
                    }
                }
            }
        }
    }
}

struct TaskProgressRing: View {
    let done: Int
    let total: Int

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                Circle().stroke(DashboardTheme.line, lineWidth: 3)
                Circle().trim(from: 0, to: total > 0 ? CGFloat(done) / CGFloat(total) : 0)
                    .stroke(DashboardTheme.sky, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }.frame(width: 18, height: 18)
            Text("\(done)/\(total)").font(.caption.monospacedDigit())
        }.accessibilityElement(children: .ignore).accessibilityLabel("進み具合、\(total)件中\(done)件完了")
    }
}

/// 選択と管理操作は親に渡し、履歴は押した人の分だけを開く。
struct PairMemberCard<History: View, Activity: View>: View {
    let kind: AgentKind
    var name: String? = nil
    let status: AgentStatus?
    let selected: Bool
    let selectable: Bool
    let context: Double?
    let fiveHour: Double?
    let sevenDay: Double?
    let progress: TaskProgress?
    let select: () -> Void
    @ViewBuilder let history: () -> History
    @ViewBuilder let activity: () -> Activity

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(action: select) {
                    HStack {
                        if let status { PaneCat(kind: kind, status: status) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kindName(kind)).font(.headline)
                            if let name { Text(name).font(.caption).lineLimit(1).truncationMode(.middle).help(name) }
                        }
                        if let status { AgentStatusLabel(kind: kind, state: status) }
                        if selected { Image(systemName: "checkmark.circle.fill") }
                        Spacer()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(kindName(kind))\(name.map { " / " + $0 } ?? "") を宛先に選ぶ")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!selectable)
                history()
            }
            activity()
            if status != nil {
                HStack {
                    UsageMeter(label: "ctx", value: context, tint: DashboardTheme.sky)
                    UsageMeter(label: "5h", value: fiveHour, tint: DashboardTheme.mint)
                    UsageMeter(label: "7d", value: sevenDay, tint: DashboardTheme.violet)
                }
                if let progress { TaskProgressRing(done: progress.done, total: progress.total) }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .topLeading).dashboardSurface()
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? DashboardTheme.sky : .clear).allowsHitTesting(false))
    }
}
