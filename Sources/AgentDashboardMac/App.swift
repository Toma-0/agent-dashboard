import SwiftUI
import DashboardCore
import UniformTypeIdentifiers
import ImageIO

private let accent = DashboardTheme.blue

@main
struct AgentDashboardMacApp: App {
    @NSApplicationDelegateAdaptor(DashboardQuitDelegate.self) private var quitDelegate

    private static let instance: SingleInstance = {
        do {
            switch try SingleInstance.acquire() {
            case .acquired(let instance):
                return instance
            case .heldByOther(let pid):
                if let pid, pid > 0, let owner = NSRunningApplication(processIdentifier: pid),
                   owner.executableURL?.lastPathComponent == Bundle.main.executableURL?.lastPathComponent {
                    NSApplication.shared.yieldActivation(to: owner)
                    owner.unhide()
                    owner.activate(options: [.activateAllWindows])
                    if let url = owner.bundleURL, url.pathExtension == "app" {
                        let configuration = NSWorkspace.OpenConfiguration()
                        configuration.createsNewApplicationInstance = false
                        configuration.activates = true
                        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                            exit(EXIT_SUCCESS)
                        }
                        RunLoop.main.run(until: Date().addingTimeInterval(2))
                    }
                }
                exit(EXIT_SUCCESS)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Agent Dashboard を起動できませんでした"
            alert.informativeText = "使用権を取得できませんでした。\n\(error)"
            alert.runModal()
            exit(EXIT_FAILURE)
        }
    }()

    init() {
        _ = Self.instance
        Self.carryOverDefaults()
    }

    /// 前の bundle id（cmux の名前が入っていた）。設定はこの名前の置き場にある
    private static let previousBundleID = "local.cmux.agent-dashboard-mac"

    /// bundle id を変えたので、前の置き場の設定（準備の済み・左右の入れ替え）を、1回だけ今の置き場に写す。
    /// 今の置き場にもう値があるものは上書きしない。写したかどうかに関わらず、2回目からは何もしない
    private static func carryOverDefaults() {
        let defaults = UserDefaults.standard
        let done = "carriedOverFromPreviousBundleID"
        guard Bundle.main.bundleIdentifier != previousBundleID, !defaults.bool(forKey: done),
              let previous = UserDefaults(suiteName: previousBundleID) else { return }
        for key in ["onboardingCompleted", "conversationCodexOnLeft"] where defaults.object(forKey: key) == nil {
            if let value = previous.object(forKey: key) { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: done)
    }

    var body: some Scene {
        Window("Agent Dashboard", id: "dashboard") {
            DashboardView()
                .preferredColorScheme(.dark)
                .frame(minWidth: 870, minHeight: 470)
        }
        .defaultSize(width: 1100, height: 760)
        // ワークスペースで変えたファイルの一覧と差分（ChangesWindow.swift）。ワークスペースごとに1つ
        WindowGroup("変更", id: "changes", for: ChangesTarget.self) { $target in
            if let target {
                ChangesView(target: target)
                    .preferredColorScheme(.dark)
            }
        }
        .defaultSize(width: 1100, height: 720)
    }
}

struct DashboardView: View {
    /// 直接の組（186番 追記3）
    @StateObject private var direct = DirectModel()
    @State private var devicePair: PairState?
    @State private var watchPair: PairState?
    private enum DirectSheet: Identifiable {
        case create
        case rename(PairState)
        var id: String {
            switch self {
            case .create: "create"
            case .rename(let pair): "rename:" + pair.id
            }
        }
    }
    private enum WorkspaceToClose {
        case direct(PairState)

        var title: String {
            switch self {
            case .direct(let pair): return pair.name
            }
        }

        var consequence: String {
            switch self {
            case .direct: "このワークスペースの Claude と Codex の接続を終了します。ワークスペースは一覧に残り、後から開き直せます。"
            }
        }
    }

    @State private var workspaceToClose: WorkspaceToClose?
    @State private var closingWorkspace = false
    @State private var closeError: String?
    private struct DirectSendReview: Identifiable {
        let id = UUID()
        let name: String
        let target: TargetKey
        /// 宛先の人の名前（同じ種類が2人なら「Claude（a）」。#27）
        let recipient: String
        let text: String
    }
    @State private var feedbackKind: Feedback.Kind = .problem
    @State private var showingFeedback = false
    /// 残りの作業の一覧（#22）
    @State private var showingIssues = false
    @Environment(\.openWindow) private var openWindow
    /// ワークスペースをまたぐ作業表（#66）
    @State private var showingWorkBoard = false
    /// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）
    @State private var showingInbox = false
    @State private var editorPairID: String?
    @State private var editorDirty = false
    @State private var openedFiles: [String: [String]] = [:]
    /// 起動までの準備（初回のセットアップ画面）。必須のものがそろうまでは、起動のたびに出す
    @State private var showingOnboarding = false
    @AppStorage("onboardingCompleted") private var onboardingCompleted = false
    @State private var directReview: DirectSendReview?
    @State private var directSheet: DirectSheet?
    @State private var openedImage: ConversationImageSelection?
    /// 成果物の一覧から開いた HTML のモック（役の作り替えの段階4の2）
    @State private var openedFile: DeliverableFileSelection?
    @State private var focusRequest = 0
    @State private var openDirectQuestion: RequestKey?
    @State private var dismissedDirectQuestions: Set<RequestKey> = []
    private var activeDirectQuestion: PendingRequest? { direct.pending.first { $0.key == openDirectQuestion } }

