import AppKit
import DashboardCore
import SwiftUI

/// 作成時はフォルダを選ぶ。名前変更時は対象の組を開いた時点で固定する。
struct PairNameSheet: View {
    let pair: PairState?
    /// 名前・フォルダ・組み合わせ・worktree を作るか（名前のほかは作るときだけ使う。#27・#67）
    let save: (String, URL?, PairCombination, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var folder: URL?
    @State private var combination: PairCombination = .claudeCodex
    /// 選んだフォルダが git のリポジトリか（nil は確かめ中・未選択）
    @State private var isRepository: Bool?
    @State private var worktree = false
    @State private var busy = false
    @State private var error: String?

    init(pair: PairState? = nil, save: @escaping (String, URL?, PairCombination, Bool) async throws -> Void) {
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
                Picker("組み合わせ", selection: $combination) {
                    ForEach(PairCombination.allCases, id: \.self) { Text($0.label).tag($0) }
                }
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
                            try await save(name.trimmingCharacters(in: .whitespacesAndNewlines), folder, combination,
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
        .disabled(busy).interactiveDismissDisabled(busy).padding(20).frame(width: 420)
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
