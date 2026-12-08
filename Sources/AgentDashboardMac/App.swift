import SwiftUI
import DashboardCore

private let accent = DashboardTheme.blue

@main
struct AgentDashboardMacApp: App {
    @NSApplicationDelegateAdaptor(DashboardQuitDelegate.self) private var quitDelegate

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
    @State private var directSheet: DirectSheet?
    @State private var openedImage: ConversationImageSelection?
    @State private var collectionErrorHidden = false
    @State private var focusRequest = 0
    @State private var pairID: String?
    @State private var threads: [PairMessage] = []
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

    @State private var openQuestion: QuestionKey?
    @State private var dismissedQuestions: Set<QuestionKey> = []
    @State private var answerFocus = 0
    @State private var recordDrafts: [QuestionKey: [Int: RecordAnswerDraft]] = [:]
    @State private var recordReview: [QuestionKey: [[String]]] = [:]
    @State private var showingScreen = false
    @State private var answerComposing = false
    @State private var chosenOptions: [String: [String: Int]] = [:]

    private var pairs: [Pair] { Pairs.group(model.agents) }
    private var pair: Pair? { pairs.first { $0.id == pairID } }
    private var pending: [InputRequest] { requests.filter { $0.pairId == pairID } }
    private var activeQuestion: InputRequest? { requests.first { QuestionKey($0) == openQuestion } }
    @State private var successGlow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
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
                    if !pending.isEmpty {
                        pendingQuestions(pair)
                    } else if loadedPairID == pair.id {
                        if pair.members.contains(where: { $0.status == .waiting }) {
                            Text("表示できる質問がありません。元のペインで確認してください。")
                                .foregroundStyle(DashboardTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12).dashboardSurface()
                        } else {
                            composer
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .background {
            LinearGradient(colors: [DashboardTheme.terminalHeader, DashboardTheme.canvas],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
                .ignoresSafeArea()
        }
        .disabled(activeQuestion != nil)
        .accessibilityHidden(activeQuestion != nil)
        .overlay {
            if let question = activeQuestion, let pair = pairs.first(where: { $0.id == question.pairId }) {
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
        .onChange(of: direct.selectedPairID) { _, _ in openedImage = nil }
        .onChange(of: model.collectionError) { _, _ in collectionErrorHidden = false }
        .background(DraftCloseGuard(hasDraft: hasDraft))
        .sheet(item: $directSheet) { sheet in
            switch sheet {
            case .create:
                PairNameSheet { name, folder in
                    guard let folder else { throw PairHubError.failed("フォルダを選んでください") }
                    try await direct.create(name: name, folder: folder)
                    selectDirect(direct.selectedPairID)
                }
            case .rename(let pair):
                PairNameSheet(pair: pair) { name, _ in try await direct.rename(pair.id, name: name) }
            }
        }
        .task { await direct.poll() }
        .task { await model.poll(showQuestions: false) }
        .task(id: pairID) {
            guard let id = pairID else { return }
            while !Task.isCancelled, let snapshot = pairs.first(where: { $0.id == id }) {
                let result = await Task.detached(priority: .utility) { Pairs.messages(for: snapshot) }.value
                guard !Task.isCancelled, pairID == id else { return }
                threads = result
                loadedPairID = id
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task {
            while !Task.isCancelled {
                let waiting = pairs.filter { $0.members.contains { $0.status == .waiting } }
                let found = await Task.detached(priority: .utility) { waiting.flatMap(Pairs.requests(for:)) }.value
                guard !Task.isCancelled else { return }
                if model.collectionError == nil {
                    let live = Set(found.map(QuestionKey.init))
                    let previous = activeQuestion
                    requests = found
                    if let previous, !live.contains(QuestionKey(previous)),
                       (answerComposing || model.sending), pairs.contains(where: { $0.id == previous.pairId }) {
                        requests.append(previous)
                    } else if let openQuestion, !live.contains(openQuestion) {
                        recordReview[openQuestion] = nil
                        self.openQuestion = nil
                        answerComposing = false
                    }
                    dismissedQuestions.formIntersection(live)
                    showNextQuestion()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: pairs.map(\.id)) { _, ids in
            if direct.selectedPairID == nil, !ids.contains(pairID ?? "") { selectPair(pairs.first) }
        }
        .onChange(of: model.selection) { _, _ in focusComposer() }
        .task(id: model.sentLetters) {
            guard model.sentLetters > 0 else { return }
            successGlow = true
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { successGlow = false }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: successGlow)
        .onChange(of: model.sending) { _, sending in
            if !sending { focusComposer() }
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
        model.selection = next.flatMap { $0.agent(.claude) ?? $0.agent(.codex) }?.id
        model.draft = next.flatMap { drafts[$0.id]?.removeValue(forKey: "regular") } ?? ""
        model.clearFeedback()
    }

    private var pairList: some View {
        VStack(spacing: 0) {
            pairRow {
                Text("ワークスペース")
                Button { directSheet = .create } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain)
                    .help("直接の組を作る")
                    .accessibilityLabel("直接の組を作る")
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
                        .disabled(model.sending || model.confirmation != nil || model.composing || answerComposing)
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
        if let member = pair.members.first(where: { $0.target.agent == kind }) {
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
                Text("会話 · \(pair.name)").font(.headline)
                if let folder = pair.folder {
                    Text(verbatim: folder).font(.caption).foregroundStyle(DashboardTheme.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                PairManagementMenu(pair: pair) { action in manage(action, pair) }
                    .fixedSize()
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(pair.members, id: \.target.agent) { member in
                    let kind = member.target.agent
                    DirectMemberCard(member: member, selected: direct.selectedAgent == kind,
                                     history: direct.messages,
                                     select: { direct.selectedAgent = kind },
                                     reconnect: direct.reconnect,
                                     interrupt: { direct.interrupt(kind) })
                }
            }
            directConversation(pair)
            if let request = direct.pending.first {
                VStack(alignment: .leading, spacing: 6) {
                    Text("回答待ち · \(kindName(request.key.target.agent))").font(.headline)
                    DirectRequestView(request: request, answer: direct.answer, decide: direct.decide)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).dashboardSurface()
            } else {
                directComposer
            }
        }
    }

    private func manage(_ action: PairManagementAction, _ pair: PairState) {
        switch action {
        case .rename: directSheet = .rename(pair)
        case .open: direct.run { try await direct.open(pair.id) }
        case .close: direct.run { try await direct.close(pair.id) }
        case .remove: direct.run { try await direct.remove(pair.id) }
        }
    }

    private func directConversation(_ pair: PairState) -> some View {
        HStack(alignment: .top, spacing: 10) {
            directConversationColumn(.claude, pair: pair)
            directConversationColumn(.codex, pair: pair)
        }
        .sheet(item: $openedImage) { selection in
            ConversationImageSheet(selection: selection, model: direct)
        }
    }

    private func directConversationColumn(_ kind: AgentKind, pair: PairState) -> some View {
        let messages = direct.messages.filter { $0.from == .agent(kind) || $0.to == .agent(kind) }
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if messages.isEmpty {
                        Text("このアプリで開いてからの会話がここに出ます").foregroundStyle(DashboardTheme.muted)
                    } else {
                        ForEach(messages.indices, id: \.self) { index in
                            let message = messages[index]
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(message.date?.formatted(date: .omitted, time: .shortened) ?? "時刻不明")  \(participant(message.from)) → \(participant(message.to))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(DashboardTheme.sky)
                                Text(verbatim: message.text).textSelection(.enabled)
                                ConversationImages(images: message.images) { image in
                                    openedImage = ConversationImageSelection(image: image, pairID: pair.id)
                                }
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id(kind)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: messages.count, initial: true) { _, _ in scroll.scrollTo(kind, anchor: .bottom) }
        }
        .padding(12)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dashboardSurface()
    }

    private var directComposer: some View {
        let connected = direct.member(direct.selectedAgent)?.connection == .connected
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Picker("宛先", selection: $direct.selectedAgent) {
                    Text("Claude").tag(AgentKind.claude)
                    Text("Codex").tag(AgentKind.codex)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                Spacer()
                Button { Task { await direct.send() } } label: { Label("送信", systemImage: "paperplane") }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .disabled(!direct.canSend || direct.composing
                              || direct.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Composer(text: $direct.draft, composing: $direct.composing, enabled: connected && !direct.sending,
                     focusRequest: focusRequest, onSubmit: { Task { await direct.send() } }, onKey: { _ in })
                .frame(height: 16 + 18 * CGFloat(min(4, max(1, direct.draft.split(omittingEmptySubsequences: false,
                                                                                    whereSeparator: \.isNewline).count))))
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DashboardTheme.line))
                .overlay(alignment: .topLeading) {
                    if direct.draft.isEmpty && !direct.composing {
                        Text(connected ? "送信する文章" : "つながっていません")
                            .foregroundStyle(.secondary)
                            .padding(.leading, 12).padding(.top, 8)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            HStack(spacing: 10) {
                if let message = direct.feedback {
                    Label(message, systemImage: direct.failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(direct.failed ? DashboardTheme.warning : DashboardTheme.muted)
                    Spacer(minLength: 4)
                }
                Text("Enter で送信 · Shift+Enter で改行").foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .padding(7)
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
        } else {
            Text(pair.isAmbiguous(kind) ? "複数" : "—").foregroundStyle(DashboardTheme.muted)
        }
    }

    private func conversation(_ pair: Pair) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("会話 · \(pair.name)").font(.headline)
                Spacer()
                ForEach(pair.members.filter { $0.kind != .watcher }) { agent in
                    HStack(spacing: 3) {
                        Text(kindName(agent.kind)).font(.caption)
                        MemberHistoryButton(kind: agent.kind, path: agent.historyPath)
                    }
                }
                Button("画面の末尾") { showingScreen = true }
                    .buttonStyle(DashboardButtonStyle(primary: false))
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if loadedPairID != pair.id {
                            ProgressView("会話を読み込み中…")
                        } else if threads.isEmpty {
                            Text("表示できる会話はありません").foregroundStyle(DashboardTheme.muted)
                        } else {
                            ForEach(threads.indices, id: \.self) { index in
                                let message = threads[index]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(message.date?.formatted(date: .omitted, time: .shortened) ?? "時刻不明")  \(participant(message.from)) → \(participant(message.to))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(DashboardTheme.sky)
                                    Text(verbatim: message.text).textSelection(.enabled)
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id("recent")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: loadedPairID, initial: true) { _, id in
                    if id == pair.id { scroll.scrollTo("recent", anchor: .bottom) }
                }
            }
        }
        .padding(12).frame(maxHeight: .infinity, alignment: .top).dashboardSurface()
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
            Button("会話に戻る") { showingScreen = false }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .frame(maxWidth: .infinity, alignment: .trailing)
            WorkspacePreview(title: pair?.name, agents: pair?.members ?? [], selection: model.selection,
                             preview: model.preview(for:)) { id in
                guard !model.sending, !model.composing, let pair,
                      let agent = pair.members.first(where: { $0.id == id }),
                      pair.agent(agent.kind)?.id == id else { return }
                model.selection = id
            } updateLineCount: { model.requestedTailLines = $0 }
        }
    }

    private func showNextQuestion() {
        guard openQuestion == nil, model.confirmation == nil, !model.composing,
              !answerComposing, !model.sending, !model.sendingKeys else { return }
        let remaining = requests.filter { !dismissedQuestions.contains(QuestionKey($0)) }
        if let next = remaining.first(where: { $0.pairId == pairID }) ?? remaining.first {
            openQuestion = QuestionKey(next)
        }
    }

    private func dismissQuestion(_ request: InputRequest) {
        guard openQuestion == QuestionKey(request) else { return }
        dismissedQuestions.insert(QuestionKey(request))
        recordReview[QuestionKey(request)] = nil
        openQuestion = nil
        answerComposing = false
        focusComposer()
    }

    private func pendingQuestions(_ pair: Pair) -> some View {
        HStack {
            Text("回答待ち · \(pair.name)").font(.headline)
            Spacer()
            ForEach(pending) { request in
                Button("\(kindName(request.agent)) の質問を開く") {
                    model.clearFeedback()
                    openQuestion = QuestionKey(request)
                }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .disabled(model.sending || model.confirmation != nil || model.composing)
            }
        }
        .padding(12).dashboardSurface()
    }

    private func questionWindow(_ reply: InputRequest, pair: Pair) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("質問への回答", systemImage: "bubble.left")
                .font(.title3.bold()).foregroundStyle(DashboardTheme.sky)
                .accessibilityAddTraits(.isHeader)
            Text("返信先 · \(pair.name) / \(kindName(reply.agent))")
                .foregroundStyle(DashboardTheme.muted)
            if reply.origin == .claudeRecord {
                recordReplyContents(reply, pair: pair)
            } else {
                replyContents(reply, pair: pair)
            }
            Button("閉じる (Esc)") { dismissQuestion(reply) }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .disabled(model.sending || answerComposing)
        }
        .padding(20).frame(width: 550).dashboardSurface()
        .accessibilityElement(children: .contain)
        .background {
            ConfirmationKeys(confirm: nil, cancel: {
                guard !model.sending, !answerComposing else { return }
                let key = QuestionKey(reply)
                if recordReview[key] != nil { recordReview[key] = nil }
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
        guard !answerComposing else { return }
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if let target = model.target {
                    Label(
                        "\(workspaceName(target)) / \(kindName(target.kind))",
                        systemImage: target.kind == .watcher ? "eye" : "terminal"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    status(target)
                } else {
                    Label("送信先を選んでください", systemImage: "terminal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                inputKeys
                Button(action: model.requestSend) {
                    Label(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          ? "Enter を確認" : "送信を確認", systemImage: "terminal")
                }
                .buttonStyle(DashboardButtonStyle(primary: true))
                .disabled(!model.canReview)
                .overlay { successOutline(showUnlitBorder: false) }
            }

            Composer(text: $model.draft, composing: $model.composing, enabled: model.canEdit && activeQuestion == nil,
                     focusRequest: focusRequest, onSubmit: model.requestSend, onKey: model.requestKey)
                .frame(height: composerHeight)
                .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { successOutline(showUnlitBorder: true) }
                .overlay(alignment: .topLeading) {
                    if model.draft.isEmpty && !model.composing {
                        Text(model.target?.kind == .watcher ? "見張り専用のペインには送信できません" : "送信する文章")
                            .foregroundStyle(.secondary)
                            .padding(.leading, 12)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

            HStack(spacing: 10) {
                if let message = model.sendFeedback {
                    Label(message, systemImage: model.sendFailed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(model.sendFailed ? DashboardTheme.warning : DashboardTheme.muted)
                    Spacer(minLength: 4)
                }
                Text("Enter で確認 · Shift+Enter で改行 · 空欄では矢印・Tab・Esc を宛先へ")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)

            }
            .font(.caption)
        }
        .padding(7)
        .dashboardSurface()
    }

    private var composerHeight: CGFloat {
        let rows = model.draft.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        return 16 + 18 * CGFloat(min(4, max(1, rows)))
    }

    private func successOutline(showUnlitBorder: Bool) -> some View {
        let lit = successGlow && !model.sendFailed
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
        return VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(DashboardTheme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("\(workspaceName(request.agent)) / \(kindName(request.agent.kind)) / \(request.agent.surfaceTitle.isEmpty ? request.agent.surfaceRef : request.agent.surfaceTitle)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if request.force {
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
                Button("取消 (Esc)") { model.confirmation = nil }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .keyboardShortcut(.cancelAction)
                Button(request.force && text != nil ? "回答として送信 (Enter)" : "送信 (Enter)") {
                    Task { await model.confirm(request) }
                }
                .buttonStyle(DashboardButtonStyle(primary: true))
            }
        }
        .padding(20)
        .frame(width: 490)
        .background(DashboardTheme.paper)
        .background {
            ConfirmationKeys(confirm: { Task { await model.confirm(request) } },
                             cancel: { model.confirmation = nil })
        }
    }

    private func focusComposer() {
        if model.canEdit && activeQuestion == nil && pending.isEmpty { focusRequest += 1 }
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

private struct AgentStatusLabel: View {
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