    /// 前の「左右の入れ替え」の値。並びを覚えていないワークスペースの、はじめの並びにだけ使う（#117）
    @AppStorage("conversationCodexOnLeft") private var codexOnLeft = false
    /// ワークスペースごとに覚えた会話のペインの並び（ワークスペースの ID → 役の順。#117）
    @AppStorage("conversationPaneOrders") private var paneOrdersData = Data()

    /// 会話のペインの役の順（覚えた並び。無ければ種類の並び → 役の順）
    private func paneOrder(_ pair: PairState) -> [String] {
        PaneOrder.arrange(members: pair.members.compactMap { member in member.target.role.map { (role: $0, kind: member.target.agent) } },
                          saved: PaneOrder.decode(paneOrdersData)[pair.id], codexFirst: codexOnLeft)
    }

    /// 会話のペインを、覚えた並びの順にする。役の無い人は後ろ
    private func orderedMembers(_ pair: PairState) -> [MemberState] {
        let order = paneOrder(pair)
        return pair.members.enumerated().sorted { lhs, rhs in
            let left = lhs.element.target.role.flatMap { order.firstIndex(of: $0) } ?? order.count + lhs.offset
            let right = rhs.element.target.role.flatMap { order.firstIndex(of: $0) } ?? order.count + rhs.offset
            return left < right
        }.map(\.element)
    }

    /// 役のペインを offset だけ動かし、そのワークスペースの並びとして覚える
    private func movePane(_ pair: PairState, role: String, by offset: Int) {
        var orders = PaneOrder.decode(paneOrdersData)
        orders[pair.id] = PaneOrder.moved(paneOrder(pair), role: role, by: offset)
        paneOrdersData = PaneOrder.encode(orders)
    }

    @State private var successGlow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    private var dashboardContent: some View {
        if let pair = direct.selectedPair, pair.id == editorPairID, pair.useEditor, let folder = pair.folder {
            ChangesView(target: ChangesTarget(pairID: pair.id, name: pair.name, folder: folder, baseCommit: pair.baseCommit),
                        recentFiles: pair.recentFiles, openedFiles: Binding(get: { openedFiles[pair.id] ?? [] },
                                                                    set: { openedFiles[pair.id] = $0 }),
                        embeddedDirty: $editorDirty, onBack: { editorPairID = nil; editorDirty = false })
                .id(pair.id)
        } else {
            conversationContent
        }
    }

