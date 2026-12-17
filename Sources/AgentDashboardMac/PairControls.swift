import AppKit
import DashboardCore
import SwiftUI

/// 作るときに選ぶ、人数・種類・役の型・担当。何も選ばなければ Claude ＋ Codex の2人（今までの決まった形）
/// （片方の CLI しか見つからない Mac では、作成の画面が、見つかった種類の2人に変える）
struct PairPlan: Equatable {
    struct Member: Equatable {
        var kind: AgentKind
        /// 担当の役の名前（役の型の役）。nil は担当なし
        var duty: String?
    }
    /// 役の型の名前。nil は型なし（担当の決まりを渡さない）
    var preset: String?
    var useEditor = false
    var defaultAccess: WorkspaceAccess? = .delegated
    /// 役 a・b・c… の順（2〜5 人。RolePresets.maxMembers）
    var members: [Member] = [Member(kind: .claude), Member(kind: .codex)]
    /// 種類ごとのアカウント（AgentAccount の id）。無い種類はいつもの
    var accounts: [AgentKind: String] = [:]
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
    /// この Mac で見つかった種類（Onboarding.installedKinds）。nil は確かめ中。見つからない種類の人がいれば作成できない
    @State private var installed: Set<AgentKind>?
    @State private var delegationKinds: Set<AgentKind>?
    @State private var choseAccess = false
    @State private var busy = false
    @State private var error: String?
    /// 登録したアカウント（AccountStore）。読めなければ nil（いつものだけ選べる）
    @State private var accountList: [AgentAccount]? = []
    @State private var showingAccounts = false
    /// 新しいプロジェクトとして作る（見出しを変え、はじめの役の型を「開発」にする）
    private let startsProject: Bool
    /// プロジェクトなしのまとめ役（PJM と PdM の2人）として作る
    private let startsCoordinator: Bool
    /// 新しいプロジェクトのとき、PdM に渡すフォームの中身（作ったあと入力欄に入れる）
    private let kickoff: Binding<ProjectChat.Kickoff>?

