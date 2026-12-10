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
    }

    var body: some Scene {
        Window("Agent Dashboard", id: "dashboard") {
            DashboardView()
                .preferredColorScheme(.dark)
                .frame(minWidth: 870, minHeight: 470)
        }
        .defaultSize(width: 1100, height: 760)
    }
}

struct DashboardView: View {
    @StateObject private var model = DashboardModel()
    /// 直接の組（186番 追記3）。cmux の組は model のまま
    @StateObject private var direct = DirectModel()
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
        case cmux(Pair)
        case direct(PairState)

        var canClose: Bool {
            switch self {
            case .cmux(let pair): pair.members.first?.workspaceId.flatMap(UUID.init(uuidString:)) != nil
            case .direct: true
            }
        }

        var title: String {
            switch self {
            case .cmux(let pair):
                return pair.name.isEmpty ? pair.id : "\(pair.name)（\(pair.members.first?.workspaceRef ?? pair.id)）"
            case .direct(let pair): return pair.name
            }
        }

        var consequence: String {
            switch self {
            case .cmux: "このワークスペースのすべての端末を閉じます。そこで動いている Claude や Codex も終了します。"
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
    /// ワークスペースをまたぐ作業表（#66）
    @State private var showingWorkBoard = false
    /// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）
    @State private var showingInbox = false
    /// 起動までの準備（初回のセットアップ画面）。必須のものがそろうまでは、起動のたびに出す
    @State private var showingOnboarding = false
    @AppStorage("onboardingCompleted") private var onboardingCompleted = false
    @State private var directReview: DirectSendReview?
    @State private var directSheet: DirectSheet?
    @State private var openedImage: ConversationImageSelection?
    /// 成果物の一覧から開いた HTML のモック（役の作り替えの段階4の2）
    @State private var openedFile: DeliverableFileSelection?
    @State private var collectionErrorHidden = false
    @State private var focusRequest = 0
    @State private var pairID: String?
    @State private var threads: [PairMessage] = []
    @State private var paneThreads: [String: [PairMessage]] = [:]
    @State private var requests: [InputRequest] = []
    @State private var loadedPairID: String?
    @State private var drafts: [String: [String: String]] = [:]
    private struct QuestionKey: Hashable {
        let pairID: String
        let requestID: String

        init(_ request: InputRequest) {
            pairID = request.pairId
            requestID = request.id
        }
    }

    @State private var openDirectQuestion: RequestKey?
    @State private var dismissedDirectQuestions: Set<RequestKey> = []
    private var activeDirectQuestion: PendingRequest? { direct.pending.first { $0.key == openDirectQuestion } }
    @State private var rejectedQuestions: Set<QuestionKey> = []
    @State private var expiredQuestion: InputRequest?
    @State private var openQuestion: QuestionKey?
    @State private var dismissedQuestions: Set<QuestionKey> = []
    @State private var answerFocus = 0
    @State private var recordDrafts: [QuestionKey: [Int: RecordAnswerDraft]] = [:]
    @State private var recordReview: [QuestionKey: [[String]]] = [:]
    @State private var showingScreen = false
    @State private var answerComposing = false
    @State private var chosenOptions: [String: [String: Int]] = [:]

    @AppStorage("conversationCodexOnLeft") private var codexOnLeft = false

    private var conversationOrder: [AgentKind] {
        codexOnLeft ? [.codex, .claude] : [.claude, .codex]
    }

    private var swapColumnsButton: some View {
        Button {
            codexOnLeft.toggle()
        } label: {
            Label("左右を入れ替え", systemImage: "arrow.left.arrow.right")
        }
        .buttonStyle(DashboardButtonStyle(primary: false))
        .help("Claude と Codex の会話の列を入れ替える")
    }

    private var pairs: [Pair] { Pairs.group(model.agents) }
    private var pair: Pair? { pairs.first { $0.id == pairID } }
    private var pending: [InputRequest] {
        requests.filter { $0.pairId == pairID && (pair?.hasRepeatedKind != true || $0.agent == model.target?.kind) }
    }
    private var activeQuestion: InputRequest? { expiredQuestion ?? requests.first { QuestionKey($0) == openQuestion } }
    @State private var successGlow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dashboardContent: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 12) {
                pairList.frame(height: min(28 + CGFloat(max(3, pairs.count + direct.pairs.count)) * 23,
                                           geometry.size.height * 0.34))
                if let directPair = direct.selectedPair {
                    directPairView(directPair)
                        .id(directPair.id)
                } else if let pair {
                    if showingScreen {
                        screenPreview
                    } else {
                        conversation(pair)
                    }
                    if !model.composing && !pending.isEmpty {
                        pendingQuestions(pair)
                    } else if !model.composing && loadedPairID == pair.id && waitingWithoutQuestion(in: pair) {
                        Text("表示できる質問がありません。元のペインで確認してください。")
                            .foregroundStyle(DashboardTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).dashboardSurface()
                    } else if loadedPairID == pair.id || model.composing {
                        // 変換の開始・確定をまたいで同じ NSTextView に入力を続ける。
                        composer
                    }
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
                .help("このアプリのリポジトリの、開いている issue を親 → 子の形で見る")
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
        .disabled(activeQuestion != nil || activeDirectQuestion != nil)
        .accessibilityHidden(activeQuestion != nil || activeDirectQuestion != nil)
        .overlay {
            if let request = activeDirectQuestion, let pair = direct.selectedPair {
                ZStack {
                    DashboardTheme.canvas.opacity(0.68).ignoresSafeArea()
                    questionFrame(pair.name, recipient: pair.displayName(request.key.target)) {
                        DirectRequestView(request: request, answer: direct.answer, decide: direct.decide) {
                            dismissedDirectQuestions.insert(request.key)
                            openDirectQuestion = nil
                            focusComposer()
                        }
                    }
                    .id(request.key).padding(16)
                }
            } else if let question = activeQuestion, let pair = pairs.first(where: { $0.id == question.pairId }) {
                ZStack {
                    DashboardTheme.canvas.opacity(0.68).ignoresSafeArea()
                    questionWindow(question, pair: pair)
                        .id(QuestionKey(question))
                        .padding(16)
                }
            }
        }
        .overlay {
            if model.sending || direct.sending {
                SendingOverlay()
                    .allowsHitTesting(false)
            }
        }
        .tint(accent)
        .environmentObject(direct)
        .onChange(of: direct.selectedPairID) { _, _ in openedImage = nil; openedFile = nil }
        .onChange(of: direct.pending.map(\.key)) { _, keys in
            dismissedDirectQuestions.formIntersection(keys)
            if let openDirectQuestion, !keys.contains(openDirectQuestion) { self.openDirectQuestion = nil }
            showNextQuestion()
        }
        .onChange(of: model.rejectedReply) { _, reply in
            guard let reply else { return }
            let key = QuestionKey(reply)
            if key == openQuestion { expiredQuestion = reply }
            rejectedQuestions.insert(key)
            requests.removeAll { QuestionKey($0) == key }
        }
        .onChange(of: model.collectionError) { _, _ in collectionErrorHidden = false }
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
        .task { await direct.poll() }
        .task { await model.poll(showQuestions: false) }
        .task(id: pairID) {
            guard let id = pairID else { return }
            while !Task.isCancelled, let snapshot = pairs.first(where: { $0.id == id }) {
                let (combined, perPane) = await Task.detached(priority: .utility) { () -> ([PairMessage], [String: [PairMessage]]) in
                    guard snapshot.hasRepeatedKind else { return (Pairs.messages(for: snapshot), [:]) }
                    var messages: [String: [PairMessage]] = [:]
                    for pane in snapshot.members {
                        if let single = Pairs.group([pane]).first { messages[pane.id] = Pairs.messages(for: single) }
                    }
                    return ([], messages)
                }.value
                guard !Task.isCancelled, pairID == id else { return }
                threads = combined
                paneThreads = perPane
                loadedPairID = id
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task {
            while !Task.isCancelled {
                let snapshot = model.agents
                let waiting = Pairs.group(snapshot).filter { $0.members.contains { $0.status == .waiting } }
                let found = await Task.detached(priority: .utility) { waiting.flatMap { pair in
                    Pairs.requests(for: pair).filter { !pair.isAmbiguous($0.agent) }
                } }.value
                guard !Task.isCancelled else { return }
                if model.collectionError == nil && model.agents == snapshot {
                    let live = Set(found.map(QuestionKey.init))
                    let previous = activeQuestion
                    rejectedQuestions.formIntersection(live)
                    requests = found.filter { !rejectedQuestions.contains(QuestionKey($0)) }
                    if let previous, !pairs.contains(where: { $0.id == previous.pairId }) {
                        recordReview[QuestionKey(previous)] = nil
                        expiredQuestion = nil
                        openQuestion = nil
                        answerComposing = false
                    } else if let previous, !live.contains(QuestionKey(previous)) {
                        expiredQuestion = previous
                    }
                    dismissedQuestions.formIntersection(live)
                }
                showNextQuestion()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: pairs.map(\.id)) { _, ids in
            if direct.selectedPairID == nil, !ids.contains(pairID ?? "") { selectPair(pairs.first) }
        }
        .onChange(of: model.selection) { _, _ in focusComposer() }
        .task(id: model.sentLetters + direct.sentLetters) {
            guard model.sentLetters + direct.sentLetters > 0 else { return }
            successGlow = true
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { successGlow = false }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: successGlow)
        .onChange(of: model.sending) { _, sending in
            if !sending { focusComposer() }
        }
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
            IssueBoardSheet()
        }
        .sheet(isPresented: $showingWorkBoard) {
            WorkBoardSheet()
        }
        .sheet(isPresented: $showingInbox) {
            HumanInboxSheet(pairs: direct.pairs) { pair, request in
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
        .sheet(item: $directReview, onDismiss: focusComposer) { review in
            confirmationPanel(title: "この文章を送信しますか？", destination: "\(review.name) / \(review.recipient)",
                              text: review.text, cancel: { directReview = nil }) {
                guard directReview?.id == review.id else { return }
                directReview = nil
                Task { await direct.send(review.text, to: review.target) }
            }
        }
        .sheet(item: $model.confirmation, onDismiss: focusComposer) { request in
            sendConfirmation(request)
        }
    }

    /// cmux の組・直接の組の下書きが残っているか（閉じるときの確認）
    private var hasDraft: Bool {
        let filled = { (text: String) in !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return filled(model.draft) || drafts.values.contains { $0.values.contains(where: filled) }
            || recordDrafts.values.contains { $0.values.contains { filled($0.custom) || !$0.options.isEmpty } }
            || direct.hasDraft
    }

    /// 直接の組を選ぶ（cmux の組の選択は外す。cmux の下書きは残す）
    private func selectDirect(_ id: String?) {
        guard let id else { return }
        if let pairID { drafts[pairID, default: [:]]["regular"] = model.draft }
        pairID = nil
        model.selection = nil
        model.draft = ""
        model.clearFeedback()
        direct.select(id)
    }

    private func selectPair(_ next: Pair?) {
        if direct.selectedPairID != nil { direct.select(nil) }
        guard next?.id != pairID else { return }
        if let pairID { drafts[pairID, default: [:]]["regular"] = model.draft }
        pairID = next?.id
        model.selection = next.flatMap { $0.hasRepeatedKind ? nil : ($0.agent(.claude) ?? $0.agent(.codex)) }?.id
        model.draft = next.flatMap { drafts[$0.id]?.removeValue(forKey: "regular") } ?? ""
        model.clearFeedback()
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
            if let error = model.collectionError, !collectionErrorHidden {
                HStack(spacing: 6) {
                    Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
                    Button { collectionErrorHidden = true } label: {
                        Image(systemName: "xmark").font(.caption).padding(3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("cmux のエラーを隠す")
                    .help("このエラーを隠す")
                }
            }
            if let error = direct.sourceErrors[.direct] {
                Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(pairs) { pair in
                        Button { selectPair(pair) } label: {
                            pairRow {
                                Text(pair.name.isEmpty ? pair.id : pair.name).lineLimit(1)
                                if pairs.filter({ $0.name == pair.name }).count > 1,
                                   let ref = pair.members.first?.workspaceRef {
                                    Text(ref).font(.caption2.monospaced()).foregroundStyle(DashboardTheme.muted)
                                        .lineLimit(1)
                                }
                            } claude: {
                                pairStatus(pair, .claude)
                            } codex: {
                                pairStatus(pair, .codex)
                            } count: {
                                let count = pair.members.filter { $0.status == .waiting }.count
                                Text(count == 0 ? "—" : "\(count) 件")
                                    .monospacedDigit()
                                    .foregroundStyle(count == 0 ? DashboardTheme.muted : DashboardTheme.pink)
                            }
                            .background(pair.id == pairID ? DashboardTheme.blueTint : DashboardTheme.paper)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pair.id == pairID ? .isSelected : [])
                        .disabled(model.sending || model.confirmation != nil || model.composing || answerComposing || direct.composing || direct.sending)
                    }
                    ForEach(direct.pairs) { pair in
                        Button { selectDirect(pair.id) } label: {
                            pairRow {
                                Text(pair.name).lineLimit(1)
                                Text("直接").font(.caption2).foregroundStyle(DashboardTheme.sky)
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
                        .disabled(model.sending || model.confirmation != nil || model.composing || answerComposing
                                  || direct.sending || direct.composing)
                    }
                }
            }
        }
        .dashboardSurface()
    }

    @ViewBuilder private func directStatus(_ pair: PairState, _ kind: AgentKind) -> some View {
        let members = pair.members.filter { $0.target.agent == kind }
        if members.count > 1 {
            // 同じ種類が2人（#27）: cmux の組と同じく、猫を重ねて人数を出す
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
                Spacer()
                DeliverablesButton(pair: pair, messages: direct.messages,
                                   open: { image in openedImage = ConversationImageSelection(image: image, pairID: pair.id) },
                                   openFile: { file in openedFile = DeliverableFileSelection(file: file, folder: pair.folder) })
                swapColumnsButton
                PairManagementMenu(pair: pair) { action in manage(action, pair) }
                    .fixedSize()
                if pair.capabilities.contains(.manage),
                   pair.members.contains(where: { $0.connection == .connected || $0.connection == .connecting }) {
                    closeButton(.direct(pair))
                }
            }
            GeometryReader { geometry in
                PaneColumns(count: pair.members.count, size: geometry.size) { width in
                    // 種類の並び（左右の入れ替え）に従い、同じ種類の中は役 a・b の順（#27）
                    ForEach(conversationOrder.flatMap { kind in pair.members.filter { $0.target.agent == kind } },
                            id: \.target) { member in
                        let role = member.target.role ?? ""
                        let name = pair.displayName(member.target)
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
                                MemberHistoryButton(kind: member.target.agent, messages: direct.messages, target: member.target,
                                                    title: name, sameKind: pair.hasRepeatedDirectKind)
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
        .help(target.canClose ? "ワークスペースを閉じる" : "ワークスペースの識別番号を確認できません")
        .disabled(!target.canClose || closingWorkspace || model.sending || model.sendingKeys || direct.sending ||
                  model.composing || direct.composing || answerComposing)
    }

    @MainActor private func closeWorkspace(_ target: WorkspaceToClose) async {
        guard !closingWorkspace else { return }
        closingWorkspace = true
        defer { closingWorkspace = false }
        do {
            switch target {
            case .cmux(let pair):
                try await model.closeWorkspace(pair)
                if pairID == pair.id { selectPair(pairs.first { $0.id != pair.id }) }
                drafts[pair.id] = nil
                recordDrafts = recordDrafts.filter { $0.key.pairID != pair.id }
                recordReview = recordReview.filter { $0.key.pairID != pair.id }
                chosenOptions[pair.id] = nil
            case .direct(let pair):
                try await direct.close(pair.id)
            }
        } catch {
            let reason = (error as? CmuxError)?.description ?? (error as? PairHubError)?.description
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

    private func conversationColumns(messages: [PairMessage], emptyText: String,
                                     openImage: ((PairImage) -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(conversationOrder, id: \.self) { kind in
                conversationColumn(kind, messages: messages.filter { $0.from == .agent(kind) || $0.to == .agent(kind) },
                                   emptyText: emptyText, openImage: openImage)
            }
        }
    }

    private func conversationColumn(_ kind: AgentKind, messages: [PairMessage], emptyText: String,
                                    openImage: ((PairImage) -> Void)?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(kindName(kind)).font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if messages.isEmpty {
                Text(emptyText).foregroundStyle(DashboardTheme.muted)
            } else {
                ConversationTranscript(messages: messages, participant: participant, openImage: openImage)
            }
        }
        .padding(12)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardSurface()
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

    @ViewBuilder private func pairStatus(_ pair: Pair, _ kind: AgentKind) -> some View {
        if let agent = pair.agent(kind) {
            HStack(spacing: 4) {
                PaneCat(kind: kind, status: agent.status)
                status(agent)
            }
        } else if pair.isAmbiguous(kind) {
            let members = pair.members.filter { $0.kind == kind }
            HStack(spacing: 3) {
                HStack(spacing: -14) {
                    ForEach(members.prefix(4)) { member in
                        PaneCat(kind: kind, status: member.status)
                    }
                }
                if members.count > 4 {
                    Text("+\(members.count - 4)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DashboardTheme.muted)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(kindName(kind)) \(members.count)人")
        } else {
            Text("—").foregroundStyle(DashboardTheme.muted)
        }
    }

    private func conversation(_ pair: Pair) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("会話 · \(pair.name)").font(.headline)
                Spacer()
                if !pair.hasRepeatedKind { swapColumnsButton }
                Button("画面の末尾") { showingScreen = true }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                closeButton(.cmux(pair))
            }
            if pair.hasRepeatedKind {
                GeometryReader { geometry in
                    let width = max(260, (geometry.size.width - 10 * CGFloat(pair.members.count - 1)) / CGFloat(pair.members.count))
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(pair.members) { pane in
                                VStack(spacing: 7) {
                                    paneCard(pane.kind, pane: pane, name: paneLabel(pane))
                                    conversationColumn(pane.kind, messages: loadedPairID == pair.id ? paneThreads[pane.id] ?? [] : [],
                                                       emptyText: "表示できる会話はありません", openImage: nil)
                                }
                                .frame(width: width, height: geometry.size.height)
                            }
                        }
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(conversationOrder, id: \.self) { kind in
                        paneCard(kind, pane: pair.agent(kind), name: nil)
                    }
                }
                if loadedPairID == pair.id {
                    conversationColumns(messages: threads, emptyText: "表示できる会話はありません")
                        .id(pair.id)
                } else {
                    ProgressView("会話を読み込み中…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func paneCard(_ kind: AgentKind, pane: Agent?, name: String?) -> some View {
        PairMemberCard(kind: kind, name: name, status: pane?.status,
                       selected: pane != nil && pane?.id == model.selection,
                       selectable: pane != nil && !model.sending && !model.composing && !model.sendingKeys,
                       context: pane?.ctx, fiveHour: pane?.fiveHour, sevenDay: pane?.sevenDay,
                       progress: pane?.taskProgress) {
            model.selection = pane?.id
            focusComposer()
        } history: {
            if let pane { MemberHistoryButton(kind: kind, path: pane.historyPath) }
        } activity: {
            if let task = pane?.task { Text(task).font(.callout) }
            if pane == nil { Text("端末なし").foregroundStyle(DashboardTheme.muted) }
        }
    }

    private func participant(_ participant: PairMessage.Participant) -> String {
        switch participant {
        case .user: "あなた"
        case .unknown: "送信元不明"
        case .agent(let kind): kindName(kind)
        }
    }

    private var screenPreview: some View {
        VStack(spacing: 4) {
            HStack {
                Spacer()
                Button("会話に戻る") { showingScreen = false }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                if let pair { closeButton(.cmux(pair)) }
            }
            WorkspacePreview(title: pair?.name, agents: pair?.members ?? [], selection: model.selection,
                             preview: model.preview(for:)) { id in
                guard !model.sending, !model.composing, let pair,
                      !model.sendingKeys, pair.members.contains(where: { $0.id == id }) else { return }
                model.selection = id
            } updateLineCount: { model.requestedTailLines = $0 }
        }
    }

    private func waitingWithoutQuestion(in pair: Pair) -> Bool {
        if pair.hasRepeatedKind {
            guard let pane = model.target, !pair.isAmbiguous(pane.kind) else { return false }
            return pane.status == .waiting
        }
        return pair.members.contains { $0.status == .waiting }
    }

    private func showNextQuestion() {
        guard workspaceToClose == nil, !closingWorkspace, openQuestion == nil, model.confirmation == nil, directReview == nil, !direct.composing, !direct.sending, !model.composing,
              !answerComposing, !model.sending, !model.sendingKeys else { return }
        guard openDirectQuestion == nil else { return }
        if let next = direct.pending.first(where: { request in
            !dismissedDirectQuestions.contains(request.key) &&
                direct.pending.first(where: { $0.key.target.agent == request.key.target.agent
                    && $0.key.target.role == request.key.target.role })?.key == request.key
        }) {
            openDirectQuestion = next.key
            return
        }
        guard model.collectionError == nil else { return }
        let remaining = requests.filter { !dismissedQuestions.contains(QuestionKey($0)) }
        if let next = remaining.first(where: { $0.pairId == pairID }) ?? remaining.first {
            openQuestion = QuestionKey(next)
        }
    }

    private func dismissQuestion(_ request: InputRequest) {
        guard openQuestion == QuestionKey(request) else { return }
        expiredQuestion = nil
        dismissedQuestions.insert(QuestionKey(request))
        recordReview[QuestionKey(request)] = nil
        openQuestion = nil
        answerComposing = false
        focusComposer()
    }

    private func pendingQuestions(_ pair: Pair) -> some View {
        pendingBar(pair.name) {
            ForEach(pending) { request in
                requestButton(kindName(request.agent)) {
                    model.clearFeedback()
                    openQuestion = QuestionKey(request)
                }.disabled(model.sending || model.confirmation != nil || model.composing)
            }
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

    private func questionWindow(_ reply: InputRequest, pair: Pair) -> some View {
        questionFrame(pair.name, recipient: kindName(reply.agent)) {
            if expiredQuestion != nil && !answerComposing {
                Text("この質問には、もう回答できません。端末側で回答されたか、質問の内容が変わりました。")
                    .foregroundStyle(DashboardTheme.warning)
                let draft = drafts[pair.id]?[reply.id] ?? ""
                let saved = reply.questions.enumerated().flatMap { index, question in
                    recordDrafts[QuestionKey(reply)]?[index]?.answers(for: question) ?? []
                }
                let text = ([draft] + saved).filter { !$0.isEmpty }.joined(separator: "\n")
                if !text.isEmpty {
                    Text("書きかけの回答").font(.caption)
                    ScrollView { Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 130)
                }
            } else if reply.origin == .claudeRecord {
                recordReplyContents(reply, pair: pair)
            } else {
                replyContents(reply, pair: pair)
            }
            Button("閉じる (Esc)") { dismissQuestion(reply) }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .disabled(model.sending || answerComposing)
        }
        .background {
            ConfirmationKeys(confirm: nil, cancel: {
                guard !model.sending, !answerComposing else { return }
                let key = QuestionKey(reply)
                if expiredQuestion == nil && recordReview[key] != nil { recordReview[key] = nil }
                else { dismissQuestion(reply) }
            }, canCancel: { !answerComposing })
        }
        .onAppear { answerFocus += 1 }
    }

    private func recordReplyContents(_ reply: InputRequest, pair: Pair) -> some View {
        let key = QuestionKey(reply)
        let editable = !model.sending && model.collectionError == nil && pair.agent(.claude) != nil
        let answers = reply.questions.enumerated().map { index, question in
            (recordDrafts[key]?[index] ?? RecordAnswerDraft()).answers(for: question)
        }
        return VStack(alignment: .leading, spacing: 8) {
            if let reviewed = recordReview[key] {
                Text("この回答を送信しますか？").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("質問への答え")
                        ForEach(reply.questions.indices, id: \.self) { index in
                            let question = reply.questions[index]
                            let title = question.header.flatMap { $0.isEmpty ? nil : $0 } ?? question.text
                            Text(verbatim: "\(title): \(reviewed[index].joined(separator: "、"))")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(height: 130)
                Text("元の質問を閉じ、上の内容を文章として送ります。").foregroundStyle(DashboardTheme.muted)
                HStack {
                    Button("回答を編集") { recordReview[key] = nil }
                        .buttonStyle(DashboardButtonStyle(primary: false)).disabled(model.sending)
                    Spacer()
                    Button("回答を送信") {
                        Task {
                            if await model.sendRecordAnswer(reviewed, reply: reply, pair: pair) {
                                recordDrafts[key] = nil
                                dismissQuestion(reply)
                            }
                        }
                    }
                    .buttonStyle(DashboardButtonStyle(primary: true)).disabled(!editable)
                    .overlay { successOutline(showUnlitBorder: false) }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(reply.questions.indices, id: \.self) { index in
                            recordQuestion(reply.questions[index], index: index, key: key)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 210)
                .disabled(!editable)
                Button("回答を確認") { recordReview[key] = answers }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .disabled(!editable || answers.isEmpty || answers.contains(where: \.isEmpty))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let feedback = model.sendFeedback {
                Text(feedback).font(.caption).foregroundStyle(model.sendFailed ? DashboardTheme.warning : DashboardTheme.muted)
            }
        }
    }

    private func recordQuestion(_ question: InputRequest.Question, index: Int, key: QuestionKey) -> some View {
        let draft = recordDrafts[key]?[index] ?? RecordAnswerDraft()
        let customIsEmpty = draft.custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: question.text).font(.headline)
            Text(question.multiSelect ? "複数選択可" : "1つ選択または自由記入")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
            ForEach(question.options.indices, id: \.self) { option in
                let selected = draft.options.contains(option) && (question.multiSelect || customIsEmpty)
                Button {
                    var next = recordDrafts[key]?[index] ?? RecordAnswerDraft()
                    next.choose(option, multiple: question.multiSelect)
                    recordDrafts[key, default: [:]][index] = next
                } label: {
                    Label(question.options[option], systemImage: selected
                          ? (question.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                          : (question.multiSelect ? "square" : "circle"))
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            TextField("自分で書く", text: Binding(
                get: { recordDrafts[key]?[index]?.custom ?? "" },
                set: {
                    var next = recordDrafts[key]?[index] ?? RecordAnswerDraft()
                    next.custom = $0
                    recordDrafts[key, default: [:]][index] = next
                }
            ), axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .lineLimit(1...3)
        }
    }

    private func replyContents(_ reply: InputRequest, pair: Pair) -> some View {
        let editable = !model.sending && model.collectionError == nil && pair.agent(reply.agent) != nil
        let binding = Binding<String>(get: { drafts[pair.id]?[reply.id] ?? "" },
                                      set: { drafts[pair.id, default: [:]][reply.id] = $0 })
        let choice = model.pairChoice(reply, pair: pair)
        return VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(reply.questions.indices, id: \.self) { index in
                        let question = reply.questions[index]
                        if let header = question.header { Text(header).font(.caption.bold()).foregroundStyle(DashboardTheme.sky) }
                        Text(verbatim: question.text).textSelection(.enabled)
                        ForEach(question.options.indices, id: \.self) { option in
                            if choice != nil {
                                Button {
                                    chosenOptions[pair.id, default: [:]][reply.id] = option
                                } label: {
                                    Label(question.options[option], systemImage: chosenOptions[pair.id]?[reply.id] == option
                                          ? "largecircle.fill.circle" : "circle")
                                }
                                .buttonStyle(DashboardButtonStyle(primary: false)).disabled(!editable)
                            } else {
                                Text("・" + question.options[option])
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: reply.isChoice ? 170 : 112)
            if reply.origin != .textQuestion {
                if choice != nil {
                    Button("選んだ回答を送信") {
                        guard let option = chosenOptions[pair.id]?[reply.id] else { return }
                        Task {
                            if await model.sendPairReply(reply, pair: pair, choice: option) {
                                chosenOptions[pair.id]?[reply.id] = nil
                                dismissQuestion(reply)
                            }
                        }
                    }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .disabled(!editable || chosenOptions[pair.id]?[reply.id] == nil)
                    .overlay { successOutline(showUnlitBorder: false) }
                } else {
                    Text("この質問は元のペインで回答してください。").foregroundStyle(DashboardTheme.muted)
                }
            } else {
                Composer(text: binding, composing: $answerComposing, enabled: editable, focusRequest: answerFocus,
                         onSubmit: { sendTextReply(binding, reply: reply, pair: pair) }, onKey: { _ in })
                    .frame(height: 54)
                    .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { successOutline(showUnlitBorder: true) }
                Button("返信 (Enter)") { sendTextReply(binding, reply: reply, pair: pair) }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .disabled(!editable || answerComposing || binding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .overlay { successOutline(showUnlitBorder: false) }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let feedback = model.sendFeedback {
                Text(feedback).font(.caption).foregroundStyle(model.sendFailed ? DashboardTheme.warning : DashboardTheme.muted)
            }
        }
    }

    private func sendTextReply(_ binding: Binding<String>, reply: InputRequest, pair: Pair) {
        guard expiredQuestion == nil, !answerComposing else { return }
        let text = binding.wrappedValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            if await model.sendPairReply(reply, pair: pair, text: text), binding.wrappedValue == text {
                binding.wrappedValue = ""
                dismissQuestion(reply)
            }
        }
    }

    private var composer: some View {
        let directPair = direct.selectedPair
        let isDirect = directPair != nil
        let member = direct.member(direct.selectedRole)
        let target = model.target.flatMap { pane in pair?.members.contains(where: { $0.id == pane.id }) == true ? pane : nil }
        let draft = isDirect ? $direct.draft : $model.draft
        let composing = isDirect ? $direct.composing : $model.composing
        let empty = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let terminalReady = target != nil && model.collectionError == nil
        let canReview = isDirect ? direct.canSend && !direct.composing && !empty : terminalReady && model.canReview
        let enabled = isDirect ? member?.connection == .connected && !direct.sending : target != nil && model.canEdit
        let feedback = isDirect ? direct.feedback : model.sendFeedback
        let failed = isDirect ? direct.failed : model.sendFailed
        let rows = draft.wrappedValue.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let review = {
            if isDirect {
                guard direct.canSend, !direct.composing, directReview == nil,
                      !direct.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let selected = direct.selectedPair, let recipient = direct.member(direct.selectedRole) else { return }
                directReview = DirectSendReview(name: selected.name, target: recipient.target,
                                                recipient: selected.displayName(recipient.target), text: direct.draft)
            } else if terminalReady {
                model.requestSend()
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if let name = directPair?.name ?? target.map(workspaceName),
                   let recipient = isDirect ? member.flatMap({ m in directPair?.displayName(m.target) }) : target.map({ kindName($0.kind) }) {
                    let pane = !isDirect && pair?.hasRepeatedKind == true ? target.map { " / " + paneLabel($0) } ?? "" : ""
                    Label("\(name) / \(recipient)\(pane)", systemImage: "paperplane")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(accent).lineLimit(1)
                } else {
                    Text("送信先を選んでください").foregroundStyle(.secondary)
                }
                Spacer()
                if !isDirect { inputKeys.disabled(!terminalReady) }
                Button(action: review) {
                    Label(!isDirect && empty ? "Enter を確認" : "送信を確認", systemImage: "paperplane")
                }
                .buttonStyle(DashboardButtonStyle(primary: true)).disabled(!canReview)
                .overlay { successOutline(showUnlitBorder: false) }
            }
            Composer(text: draft, composing: composing, enabled: enabled && activeQuestion == nil,
                     focusRequest: focusRequest, onSubmit: review, onKey: { key in
                         if !isDirect && terminalReady { model.requestKey(key) }
                     })
                .frame(height: 16 + 18 * CGFloat(min(4, max(1, rows))))
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { successOutline(showUnlitBorder: true) }
                .overlay(alignment: .topLeading) {
                    if draft.wrappedValue.isEmpty && !composing.wrappedValue {
                        Text(isDirect && member?.connection != .connected ? "つながっていません" : "送信する文章")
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
                Text(isDirect ? "Enter で確認 · Shift+Enter で改行" : "Enter で確認 · Shift+Enter で改行 · 空欄では矢印・Tab・Esc を宛先へ")
                    .foregroundStyle(.secondary)
            }.font(.caption)
        }.padding(7).dashboardSurface()
    }

    private func successOutline(showUnlitBorder: Bool) -> some View {
        let lit = successGlow && !(direct.selectedPairID == nil ? model.sendFailed : direct.failed)
        return RoundedRectangle(cornerRadius: 8)
            .strokeBorder(lit ? DashboardTheme.sky : showUnlitBorder ? DashboardTheme.line : .clear,
                          lineWidth: lit ? 2 : 1)
            .shadow(color: lit && !reduceMotion ? DashboardTheme.sky.opacity(0.72) : .clear, radius: 5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var inputKeys: some View {
        HStack(spacing: 6) {
            ForEach(["/compact", "/clear"], id: \.self) { command in
                Button(command) { model.requestCommand(command) }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .disabled(!model.canReview)
            }
        }
        .fixedSize()
    }

    private func sendConfirmation(_ request: SendRequest) -> some View {
        let title: String
        let text: String?
        let caution: String?
        switch request.operation {
        case .draft(let body):
            title = request.force ? "確認の画面が開いています" : "この文章を送信しますか？"
            text = body
            caution = nil
        case .command(let command):
            title = "\(command) を送信しますか？"
            text = command
            caution = command == "/clear" ? "現在の会話の文脈が消去される場合があります。" : nil
        case .key(let key):
            title = "\(key.label) を送りますか？"
            text = nil
            caution = key == .escape ? "実行中の作業が中断される場合があります。" : nil
        }
        let agent = request.agent
        let destination = "\(workspaceName(agent)) / \(kindName(agent.kind)) / \(paneLabel(agent))"
        return confirmationPanel(title: title, destination: destination, text: text, caution: caution,
                                 force: request.force, cancel: { model.confirmation = nil }) {
            Task { await model.confirm(request) }
        }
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
        let editable = direct.selectedPairID == nil ? model.canEdit && pending.isEmpty : direct.canSend && direct.pending.isEmpty
        if editable && activeQuestion == nil { focusRequest += 1 }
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
            Text("公開のリポジトリに載ります。秘密や個人の情報は書かないでください（画像も）。")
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
                   hint: "PNG・JPEG・GIF・WebP、\(Feedback.maxImages)枚まで・1枚 10MB まで。ここに落とすか、ボタンで選ぶ・貼る") {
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

private func workspaceName(_ agent: Agent) -> String {
    agent.workspaceTitle.isEmpty ? agent.workspaceRef : agent.workspaceTitle
}

func kindName(_ kind: AgentKind) -> String {
    switch kind {
    case .claude: "Claude"
    case .codex: "Codex"
    case .watcher: "見張り"
    }
}

func watchNotes(_ agent: Agent) -> String {
    var notes: [String] = []
    if let watcher = agent.watchedBy { notes.append("← \(watcher)") }
    if agent.monitors > 0 { notes.append("見張り \(agent.monitors)") }
    return notes.joined(separator: " / ")
}

private func rowColor(_ agent: Agent) -> Color {
    agent.kind == .watcher || agent.watchedBy != nil || agent.monitors > 0 ? DashboardTheme.muted : DashboardTheme.ink
}

private func cell(_ title: String, color: Color) -> some View {
    Text(verbatim: title)
        .foregroundStyle(color)
        .lineLimit(1)
        .help(title)
}

func status(_ agent: Agent) -> some View {
    AgentStatusLabel(kind: agent.kind, state: agent.status)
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

private extension Pair {
    var hasRepeatedKind: Bool { isAmbiguous(.claude) || isAmbiguous(.codex) }
}

func paneLabel(_ agent: Agent) -> String {
    agent.surfaceTitle.isEmpty || agent.surfaceTitle == agent.surfaceRef
        ? agent.surfaceRef : "\(agent.surfaceTitle) · \(agent.surfaceRef)"
}