    private var conversationContent: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 12) {
                pairList.frame(height: min(28 + CGFloat(max(3, direct.pairs.count)) * 23,
                                           geometry.size.height * 0.34))
                if let directPair = direct.selectedPair {
                    directPairView(directPair)
                        .id(directPair.id)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 14) {
                if let closeError {
                    Text(closeError).foregroundStyle(DashboardTheme.warning)
                }
                Spacer()
                Button {
                    showingOnboarding = true
                } label: {
                    Text("準備")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minWidth: 62, minHeight: 36)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("起動までの準備（要るものがそろっているか）を確かめる")
                Button {
                    showingIssues = true
                } label: {
                    Text("残りの作業")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minWidth: 62, minHeight: 36)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("選んでいるワークスペースのフォルダの GitHub リポジトリ（git の origin）の、開いている issue を親 → 子の形で見る")
                Button {
                    guard let pair = direct.selectedPair, let folder = pair.folder else { return }
                    if pair.useEditor {
                        editorPairID = pair.id
                    } else {
                        openWindow(id: "changes", value: ChangesTarget(pairID: pair.id, name: pair.name, folder: folder,
                                                                       baseCommit: pair.baseCommit))
                    }
                } label: {
                    Text(direct.selectedPair?.useEditor == true ? "コードエディタ" : "変更")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minWidth: 62, minHeight: 36)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .disabled(direct.selectedPair?.folder == nil)
                .help(direct.selectedPair?.useEditor == true ? "コードと変更履歴を開く" : "変更を別のウィンドウで見る")
                Button {
                    showingInbox = true
                } label: {
                    let count = direct.pairs.reduce(0) { sum, pair in sum + pair.members.reduce(0) { $0 + $1.pending.count } }
                    Text(count == 0 ? "判断待ち" : "判断待ち \(count) 件")
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .frame(minWidth: 62, minHeight: 36)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("持ち主が決める許可・質問を、ワークスペースをまたいで見る（読むだけの許可はアプリが済ませます）")
                Button {
                    showingWorkBoard = true
                } label: {
                    Text("作業表")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minWidth: 62, minHeight: 36)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("ワークスペースをまたいで分け合う作業を見る・置く")
                ForEach(Feedback.Kind.allCases, id: \.self) { kind in
                    Button {
                        feedbackKind = kind
                        showingFeedback = true
                    } label: {
                        Text(kind == .problem ? "問題報告" : "要望")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(minWidth: 62, minHeight: 36)
                    }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                }
            }
            .font(.caption)
            .padding(.horizontal, 20)
            .padding(.bottom, 7)
        }
        .background {
            LinearGradient(colors: [DashboardTheme.terminalHeader, DashboardTheme.canvas],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
                .ignoresSafeArea()
        }
    }

    var body: some View {
        dashboardContent
        .disabled(activeDirectQuestion != nil)
        .accessibilityHidden(activeDirectQuestion != nil)
        .overlay {
            if let request = activeDirectQuestion, let pair = direct.selectedPair {
                ZStack {
                    DashboardTheme.canvas.opacity(0.68).ignoresSafeArea()
                    questionFrame(pair.name, recipient: pair.displayName(request.key.target)) {
                        DirectRequestView(request: request, answer: direct.answer, decide: direct.decide,
                                          allowInWorkspace: direct.allowInWorkspace) {
                            dismissedDirectQuestions.insert(request.key)
                            openDirectQuestion = nil
                            focusComposer()
                        }
                    }
                    .id(request.key).padding(16)
                }
            }
        }
        .overlay {
            if direct.sending {
                SendingOverlay()
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            // 許可・拒否を押した瞬間に弾ける（#131）。押した確認の画面は閉じるので、画面全体の上に出す
            if let burst = direct.decisionBurst {
                // 文と数は出さず、紙飛行機が飛んでいく（ユーザーさん 2026-12-10）
                DecisionBurstOverlay()
                    .id(burst.id)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            // 判断したワークスペースの進み具合が進んだとき（#131）。名前はユーザーさんが付けたワークスペースの名前
            if let burst = direct.progressBurst {
                DecisionBurstOverlay(title: burst.reachedGoal ? "ゴール！" : "あなたの判断で進んだよ！",
                                     subtitle: burst.pairName, big: burst.reachedGoal)
                    .id(burst.id)
                    .allowsHitTesting(false)
            }
        }
        .tint(accent)
        .environmentObject(direct)
        .onChange(of: direct.selectedPairID) { _, _ in
            openedImage = nil
            openedFile = nil
            editorPairID = nil
            editorDirty = false
        }
        .onChange(of: direct.pending.map(\.key)) { _, keys in
            dismissedDirectQuestions.formIntersection(keys)
            if let openDirectQuestion, !keys.contains(openDirectQuestion) { self.openDirectQuestion = nil }
            showNextQuestion()
        }
        .background(DraftCloseGuard(hasDraft: hasDraft))
        .sheet(item: $directSheet) { sheet in
            switch sheet {
            case .create:
                PairNameSheet { name, folder, plan, worktree in
                    guard let folder else { throw PairHubError.failed("フォルダを選んでください") }
                    try await direct.create(name: name, folder: folder, plan: plan, worktree: worktree)
                    selectDirect(direct.selectedPairID)
                }
            case .rename(let pair):
                PairNameSheet(pair: pair) { name, _, _, _ in try await direct.rename(pair.id, name: name) }
            }
        }
        .sheet(item: $devicePair) { VirtualDeviceSheet(pair: $0) }
        .sheet(item: $watchPair) { PullWatchSheet(pair: $0, direct: direct, watches: direct.watches) }
        .task { await direct.watches.poll(direct) }
        .task { await direct.poll() }
        .task {
            // 送信中・書きかけのあいだに来た質問を、あとから開く（cmux の組の見回りが 2 秒ごとに呼んでいたのと同じ間隔）
            while !Task.isCancelled {
                showNextQuestion()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: direct.sentLetters) {
            guard direct.sentLetters > 0 else { return }
            successGlow = true
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { successGlow = false }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: successGlow)
        .alert("「\(workspaceToClose?.title ?? "")」を閉じますか？",
               isPresented: Binding(get: { workspaceToClose != nil },
                                    set: { if !$0 { workspaceToClose = nil } }),
               presenting: workspaceToClose) { target in
            Button("取消", role: .cancel) {}
            Button("閉じる", role: .destructive) { Task { await closeWorkspace(target) } }
        } message: { target in
            Text(target.consequence)
        }
        .sheet(isPresented: $showingFeedback) {
            FeedbackForm(kind: feedbackKind)
        }
        .sheet(isPresented: $showingIssues) {
            IssueBoardSheet(workspaceName: direct.selectedPair?.name, folder: direct.selectedPair?.folder)
        }
        .sheet(isPresented: $showingWorkBoard) {
            WorkBoardSheet()
        }
        .sheet(isPresented: $showingInbox, onDismiss: { showNextQuestion() }) {
            HumanInboxSheet(direct: direct) { pair, request in
                selectDirect(pair.id)
                dismissedDirectQuestions.remove(request.key)
                openDirectQuestion = request.key
            }
        }
        .sheet(isPresented: $showingOnboarding) {
            OnboardingSheet { onboardingCompleted = true }
        }
        .onAppear {
            if !onboardingCompleted { showingOnboarding = true }
        }
        .task {
            // 済んだあとでも、台本が置き場所（~/.claude/agent-dashboard/scripts）に無い・古いときは準備の画面を出す
            // （置き場所を ~/.claude/cmux/scripts から変えたため。ファイルを読むので画面の外で確かめる）
            guard onboardingCompleted else { return }
            let check = await Task.detached(priority: .utility) {
                Onboarding.scriptsCheck(source: Onboarding.bundledScripts, destination: Onboarding.scriptsDestination)
            }.value
            if check.state != .ok && check.state != .unknown { showingOnboarding = true }
        }
        .sheet(item: $directReview, onDismiss: focusComposer) { review in
            confirmationPanel(title: "この文章を送信しますか？", destination: "\(review.name) / \(review.recipient)",
                              text: review.text, cancel: { directReview = nil }) {
                guard directReview?.id == review.id else { return }
                directReview = nil
                Task { await direct.send(review.text, to: review.target) }
            }
        }
    }

    /// 下書きが残っているか（閉じるときの確認）
    private var hasDraft: Bool { direct.hasDraft || editorDirty }

    /// 直接の組を選ぶ
    private func selectDirect(_ id: String?) {
        guard let id else { return }
        direct.select(id)
    }

    private var pairList: some View {
        VStack(spacing: 0) {
            pairRow {
                Text("ワークスペース")
                Button { directSheet = .create } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain)
                    .help("ワークスペースを作成する")
                    .accessibilityLabel("ワークスペースを作成する")
                Spacer()
            } claude: {
                Text("Claude")
            } codex: {
                Text("Codex")
            } count: {
                Text("要対応")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(DashboardTheme.muted)
            .background(DashboardTheme.surface)
            if let error = direct.sourceErrors[.direct] {
                Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(direct.pairs) { pair in
                        Button { selectDirect(pair.id) } label: {
                            pairRow {
                                Text(pair.name).lineLimit(1)
                                // AI が書いた進み具合の合計（#133）。行の高さ（23）に収まるよう、名前の横に細く出す。だれも書いていなければ出さない
                                if let progress = pair.progress {
                                    WorkspaceProgressBar(done: progress.done, total: progress.total, compact: true)
                                        .frame(width: 90)
                                }
                            } claude: {
                                directStatus(pair, .claude)
                            } codex: {
                                directStatus(pair, .codex)
                            } count: {
                                let count = pair.members.reduce(0) { $0 + $1.pending.count }
                                Text(count == 0 ? "—" : "\(count) 件")
                                    .monospacedDigit()
                                    .foregroundStyle(count == 0 ? DashboardTheme.muted : DashboardTheme.pink)
                            }
                            .background(pair.id == direct.selectedPairID ? DashboardTheme.blueTint : DashboardTheme.paper)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pair.id == direct.selectedPairID ? .isSelected : [])
                        .disabled(direct.sending || direct.composing)
                        // 一覧の右クリックからも名前を変えられるようにする（#120。見出しの「ワークスペース設定」だけだと見つけにくい）
                        .contextMenu {
                            if pair.capabilities.contains(.manage) {
                                Button("名前を変更") { manage(.rename, pair) }
                            }
                        }
                    }
                }
            }
        }
        .dashboardSurface()
    }

    @ViewBuilder private func directStatus(_ pair: PairState, _ kind: AgentKind) -> some View {
        let members = pair.members.filter { $0.target.agent == kind }
        if members.count > 1 {
            // 同じ種類が2人（#27）: 猫を重ねて人数を出す
            HStack(spacing: -14) {
                ForEach(members, id: \.target) { member in PaneCat(kind: kind, status: member.status) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(kindName(kind)) \(members.count)人")
        } else if let member = members.first {
            HStack(spacing: 4) {
                PaneCat(kind: kind, status: member.status)
                switch member.connection {
                case .connected: AgentStatusLabel(kind: kind, state: member.status)
                case .connecting: Text("起動中").font(.system(size: 11)).foregroundStyle(DashboardTheme.muted)
                case .disconnected, .failed: Text("切断").font(.system(size: 11)).foregroundStyle(DashboardTheme.muted)
                }
            }
        } else {
            Text("—").foregroundStyle(DashboardTheme.muted)
        }
    }

    // MARK: - 直接の組

    private func directPairView(_ pair: PairState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("画面の末尾 · \(pair.name)").font(.headline)
                if let folder = pair.folder {
                    Text(verbatim: folder).font(.caption).foregroundStyle(DashboardTheme.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
                if let progress = pair.progress {
                    WorkspaceProgressBar(done: progress.done, total: progress.total, compact: false)
                        .frame(maxWidth: 220)
                }
                Spacer()
                if pair.capabilities.contains(.manage) {
                    if pair.preset == "fix" {
                        Button("PR 監視") { watchPair = pair }
                    }
                    Button("仮想端末") { devicePair = pair }
                    // オフ / オート（#130） / ターボ。ターボはオートの範囲を含む。どちらも保存しない
                    Picker("許可", selection: Binding(
                        get: { pair.turboMode ? 2 : pair.autoMode ? 1 : 0 },
                        set: { mode in
                            switch mode {
                            case 2: direct.setTurboMode(pair.id, on: true)
                            case 1: if pair.turboMode { direct.setTurboMode(pair.id, on: false) } else { direct.setAutoMode(pair.id, on: true) }
                            default: direct.setAutoMode(pair.id, on: false)
                            }
                        })) {
                        Text("オフ").tag(0)
                        Text("オート").tag(1)
                        Text("ターボ").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .help("オート: 「今回だけ許可」できる確認のうち、注意の印が付くものと作業フォルダの外のもの以外をアプリが許可します。ターボ: オートに足して、作業フォルダの中で消す・移す、git の手元の書き換え（push は除く）、中の隠しファイル（.git・.env・AI の設定は除く）、/tmp の読み書き、外を読むだけ（鍵の置き場は除く）もアプリが許可します。アプリを開き直すとオフに戻ります")
                }
                if !pair.workspaceRules.isEmpty {
                    // 「このワークスペースでは許可」で覚えた種類（#130）。選ぶと外す
                    Menu("許可した種類 \(pair.workspaceRules.count)") {
                        ForEach(pair.workspaceRules, id: \.self) { rule in
                            Button {
                                direct.removeWorkspaceRule(pair.id, rule: rule)
                            } label: {
                                Text(verbatim: rule + " を外す")
                            }
                        }
                    }
                    .fixedSize()
                    .help("このワークスペースで「このワークスペースでは許可」した種類。選ぶと外します（アプリを開き直すと忘れます）")
                }
                DeliverablesButton(pair: pair, messages: direct.messages,
                                   open: { image in openedImage = ConversationImageSelection(image: image, pairID: pair.id) },
                                   openFile: { file in openedFile = DeliverableFileSelection(file: file, folder: pair.folder) })
                PairManagementMenu(pair: pair) { action in manage(action, pair) }
                    .fixedSize()
                if pair.capabilities.contains(.manage),
                   pair.members.contains(where: { $0.connection == .connected || $0.connection == .connecting }) {
                    closeButton(.direct(pair))
                }
            }
            GeometryReader { geometry in
                PaneColumns(count: pair.members.count, size: geometry.size) { width in
                    // ワークスペースごとに覚えた並び（#117）。覚えていなければ種類の並び → 役の順（#27）
                    let order = paneOrder(pair)
                    ForEach(orderedMembers(pair), id: \.target) { member in
                        let role = member.target.role ?? ""
                        let name = pair.displayName(member.target)
                        let position = order.firstIndex(of: role)
                        DirectPanePreview(member: member, hub: direct.hub, selected: direct.selectedRole == role,
                                          draft: direct.draft, title: name, select: {
                            guard !direct.composing, !direct.sending, !role.isEmpty else { return }
                            direct.selectedRole = role
                            focusRequest += 1
                        }) {
                            HStack(spacing: 6) {
                                switch member.connection {
                                case .failed, .disconnected:
                                    Button("つなぎ直す", action: direct.reconnect)
                                case .connected where member.status == .running:
                                    Button("停止") { direct.interrupt(role) }
                                        .accessibilityLabel("\(name) の作業を止める")
                                default: EmptyView()
                                }
                                if let image = direct.messages.last(where: {
                                    $0.involves(member.target) && !$0.images.isEmpty
                                })?.images.last {
                                    Button { openedImage = ConversationImageSelection(image: image, pairID: pair.id) } label: {
                                        Image(systemName: "photo")
                                    }
                                    .accessibilityLabel("\(name) の最新の画像を拡大・送信")
                                }
                                MemberModelMenu(member: member, name: name) { direct.setModel(role, model: $0) }
                                MemberHistoryButton(kind: member.target.agent, messages: direct.messages, target: member.target,
                                                    title: name, sameKind: pair.hasRepeatedDirectKind)
                                // AI が見せた予定の命令を、まとめて承認する（#132）
                                PlanButton(member: member, title: name, approve: direct.approvePlan)
                                if order.count > 1, let position {
                                    Button { movePane(pair, role: role, by: -1) } label: { Image(systemName: "chevron.left") }
                                        .disabled(position == 0)
                                        .accessibilityLabel("\(name) のペインを左へ動かす")
                                        .help("このペインを左へ動かす（ワークスペースごとに覚えます）")
                                    Button { movePane(pair, role: role, by: 1) } label: { Image(systemName: "chevron.right") }
                                        .disabled(position == order.count - 1)
                                        .accessibilityLabel("\(name) のペインを右へ動かす")
                                        .help("このペインを右へ動かす（ワークスペースごとに覚えます）")
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                        .frame(width: width, height: geometry.size.height)
                    }
                }
            }
            .frame(minHeight: 112, maxHeight: .infinity)
            .sheet(item: $openedImage) { selection in
                ConversationImageSheet(selection: selection, model: direct)
            }
            .sheet(item: $openedFile) { selection in
                DeliverableHTMLSheet(selection: selection)
            }
            if !direct.pending.isEmpty && !direct.composing {
                pendingBar(pair.name) {
                    ForEach(pair.members, id: \.target) { member in
                        if let request = direct.pending.first(where: { $0.key.target == member.target }) {
                            requestButton(pair.displayName(member.target)) { openDirectQuestion = request.key }
                        }
                    }
                }
            } else {
                composer
            }
        }
    }

    private func closeButton(_ target: WorkspaceToClose) -> some View {
        Button {
            closeError = nil
            workspaceToClose = target
        } label: {
            Image(systemName: "xmark").frame(width: 20, height: 20)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("「\(target.title)」を閉じる")
        .help("ワークスペースを閉じる")
        .disabled(closingWorkspace || direct.sending || direct.composing)
    }

    @MainActor private func closeWorkspace(_ target: WorkspaceToClose) async {
        guard !closingWorkspace else { return }
        closingWorkspace = true
        defer { closingWorkspace = false }
        do {
            switch target {
            case .direct(let pair):
                try await direct.close(pair.id)
            }
        } catch {
            let reason = (error as? PairHubError)?.description
            closeError = "「\(target.title)」を閉じられませんでした。" + (reason ?? "")
        }
    }

    private func manage(_ action: PairManagementAction, _ pair: PairState) {
        switch action {
        case .rename: directSheet = .rename(pair)
        case .open: direct.run { try await direct.open(pair.id) }
        case .remove: direct.run { try await direct.remove(pair.id) }
        }
    }

    private func pairRow<Name: View, Claude: View, Codex: View, Count: View>(
        @ViewBuilder name: () -> Name, @ViewBuilder claude: () -> Claude,
        @ViewBuilder codex: () -> Codex, @ViewBuilder count: () -> Count
    ) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8, content: name).frame(maxWidth: .infinity, alignment: .leading)
            claude().frame(width: 100, alignment: .leading)
            codex().frame(width: 100, alignment: .leading)
            count().frame(width: 66, alignment: .trailing)
        }
        .padding(.horizontal, 12).frame(height: 23)
        .overlay(alignment: .bottom) { DashboardTheme.line.opacity(0.45).frame(height: 1) }
    }

    private func showNextQuestion() {
        guard workspaceToClose == nil, !closingWorkspace, directReview == nil, !direct.composing, !direct.sending else { return }
        guard editorPairID == nil, !showingInbox, openDirectQuestion == nil else { return }
        if let next = direct.pending.first(where: { request in
            if case .permission = request.kind { return false }
            return !dismissedDirectQuestions.contains(request.key) &&
                direct.pending.first(where: { $0.key.target.agent == request.key.target.agent
                    && $0.key.target.role == request.key.target.role })?.key == request.key
        }) {
            openDirectQuestion = next.key
        }
    }

    private func pendingBar<Buttons: View>(_ name: String, @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack {
            Text("回答待ち · \(name)").font(.headline)
            Spacer()
            buttons()
        }.padding(12).dashboardSurface()
    }

    private func requestButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button("\(name) の質問を開く", action: action).buttonStyle(DashboardButtonStyle(primary: false))
    }

    private func questionFrame<Content: View>(_ name: String, recipient: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("質問への回答", systemImage: "bubble.left").font(.title3.bold())
                .foregroundStyle(DashboardTheme.sky).accessibilityAddTraits(.isHeader)
            Text("返信先 · \(name) / \(recipient)").foregroundStyle(DashboardTheme.muted)
            content()
        }
        .padding(20).frame(width: 550).dashboardSurface().accessibilityElement(children: .contain)
    }

    private var composer: some View {
        let directPair = direct.selectedPair
        let member = direct.member(direct.selectedRole)
        let draft = $direct.draft
        let composing = $direct.composing
        let empty = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canReview = direct.canSend && !direct.composing && !empty
        let enabled = member?.connection == .connected && !direct.sending
        let feedback = direct.feedback
        let failed = direct.failed
        let rows = draft.wrappedValue.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let review = {
            guard direct.canSend, !direct.composing, directReview == nil,
                  !direct.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let selected = direct.selectedPair, let recipient = direct.member(direct.selectedRole) else { return }
            directReview = DirectSendReview(name: selected.name, target: recipient.target,
                                            recipient: selected.displayName(recipient.target), text: direct.draft)
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if let name = directPair?.name,
                   let recipient = member.flatMap({ m in directPair?.displayName(m.target) }) {
                    Label("\(name) / \(recipient)", systemImage: "paperplane")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(accent).lineLimit(1)
                } else {
                    Text("送信先を選んでください").foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: review) {
                    Label("送信を確認", systemImage: "paperplane")
                }
                .buttonStyle(DashboardButtonStyle(primary: true)).disabled(!canReview)
                .overlay { successOutline(showUnlitBorder: false) }
            }
            Composer(text: draft, composing: composing, enabled: enabled,
                     focusRequest: focusRequest, onSubmit: review, onKey: { _ in })
                .frame(height: 16 + 18 * CGFloat(min(4, max(1, rows))))
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { successOutline(showUnlitBorder: true) }
                .overlay(alignment: .topLeading) {
                    if draft.wrappedValue.isEmpty && !composing.wrappedValue {
                        Text(member?.connection != .connected ? "つながっていません" : "送信する文章")
                            .foregroundStyle(.secondary).padding(.leading, 12).padding(.top, 8)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            HStack(spacing: 10) {
                if let feedback {
                    Label(feedback, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(failed ? DashboardTheme.warning : DashboardTheme.muted)
                    Spacer(minLength: 4)
                }
                Text("Enter で確認 · Shift+Enter で改行")
                    .foregroundStyle(.secondary)
            }.font(.caption)
        }.padding(7).dashboardSurface()
    }

    private func successOutline(showUnlitBorder: Bool) -> some View {
        let lit = successGlow && !direct.failed
        return RoundedRectangle(cornerRadius: 8)
            .strokeBorder(lit ? DashboardTheme.sky : showUnlitBorder ? DashboardTheme.line : .clear,
                          lineWidth: lit ? 2 : 1)
            .shadow(color: lit && !reduceMotion ? DashboardTheme.sky.opacity(0.72) : .clear, radius: 5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func confirmationPanel(title: String, destination: String, text: String?, caution: String? = nil,
                                   force: Bool = false, cancel: @escaping () -> Void,
                                   confirm: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 19, weight: .semibold)).foregroundStyle(DashboardTheme.ink)
                .accessibilityAddTraits(.isHeader)
            Text(destination).font(.subheadline).foregroundStyle(.secondary)
            if force {
                Label(text == nil ? "開いている確認の画面にキーを送ります。"
                      : "この文章は、開いている確認の画面への答えとして送られます。",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DashboardTheme.warning)
            }
            if let caution {
                Label(caution, systemImage: "exclamationmark.triangle").foregroundStyle(DashboardTheme.warning)
            }
            if let text {
                ScrollView {
                    Text(verbatim: text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 12)
                        .padding(.trailing, 12)
                        .padding(.vertical, 10)
                        .foregroundStyle(DashboardTheme.ink)
                }
                .frame(height: 120)
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DashboardTheme.line))
            }

            HStack {
                Spacer()
                Button("取消 (Esc)", action: cancel)
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .keyboardShortcut(.cancelAction)
                Button(force && text != nil ? "回答として送信 (Enter)" : "送信 (Enter)", action: confirm)
                .buttonStyle(DashboardButtonStyle(primary: true))
            }
        }
        .padding(20)
        .frame(width: 490)
        .background(DashboardTheme.paper)
        .background {
            ConfirmationKeys(confirm: confirm, cancel: cancel)
        }
    }

    private func focusComposer() {
        if direct.canSend && direct.pending.isEmpty { focusRequest += 1 }
    }
}

private struct FeedbackForm: View {
    let kind: Feedback.Kind
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var answers: [String: String] = [:]
    @State private var images: [URL] = []
    /// 画像の縮小した見本。ファイルを読むのは画面の外（AGENTS.md 5）で、一度だけ
    @State private var thumbnails: [URL: NSImage] = [:]
    /// クリップボードから貼った画像の置き場（場所だけ先に決め、作るのは画面の外。閉じるときに消す）
    @State private var pasteFolder = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("agent-dashboard-feedback-paste-\(UUID().uuidString)")
    @State private var dropTargeted = false
    /// 読み込み中の画像（落とした画像・貼った画像）の数。終わるまで送らない（送る画像に入れそこねないように）
    @State private var pendingImports = 0
    /// 閉じたあとに貼り付けの保存が終わったら、その場で消す（一時フォルダを残さない）
    @State private var closed = false
    @State private var submitting = false
    @State private var error: String?
    @State private var submittedURL: URL?

    private var formBody: String { Feedback.formBody(kind, answers: answers) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == .problem ? "問題報告" : "要望").font(.title2.bold())
            Text("公開のリポジトリに載り、誰でも見られます。秘密や個人の情報は書かないでください（画像も）。")
                .foregroundStyle(DashboardTheme.warning)
            Text(verbatim: "GitHub · " + Feedback.repository).font(.caption)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fieldBlock(heading: "件名", required: true, hint: "") {
                        TextField("件名", text: $title).accessibilityLabel("件名")
                    }
                    ForEach(kind.fields) { field in
                        fieldBlock(heading: field.label ?? field.heading, required: field.required, hint: field.hint) {
                            input(for: field)
                        }
                    }
                    imagesBlock
                }
                .padding(.trailing, 8)
            }
            Text("書かなかった欄は「わからない」（または「なし」）になります。本文の末尾に macOS のバージョンが入ります。").font(.caption)
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            HStack {
                if submitting { ProgressView().controlSize(.small).accessibilityLabel("送信中") }
                Spacer()
                Button(submittedURL == nil ? "取消" : "閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let submittedURL {
                    Link("作成した Issue を開く", destination: submittedURL)
                } else {
                    Button("GitHub に送信", action: submit)
                        .buttonStyle(DashboardButtonStyle(primary: true))
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || formBody.isEmpty || pendingImports > 0)
                }
            }
        }
        .padding(20).frame(width: 560, height: 680)
        .disabled(submitting).interactiveDismissDisabled(submitting)
        .onDisappear {
            closed = true
            let folder = pasteFolder
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        }
    }

    private func fieldBlock<Content: View>(heading: String, required: Bool, hint: String,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(heading).font(.headline)
                if required { Text("必須").font(.caption).foregroundStyle(DashboardTheme.warning) }
            }
            if !hint.isEmpty { Text(hint).font(.caption).foregroundStyle(DashboardTheme.muted) }
            content()
        }
    }

    @ViewBuilder
    private func input(for field: Feedback.Field) -> some View {
        let text = Binding(get: { answers[field.id] ?? "" }, set: { answers[field.id] = $0 })
        if !field.choices.isEmpty {
            Picker(field.label ?? field.heading, selection: text) {
                Text("未選択").tag("")
                ForEach(field.choices, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
        } else if field.multiline {
            TextEditor(text: text)
                .accessibilityLabel(field.label ?? field.heading)
                .frame(minHeight: field.required ? 90 : 60)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(DashboardTheme.line).allowsHitTesting(false))
        } else {
            TextField(field.label ?? field.heading, text: text)
        }
    }

    private var imagesBlock: some View {
        fieldBlock(heading: "画像", required: false,
                   hint: "PNG・JPEG・GIF・WebP、\(Feedback.maxImages)枚まで・1枚 10MB まで。ここに落とすか、ボタンで選ぶ・貼る。"
                   + "画像も公開されます。会話・作業の中身・名前などが写っていないか確かめてください") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(images, id: \.self) { url in
                    HStack(spacing: 8) {
                        Group {
                            if let image = thumbnails[url] {
                                Image(nsImage: image).resizable().scaledToFit()
                            } else {
                                RoundedRectangle(cornerRadius: 4).fill(DashboardTheme.line)
                            }
                        }
                        .frame(width: 48, height: 48)
                        Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("外す") {
                            images.removeAll { $0 == url }
                            thumbnails[url] = nil
                        }
                    }
                }
                HStack {
                    Button("画像を選ぶ…", action: chooseImages)
                    Button("クリップボードから貼る", action: pasteImage)
                }
                .disabled(images.count >= Feedback.maxImages)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 5)
                .stroke(dropTargeted ? DashboardTheme.blue : DashboardTheme.line, style: StrokeStyle(lineWidth: 1, dash: [4]))
                .allowsHitTesting(false))
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                for provider in providers {
                    pendingImports += 1
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        Task { @MainActor in
                            if let url { add([url]) }
                            pendingImports -= 1
                        }
                    }
                }
                return true
            }
        }
    }

    private func add(_ urls: [URL]) {
        error = nil
        for url in urls where !images.contains(url) {
            guard images.count < Feedback.maxImages else { error = Feedback.Failure.tooManyImages.description; return }
            guard Feedback.imageExtensions.contains(url.pathExtension.lowercased()) else {
                error = Feedback.Failure.imageUnsupported.description
                continue
            }
            images.append(url)
            loadThumbnail(url)
        }
    }

    private func loadThumbnail(_ url: URL) {
        Task {
            let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                kCGImageSourceCreateThumbnailWithTransform: true,
                                                kCGImageSourceThumbnailMaxPixelSize: 96]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            // 待つあいだに外されていたら入れない
            guard let thumbnail, images.contains(url) else { return }
            thumbnails[url] = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
        }
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP]
        if panel.runModal() == .OK { add(panel.urls) }
    }

    private func pasteImage() {
        let board = NSPasteboard.general
        let paths = ComposerTextView.imagePaths(from: board)
        if !paths.isEmpty {
            add(paths.map { URL(fileURLWithPath: $0) })
            return
        }
        // クリップボードから取り出すのだけ画面の処理で。PNG にする・書くのは画面の外（AGENTS.md 5）
        guard let data = [NSPasteboard.PasteboardType.png, .tiff].lazy.compactMap({ board.data(forType: $0) }).first else {
            error = "クリップボードに画像がありません"
            return
        }
        error = nil
        let folder = pasteFolder
        pendingImports += 1
        Task {
            defer { pendingImports -= 1 }
            let saved = await Task.detached(priority: .userInitiated) { () -> URL? in
                guard let image = NSBitmapImageRep(data: data),
                      let png = image.representation(using: .png, properties: [:]) else { return nil }
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    let url = folder.appendingPathComponent("pasted-\(UUID().uuidString.prefix(8)).png")
                    try png.write(to: url, options: .atomic)
                    return url
                } catch {
                    return nil
                }
            }.value
            if closed {
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
                return
            }
            guard let saved else {
                error = "貼った画像を保存できませんでした"
                return
            }
            add([saved])
        }
    }

    private func submit() {
        guard !submitting, submittedURL == nil, pendingImports == 0 else { return }
        submitting = true
        error = nil
        let kind = kind, title = title, content = formBody, images = images
        Task {
            defer { submitting = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try Feedback.submit(kind, title: title, body: content, images: images)
                }.value
                submittedURL = url
                if NSWorkspace.shared.open(url) { dismiss() }
                else { error = "送信できました。作成した Issue を開いてください。" }
            } catch Feedback.Failure.attachFailed(let url) {
                // Issue はできている。送り直すと二重になるので、開く方だけ出す
                submittedURL = url
                error = Feedback.Failure.attachFailed(issue: url).description
            } catch let failure as Feedback.Failure {
                error = failure.description
            } catch {
                self.error = "送信できませんでした。"
            }
        }
    }
}