    /// initialName・initialFolder は作るときのはじめの値（計画のストーリーから作るとき）
    init(pair: PairState? = nil, initialName: String = "", initialFolder: URL? = nil, startsProject: Bool = false,
         startsCoordinator: Bool = false, kickoff: Binding<ProjectChat.Kickoff>? = nil,
         save: @escaping (String, URL?, PairPlan, Bool) async throws -> Void) {
        self.pair = pair
        self.startsProject = startsProject
        self.startsCoordinator = startsCoordinator
        self.kickoff = kickoff
        self.save = save
        _name = State(initialValue: pair?.name ?? initialName)
        _folder = State(initialValue: pair == nil ? initialFolder : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(pair != nil ? "ワークスペースの名前を変更" : startsProject ? "プロジェクトを作成する"
                 : startsCoordinator ? "まとめ役の PJM を作成する" : "ワークスペースを作成する").font(.headline)
            if startsCoordinator {
                Text("プロジェクトなしのワークスペースをまとめる PJM です。ワークスペースは2人からなので、PdM も一緒に入ります。")
                    .font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            if startsProject {
                Text("やりたいことを書くだけで始まります。話すのは案内役だけ。PdM がまとめ、PdM・PJM が役の型を決め、PJM が計画を書いてワークスペースを作ります。")
                    .font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            if let kickoff, pair == nil {
                TextField("やりたいこと", text: kickoff.want, axis: .vertical).lineLimit(3...8)
            } else {
                TextField("ワークスペースの名前", text: $name)
            }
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
                // 新しいプロジェクトは、やりたいこととフォルダだけ（人・アカウント・エディタ・worktree は決まりのまま）。決まり（任せる・聞く）は選べる
                if !startsProject {
                    memberPicker
                    accountPicker
                }
                accessPicker
                if !startsProject {
                    Toggle("コードエディタを使用する", isOn: $plan.useEditor)
                    // リポジトリの隣に、このワークスペース用の worktree を作る（#67）
                    Toggle("worktree を作る（リポジトリの隣に、このワークスペース用のフォルダとブランチを作る）", isOn: $worktree)
                        .disabled(isRepository != true)
                    if folder != nil && isRepository == false {
                        Text("選んだフォルダは git のリポジトリではないので、worktree は作れません")
                            .font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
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
                            try await save(resolvedName, folder, plan,
                                           worktree && isRepository == true)
                            dismiss()
                        }
                        catch { self.error = (error as? PairHubError)?.description ?? "保存できませんでした。" }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(resolvedName.isEmpty || (pair == nil && folder == nil)
                          || (pair == nil && kickoff?.wrappedValue.isReady == false)
                          || (pair == nil && (!missingKinds.isEmpty || (plan.defaultAccess == .delegated && canDelegate != true))))
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy).padding(20).frame(width: 460)
        .task {
            // 型のフォルダはファイルを読むので、画面の外で読む（作るときだけ）
            guard pair == nil else { return }
            if let folder, isRepository == nil { checkRepository(folder) }
            // 子の場所を探すので、これも画面の外で。片方しか無ければ、まだ選んでいない既定の種類をそちらにする
            let kinds = await Task.detached(priority: .userInitiated) { Onboarding.installedKinds() }.value
            installed = kinds
            // 新しいプロジェクトは PdM と PJM のいる「開発」の型から始める（あとで変えられる）
            // まとめ役は「開発」の型の PJM と PdM だけ（あとで変えられる）
            // 新しいプロジェクトも、プロジェクトの PdM と PJM の2人（ワークスペースは PJM が作る）
            if (startsCoordinator || startsProject) && plan.preset == nil {
                choosePreset("development")
                // 新しいプロジェクトは案内役（担当なし）・PdM・PJM、まとめ役は PdM と PJM
                plan.members = startsProject
                    ? ProjectChat.projectDuties.map { duty in
                        PairPlan.Member(kind: plan.members.first { $0.duty == duty && duty != nil }?.kind
                                        ?? (kinds.contains(.claude) ? .claude : .codex), duty: duty)
                    }
                    : ProjectChat.coordinatorDuties.compactMap { duty in plan.members.first { $0.duty == duty } }
                // PJM は Claude に（Notion を読む・Slack のリマインドを送るのは Claude の道具。計画の操作のリマインドは Claude にしか頼めない）
                if kinds.contains(.claude), let index = plan.members.firstIndex(where: { $0.duty == "pjm" }) {
                    plan.members[index].kind = .claude
                }
            }
            for index in plan.members.indices where !kinds.contains(plan.members[index].kind) {
                if let other = preferredKind(allowing: { _ in true }), other != plan.members[index].kind { chooseKind(other, at: index) }
            }
            let loaded = await Task.detached(priority: .userInitiated) { RolePresets.load() }.value
            presets = loaded.presets
            presetProblems = loaded.problems
            await reloadAccounts()
            delegationKinds = await Task.detached(priority: .userInitiated) {
                let supports = DirectSource.Factory.live.supportsDelegation
                return kinds.filter { supports($0) }
            }.value
        }
        .sheet(isPresented: $showingAccounts) {
            AccountsSheet { Task { await reloadAccounts() } }
        }
    }

    /// 名前。新しいプロジェクトは、やりたいことの1行目（30文字まで）
    private var resolvedName: String {
        if let kickoff, pair == nil {
            let first = kickoff.wrappedValue.want.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return String(first.trimmingCharacters(in: .whitespacesAndNewlines).prefix(30))
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canDelegate: Bool? {
        guard let delegationKinds else { return nil }
        return plan.members.allSatisfy { delegationKinds.contains($0.kind) }
    }

    private var accessPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("既定の承認方法", selection: Binding(get: { plan.defaultAccess }, set: {
                plan.defaultAccess = $0
                choseAccess = true
            })) {
                Text("従来の組の設定").tag(WorkspaceAccess?.none)
                Text(MemberAccess.ask.rawValue).tag(Optional(WorkspaceAccess.ask))
                Text(MemberAccess.delegated.rawValue).tag(Optional(WorkspaceAccess.delegated))
                    .disabled(canDelegate != true)
            }
            Text(accessHint).font(.caption).foregroundStyle(DashboardTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: canDelegate) { _, available in
            if available == false && plan.defaultAccess == .delegated {
                plan.defaultAccess = .ask
                choseAccess = false
            } else if available == true && !choseAccess {
                plan.defaultAccess = .delegated
            }
        }
    }

    private var accessHint: String {
        if canDelegate == nil { return "「代わりに承認」への対応を確認中です。" }
        if canDelegate == false { return "対応を確認できない担当がいるため「代わりに承認」は選べません。" }
        switch plan.defaultAccess {
        case .delegated: return "全員が対応する操作の承認を代行します。つなぎ直したときも有効です。"
        case .ask: return "全員から届く実行の確認に自分で回答します。つなぎ直したときも有効です。"
        case nil: return "従来どおり、組の自動許可や個別の許可ルールを使います。"
        }
    }

    /// 種類ごとのアカウント（人にいる種類だけ）。作ったあとは変えられない
    @ViewBuilder private var accountPicker: some View {
        ForEach([AgentKind.claude, .codex].filter { kind in plan.members.contains { $0.kind == kind } }, id: \.self) { kind in
            Picker("\(kindName(kind)) のアカウント", selection: Binding(get: { plan.accounts[kind] }, set: { plan.accounts[kind] = $0 })) {
                Text("いつもの").tag(String?.none)
                ForEach((accountList ?? []).filter { $0.agentKind == kind }) { Text($0.name).tag(Optional($0.id)) }
            }
        }
        HStack {
            if accountList == nil {
                Text("アカウントの一覧（accounts.json）を読めませんでした").font(.caption).foregroundStyle(DashboardTheme.pink)
            } else {
                Text("アカウントはあとから変えられません").font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            Spacer()
            Button("アカウントを管理…") { showingAccounts = true }
        }
    }

    /// ファイルを読むので画面の外で。登録から消えたものを選んでいたら、いつものに戻す
    private func reloadAccounts() async {
        let loaded = await Task.detached(priority: .userInitiated) { () -> [AgentAccount]? in try? AccountStore().load() }.value
        accountList = loaded
        for (kind, id) in plan.accounts where !(loaded ?? []).contains(where: { $0.id == id && $0.agentKind == kind }) {
            plan.accounts[kind] = nil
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
                    Text(kindLabel(.claude)).tag(AgentKind.claude)
                    Text(kindLabel(.codex)).tag(AgentKind.codex)
                }
                .labelsHidden().frame(width: 110)
                if let preset = selectedPreset {
                    Picker("担当", selection: Binding(get: { member(index).duty }, set: { if plan.members.indices.contains(index) { plan.members[index].duty = $0 } })) {
                        Text("担当なし").tag(String?.none)
                        ForEach(preset.roles.filter { $0.allows(member(index).kind) }, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    if let role = preset.roles.first(where: { $0.id == member(index).duty }), let effort = role.effort {
                        let model = role.initialModel(for: member(index).kind)
                        Text((model.map { $0 + " · " } ?? "") + effort)
                            .font(.caption).foregroundStyle(DashboardTheme.muted)
                    }
                }
            }
        }
        if installed?.isEmpty == true {
            Text("この Mac で Claude Code・Codex CLI のどちらも見つかりません。「準備」の画面で確かめてください。")
                .font(.caption).foregroundStyle(DashboardTheme.pink)
        } else if !missingKinds.isEmpty {
            Text("見つからない種類（\(missingKinds.map(kindName).joined(separator: "・"))）の人がいるので、作成できません。種類を変えるか、「準備」の画面で確かめてください。")
                .font(.caption).foregroundStyle(DashboardTheme.pink)
        }
        ForEach(presetProblems, id: \.description) { problem in
            Text(problem.description).font(.caption).foregroundStyle(DashboardTheme.muted)
        }
    }

    /// 人数を減らした直後に、消えた行の値を読まれても落ちないように（範囲の外は担当なしの Claude として読む）
    private func member(_ index: Int) -> PairPlan.Member {
        plan.members.indices.contains(index) ? plan.members[index] : PairPlan.Member(kind: .claude)
    }

    /// 人に選ばれているのに、この Mac で見つからない種類（確かめ中は空）
    private var missingKinds: [AgentKind] {
        guard let installed else { return [] }
        return [AgentKind.claude, .codex].filter { kind in !installed.contains(kind) && plan.members.contains { $0.kind == kind } }
    }

    private func kindName(_ kind: AgentKind) -> String { kind == .claude ? "Claude" : "Codex" }

    private func kindLabel(_ kind: AgentKind) -> String {
        guard let installed, !installed.contains(kind) else { return kindName(kind) }
        return kindName(kind) + "（見つかりません）"
    }

    /// 選ぶ種類: Claude → Codex の順に、見つかっていて（確かめ中は見つかった扱い）allows が通るもの。どれも無ければ nil
    private func preferredKind(allowing allows: (AgentKind) -> Bool) -> AgentKind? {
        [AgentKind.claude, .codex].first { allows($0) && (installed?.contains($0) ?? true) }
    }

    private var selectedPreset: RolePreset? {
        plan.preset.flatMap { id in presets.first { $0.id == id } }
    }

    /// 型を選んだら、型の役を上から1人ずつ割り当てる（5人まで。種類は役のおすすめ。おすすめが無ければ、Codex だけが担える役は Codex、ほかは Claude。
    /// ただし見つからない種類は避ける。役が担える種類がどれも見つからなければ、今までどおりの種類にして、作成できない注意を出す）。
    /// 役が1つの型では、担当なしの人（Codex。見つからなければ Claude）を足して2人にする。「なし」に戻したら、種類は残して担当を外す
    private func choosePreset(_ id: String?) {
        plan.preset = id
        guard let preset = presets.first(where: { $0.id == id }) else {
            for index in plan.members.indices { plan.members[index].duty = nil }
            return
        }
        var members = preset.roles.prefix(RolePresets.maxMembers).map { role -> PairPlan.Member in
            let recommended = role.recommendedKind
            return PairPlan.Member(kind: (installed?.contains(recommended) ?? true) ? recommended
                                       : preferredKind(allowing: role.allows) ?? recommended, duty: role.id)
        }
        if members.count < 2 {
            members.append(PairPlan.Member(kind: installed?.contains(.codex) == false ? (preferredKind(allowing: { _ in true }) ?? .codex) : .codex))
        }
        plan.members = members
    }

    /// 人数を変える。増やした人は担当なしの Claude（見つからなければ Codex）、減らすときは後ろから外す
    private func resize(_ count: Int) {
        let count = min(max(count, 2), RolePresets.maxMembers)
        while plan.members.count < count { plan.members.append(PairPlan.Member(kind: preferredKind(allowing: { _ in true }) ?? .claude)) }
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
                    Button("つなぎ直す", action: reconnect)
                case .connected:
                    if member.status == .running {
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

struct MemberAccessMenu: View {
    let member: MemberState
    let name: String
    let choose: (TargetKey, MemberAccess?) -> Void
    @State private var confirming: TargetKey?
    @State private var showing = false

    private var defaultMode: MemberAccess? {
        if member.defaultAccess == .delegated && !member.supportsDelegation { return .ask }
        return member.defaultAccess?.mode
    }

    private var disabled: Bool {
        member.connection != .connected || member.status != .idle || !member.pending.isEmpty
    }

    private func detail(_ access: MemberAccess) -> String {
        switch access {
        case .ask:
            return "AI から届く実行の確認に自分で回答します。"
        case .delegated:
            guard member.supportsDelegation else { return "この接続では対応を確認できません。" }
            return "\(member.target.agent == .claude ? "Claude" : "Codex") が対応する操作の承認を判断し、必要な場合は人に確認します。"
        case .full:
            return "作業場所の外のファイルやネットワークにもアクセスできます。本人確認が必要です。"
        }
    }

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: member.access.map(icon) ?? "person.2")
                .foregroundStyle(member.access == .full ? Color.orange : DashboardTheme.sky)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(disabled ? "待機中に変更できます" : "\(name) の承認（\(member.access?.rawValue ?? "組の設定")）")
        .accessibilityLabel("\(name) の承認（\(member.access?.rawValue ?? "組の設定")）")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(name) の承認").font(.headline)
                if let mode = defaultMode {
                    Text(mode == member.defaultAccess?.mode ? "組の既定は「\(mode.rawValue)」です。"
                         : "組の既定は「代わりに承認」ですが、この担当は非対応のため「承認を求める」に戻ります。")
                        .font(.caption)
                }
                Text("変更時はこの担当だけつなぎ直します。個別の指定は次の再接続で解除されます。")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                ForEach(MemberAccess.allCases, id: \.self) { access in
                    Button {
                        showing = false
                        if access == .full { confirming = member.target }
                        else { choose(member.target, access) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: icon(access)).frame(width: 18)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(access.rawValue).fontWeight(.medium)
                                Text(detail(access)).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if member.access == access { Image(systemName: "checkmark") }
                        }
                        .foregroundStyle(access == .full ? Color.orange : Color.primary)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled || member.access == access || (access == .delegated && !member.supportsDelegation))
                }
                Divider()
                Button(member.access == defaultMode ? "組の設定を使用中" : "組の設定に戻す") {
                    showing = false
                    choose(member.target, nil)
                }
                .disabled(disabled || member.access == defaultMode)
            }
            .padding(16)
            .frame(width: 350)
        }
        .onChange(of: member.target) { _, _ in showing = false; confirming = nil }
        .alert("フルアクセスを許可しますか？", isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), presenting: confirming) { target in
            Button("本人確認に進む") { choose(target, .full) }
            Button("キャンセル", role: .cancel) {}
        } message: { target in
            Text("\(target.agent.rawValue)（\(target.role ?? "")）が作業場所の外のファイルを変更し、ネットワークを利用できるようになります。外部への送信や削除も確認なしで実行される場合があります。この接続だけに適用し、つなぎ直すと解除します。")
        }
    }

    private func icon(_ access: MemberAccess) -> String {
        switch access {
        case .ask: "hand.raised"
        case .delegated: "checkmark.shield"
        case .full: "exclamationmark.shield.fill"
        }
    }
}

/// 人のモデルを選ぶボタン（#135）。押すと選べるモデルが出て、選ぶとその人だけ会話の続きからつなぎ直す。
/// 作業中・答え待ち・起動中は押せない（閉じている・切れているときは選んだものを覚えて、次に開いたときから使う）
struct MemberModelMenu: View {
    let member: MemberState
    /// 画面に出す人の名前
    let name: String
    let choose: (String?) -> Void

    private var busy: Bool {
        // 作業中・答え待ちは、つながっているときだけ見る（切れたあとも status が残るため。閉じている・切れているときは保存だけできる）
        member.connection == .connecting || !member.pending.isEmpty
            || (member.connection == .connected && (member.status == .running || member.status == .waiting))
    }

    var body: some View {
        Menu {
            Button { choose(nil) } label: {
                if member.model == nil { Label("決まりのまま", systemImage: "checkmark") } else { Text("決まりのまま") }
            }
            ForEach(member.models, id: \.self) { model in
                Button { choose(model) } label: {
                    if member.model == model { Label(model, systemImage: "checkmark") } else { Text(model) }
                }
            }
        } label: {
            Text(member.model ?? "モデル")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(busy)
        .foregroundStyle(DashboardTheme.sky)
        .help(busy ? "作業中・答え待ちのあいだは、モデルを変えられません" : "モデルを選ぶ（この人だけ、会話の続きからつなぎ直します）")
        .accessibilityLabel("\(name) のモデル（今: \(member.model ?? "決まりのまま")）")
    }
}

/// 人の会話をやり直すボタン。押すと確かめてから、その人の会話の ID と会話欄・履歴を消し、新しい会話で始める。
/// 作業中・答え待ち・起動中は押せない（モデルを選ぶボタンと同じ）。AI 側の会話の記録は消さない
struct MemberResetButton: View {
    let member: MemberState
    /// 画面に出す人の名前
    let name: String
    let reset: () -> Void
    @State private var confirming = false

    private var busy: Bool {
        member.connection == .connecting || !member.pending.isEmpty
            || (member.connection == .connected && (member.status == .running || member.status == .waiting))
    }

    var body: some View {
        Button("やり直す…") { confirming = true }
            .buttonStyle(.borderless)
            .disabled(busy)
            .foregroundStyle(DashboardTheme.sky)
            .help(busy ? "作業中・答え待ちのあいだは、会話をやり直せません" : "履歴を消して、この人だけ新しい会話で始めます")
            .accessibilityLabel("\(name) の会話をやり直す")
            .onChange(of: member.target) { _, _ in confirming = false }
            .alert("\(name) の会話をやり直しますか？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("履歴を消してやり直す", role: .destructive, action: reset)
            } message: {
                Text("この人の会話欄と履歴を消して、新しい会話で始めます。AI はこれまでのやりとりを覚えていない状態になり、アプリからは元の会話に戻れません。Claude・Codex 側の会話の記録ファイルは消しません。")
            }
    }
}

/// ワークスペース全体の進み具合のバー（#133）。AI が書いた「済んだ数/全体」の合計を出す。
/// 数が増えると、のびる動きで見せる（自分の判断で前に進んだのが見えるように）
struct WorkspaceProgressBar: View {
    let done: Int
    let total: Int
    /// 一覧の行の中（細く、数だけ）か、見出し（「ゴールまで」を添える）か
    let compact: Bool

    private var fraction: CGFloat { total > 0 ? CGFloat(done) / CGFloat(total) : 0 }

    var body: some View {
        HStack(spacing: 6) {
            if !compact {
                Text(done == total ? "ゴール！" : "ゴールまで").font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(DashboardTheme.line.opacity(0.6))
                    Capsule()
                        .fill(LinearGradient(colors: [DashboardTheme.blue, done == total ? DashboardTheme.mint : DashboardTheme.sky],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(compact ? 3 : 4, geometry.size.width * fraction))
                }
                .animation(.spring(response: 0.5, dampingFraction: 0.7), value: done)
            }
            .frame(height: compact ? 4 : 6)
            Text("\(done)/\(total)").font(.caption2.monospacedDigit()).foregroundStyle(DashboardTheme.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("ワークスペースの進み具合、\(total)件中\(done)件完了")
    }
}