private struct SendingOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            DashboardTheme.canvas.opacity(0.58).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text("送信中")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(DashboardTheme.sky)
                if reduceMotion {
                    flight(phase: 0.5)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 20)) { frame in
                        let seconds = frame.date.timeIntervalSinceReferenceDate
                        flight(phase: seconds.truncatingRemainder(dividingBy: 1.35) / 1.35)
                    }
                }
                Text("宛先を照合して送信しています")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.muted)
            }
            .padding(18)
            .frame(width: 322)
            .dashboardSurface()
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(DashboardTheme.blue.opacity(0.85))
                    .shadow(color: DashboardTheme.sky.opacity(0.55), radius: 6)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func flight(phase: Double) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width - 28
            Canvas { context, _ in
                for index in 0..<13 {
                    let progress = Double(index) / 12
                    let distance = phase - progress
                    let light = distance >= 0 ? max(0.12, 0.85 - distance * 2.6) : 0.12
                    let dash = CGRect(x: 13 + width * progress, y: 39 - 27 * progress, width: 5, height: 2)
                    context.fill(Path(roundedRect: dash, cornerRadius: 1),
                                 with: .color(DashboardTheme.sky.opacity(light)))
                }
            }
            Image(systemName: "paperplane.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(DashboardTheme.sky)
                .rotationEffect(.degrees(26))
                .shadow(color: DashboardTheme.sky.opacity(0.75), radius: 7)
                .position(x: 14 + width * phase, y: 35 - 23 * phase)
        }
        .frame(height: 46)
        .accessibilityHidden(true)
    }
}

func kindName(_ kind: AgentKind) -> String {
    switch kind {
    case .claude: "Claude"
    case .codex: "Codex"
    case .watcher: "見張り"
    }
}

struct AgentStatusLabel: View {
    let kind: AgentKind
    let state: AgentStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var appearance: (title: String, foreground: Color, background: Color) {
        if kind == .watcher {
            return ("見張り中", DashboardTheme.muted, DashboardTheme.surface)
        }
        switch state {
        case .waiting: return ("入力待ち", DashboardTheme.pink, DashboardTheme.pink.opacity(0.13))
        case .running: return ("作業中", DashboardTheme.blue, DashboardTheme.blueTint.opacity(0.65))
        case .idle: return ("待機中", DashboardTheme.muted, DashboardTheme.surface)
        case .unknown: return ("不明", DashboardTheme.muted, DashboardTheme.surface)
        }
    }

    var body: some View {
        let appearance = appearance
        HStack(spacing: 5) {
            Circle().fill(appearance.foreground).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(appearance.title).lineLimit(1)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(appearance.foreground)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(appearance.background, in: RoundedRectangle(cornerRadius: 4))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: state)
    }
}

struct UsageMeter: View {
    let label: String
    let value: Double?
    let tint: Color
    var showsLabel = true

    private var percent: Double? { value.flatMap { $0.isFinite ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if showsLabel { Text(label).foregroundStyle(DashboardTheme.muted) }
                Text(percent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—")
                    .foregroundStyle(DashboardTheme.terminalInk)
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            GeometryReader { track in
                let width = (track.size.width - 8) / 5
                HStack(spacing: 2) {
                    ForEach(0..<5) { index in
                        let fill = min(1, max(0, (percent ?? 0) / 20 - Double(index)))
                        Rectangle().fill(DashboardTheme.line.opacity(0.7))
                            .overlay(alignment: .leading) {
                                Rectangle().fill(tint).frame(width: max(0, width * fill))
                            }
                    }
                }
            }
            .frame(height: 3)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(percent.map { $0.formatted(.percent.scale(1)) } ?? "不明")
    }
}
