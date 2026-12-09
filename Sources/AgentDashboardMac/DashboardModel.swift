import Foundation
import SwiftUI
import DashboardCore

enum DashboardKey: String, CaseIterable, Sendable {
    case up, down, left, right, enter, escape, tab

    var label: String {
        switch self {
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .enter: "Enter"
        case .escape: "Esc"
        case .tab: "Tab"
        }
    }

    var title: String {
        switch self {
        case .up: "上矢印"
        case .down: "下矢印"
        case .left: "左矢印"
        case .right: "右矢印"
        default: label
        }
    }

    var requiresConfirmation: Bool { self == .enter || self == .escape }
}

enum DashboardOperation: Sendable {
    case draft(String)
    case command(String)
    case key(DashboardKey)
}

struct SendRequest: Identifiable, Sendable {
    let id = UUID()
    let agent: Agent
    let operation: DashboardOperation
    let tailLines: Int
    let confirmedScreenTail: [String]

    init(agent: Agent, operation: DashboardOperation, tailLines: Int, screenTail: [String]? = nil) {
        self.agent = agent
        self.operation = operation
        self.tailLines = tailLines
        confirmedScreenTail = screenTail ?? agent.screenTail
    }

    var force: Bool { agent.status == .waiting && agent.waitingReason == .dialog }

    func matches(_ candidate: Agent) -> Bool {
        candidate.surfaceRef == agent.surfaceRef
            && candidate.surfaceId == agent.surfaceId
            && candidate.workspaceRef == agent.workspaceRef
            && candidate.workspaceId == agent.workspaceId
            && candidate.paneRef == agent.paneRef
            && candidate.tty == agent.tty
            && candidate.kind == agent.kind
    }
}

enum SendCheckError: Error {
    case missingDestination
    case changedStatus
    case changedQuestion
}

struct PaneQuestion: Identifiable, Sendable {
    struct Identity: Hashable, Sendable {
        let source: [String]
        let reason: WaitingReason
        let lines: [String]
    }

    struct Choice: Identifiable, Sendable {
        let id: Int
        let title: String
        let selected: Bool
    }

    let id: Identity
    let request: SendRequest
    let lines: [String]
    let choices: [Choice]
    let selection: Int?

    init?(agent: Agent, count: Int) {
        guard agent.kind != .watcher, agent.status == .waiting, let reason = agent.waitingReason else { return nil }
        let sections = agent.sections
        let lines = reason == .dialog && sections.isDialog ? sections.input : Array(sections.chat.suffix(8))
        self.lines = lines.isEmpty ? Array(agent.screenTail.suffix(8)) : lines
        let options = reason == .dialog && sections.isDialog ? Self.options(in: lines) : []
        let selected = options.indices.filter { options[$0].selected }
        let valid = options.map(\.id) == Array(1...max(1, options.count)) && selected.count == 1
        choices = valid ? options : []
        selection = valid ? selected.first : nil
        request = SendRequest(agent: agent, operation: .key(.enter), tailLines: count)
        id = Identity(source: [agent.workspaceRef, agent.workspaceId ?? "", agent.paneRef, agent.surfaceRef,
                               agent.tty, agent.kind.rawValue], reason: reason,
                      lines: reason == .dialog ? Self.normalized(self.lines) : self.lines)
    }

    private static let optionPattern = try! NSRegularExpression(pattern: #"^\s*([❯›])?\s*([1-9][0-9]*)\.\s+(\S.*)$"#)

    static func options(in lines: [String]) -> [Choice] {
        lines.compactMap { line in
            let ns = line as NSString
            guard let match = optionPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  let number = Int(ns.substring(with: match.range(at: 2))) else { return nil }
            return Choice(id: number, title: ns.substring(with: match.range(at: 3)), selected: match.range(at: 1).location != NSNotFound)
        }
    }

    static func normalized(_ lines: [String]) -> [String] {
        lines.map { $0.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"^[❯›]\s*(?=[1-9][0-9]*\.\s)"#, with: "", options: .regularExpression) }
    }
}

struct RecordAnswerDraft {
    var options: Set<Int> = []
    var custom = ""

    func answers(for question: InputRequest.Question) -> [String] {
        let written = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = question.options.indices.filter(options.contains).map { question.options[$0] }
        if question.multiSelect {
            return written.isEmpty ? selected : selected + [written]
        }
        return written.isEmpty ? Array(selected.prefix(1)) : [written]
    }

    mutating func choose(_ index: Int, multiple: Bool) {
        if multiple {
            if options.remove(index) == nil { options.insert(index) }
        } else {
            options = [index]
            custom = ""
        }
    }
}

@MainActor
final class DashboardModel: ObservableObject {
    typealias Collect = @Sendable (Int) throws -> [Agent]
    typealias Send = @Sendable (Agent, String, Bool) throws -> Void
    typealias SendKey = @Sendable (Agent, DashboardKey, Bool) throws -> Void
    typealias ReadScreen = @Sendable (String, Int) -> [String]?

    private struct PreviewUpdate {
        let request: SendRequest
        let started: ContinuousClock.Instant
        let count: Int
        let lines: [String]
        let sections: ScreenSections
    }

    @Published private(set) var agents: [Agent] = []
    @Published private(set) var loading = true
    @Published private(set) var collectionError: String?
    @Published private(set) var sending = false
    @Published private(set) var sendFeedback: String?
    @Published private(set) var sendFailed = false
    @Published private(set) var sentLetters = 0
    @Published var confirmation: SendRequest?
    @Published private(set) var rejectedReply: InputRequest?
    @Published private(set) var question: PaneQuestion?
    private var dismissedQuestions: Set<PaneQuestion.Identity> = []
    @Published private(set) var sendingKeys = false
    @Published private var recentPreviews: [String: PreviewUpdate] = [:]
    @Published var selection: String?
    @Published var draft = ""
    @Published var composing = false

    var requestedTailLines = 12
    private var snapshotTailLines = 12

    private let collect: Collect
    private let send: Send
    private let sendKey: SendKey
    private let readScreen: ReadScreen
    private var keyQueue: [SendRequest] = []
    private var pendingPreviewReads: [String: SendRequest] = [:]
    private var readingPreview = false
    private var collectionStarted: ContinuousClock.Instant?
    private var projectMarks: [String: String] = [:]
    private let symbols = ["●", "■", "▲", "◆", "★", "○", "□", "△", "◇", "☆", "◉", "◎", "▼", "▽", "✚", "✦"]

    init(
        collect: @escaping Collect = { try Collector.collect(tailLines: $0) },
        send: @escaping Send = { try Actions.sendMessage(to: $0, text: $1, force: $2) },
        sendKey: @escaping SendKey = { try Actions.sendKey(to: $0, key: $1.rawValue, force: $2) },
        readScreen: @escaping ReadScreen = { Collector.readScreen(surfaceRef: $0, lines: $1) }
    ) {
        self.collect = collect
        self.send = send
        self.sendKey = sendKey
        self.readScreen = readScreen
    }

    var target: Agent? {
        agents.first { $0.id == selection }
    }

    var previewAgents: [Agent] {
        guard let target else { return [] }
        let key = Self.workspaceKey(target)
        return agents.filter { Self.workspaceKey($0) == key }.sorted {
            ($0.kind.rawValue, $0.paneRef, $0.surfaceRef) < ($1.kind.rawValue, $1.paneRef, $1.surfaceRef)
        }
    }

    var canEdit: Bool {
        guard let target else { return false }
        return target.kind != .watcher && !sending
    }

    var canUseKeys: Bool { canEdit && !composing && confirmation == nil && question == nil }
    var canReview: Bool { canUseKeys && !sendingKeys }

    func preview(for agent: Agent) -> ScreenSections? {
        guard let preview = recentPreviews[agent.id], preview.request.matches(agent) else { return nil }
        return preview.sections
    }

    func mark(for agent: Agent) -> String {
        guard agent.kind != .watcher else { return "" }
        return projectMarks[Self.workspaceKey(agent)] ?? ""
    }

    func closeWorkspace(_ pair: Pair) async throws {
        guard !sending, !sendingKeys, collectionError == nil,
              let current = Pairs.group(agents).first(where: { $0.id == pair.id }),
              let id = current.members.first?.workspaceId, id == pair.id else {
            throw PairHubError.staleTarget
        }
        try await Task.detached(priority: .userInitiated) { try Actions.closeWorkspace(id) }.value
        await refresh()
    }

    func poll(showQuestions: Bool = true) async {
        while !Task.isCancelled {
            await refresh(showQuestions: showQuestions)
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh(showQuestions: Bool = false) async {
        let collect = self.collect
        let lines = requestedTailLines
        let started = ContinuousClock.now
        do {
            let snapshot = try await Task.detached(priority: .utility) { try collect(lines) }.value
            guard !Task.isCancelled else { return }
            snapshotTailLines = lines
            collectionStarted = started
            recentPreviews = recentPreviews.filter { _, preview in
                preview.started > started && snapshot.contains(where: preview.request.matches)
            }
            apply(snapshot)
            if collectionError != nil { collectionError = nil }
            if showQuestions { updateQuestions() }
        } catch {
            guard !Task.isCancelled else { return }
            let message = (error as? CmuxError)?.description ?? "一覧を取得できませんでした"
            if collectionError != message { collectionError = message }
        }
        if loading { loading = false }
    }

    private func apply(_ snapshot: [Agent]) {
        let previous = target
        let groups = Dictionary(grouping: snapshot, by: Self.workspaceKey)
        let order = snapshot.map(Self.workspaceKey).uniqued()
        let sorted = order.enumerated().sorted { first, second in
            let a = groups[first.element, default: []].map(Self.rank).min() ?? 3
            let b = groups[second.element, default: []].map(Self.rank).min() ?? 3
            return a == b ? first.offset < second.offset : a < b
        }
        let activeKeys = Set(snapshot.filter { $0.kind != .watcher }.map(Self.workspaceKey))
        projectMarks = projectMarks.filter { activeKeys.contains($0.key) }
        let free = symbols.filter { !projectMarks.values.contains($0) }
        for (key, mark) in zip(activeKeys.subtracting(projectMarks.keys).sorted(), free) {
            projectMarks[key] = mark
        }
        let ordered = sorted.flatMap { groups[$0.element, default: []] }
        if agents != ordered { agents = ordered }
        if let previous, !(target.map { SendRequest(agent: previous, operation: .key(.enter), tailLines: snapshotTailLines).matches($0) } ?? false) {
            selection = nil
        }
    }

    private static func workspaceKey(_ agent: Agent) -> String {
        agent.workspaceId ?? agent.workspaceRef
    }

    private static func rank(_ agent: Agent) -> Int {
        if agent.kind == .watcher { return 3 }
        switch agent.status {
        case .waiting: return 0
        case .running: return 1
        case .idle, .unknown:
            return (agent.watchedBy != nil || agent.monitors > 0) ? 3 : 2
        }
    }

    private func updateQuestions() {
        let pending = agents.compactMap { PaneQuestion(agent: $0, count: snapshotTailLines) }
        dismissedQuestions.formIntersection(Set(pending.map(\.id)))
        guard !sending, !sendingKeys, confirmation == nil, !composing, collectionError == nil else { return }
        if let question, pending.contains(where: { $0.id == question.id }) { return }
        let available = pending.filter { !dismissedQuestions.contains($0.id) }
        question = available.first { $0.request.agent.id == selection } ?? available.first
    }

    func dismissQuestion() {
        guard !sending, let question else { return }
        dismissedQuestions.insert(question.id)
        self.question = nil
        sendFeedback = nil
        updateQuestions()
    }

    func clearFeedback() {
        sendFeedback = nil
        sendFailed = false
    }

    func pairChoice(_ reply: InputRequest, pair: Pair) -> PaneQuestion? {
        guard reply.pairId == pair.id, reply.origin == .screenDialog,
              reply.questions.count == 1, let entry = reply.questions.first, !entry.multiSelect,
              let agent = pair.agent(reply.agent),
              let current = PaneQuestion(agent: agent, count: snapshotTailLines),
              current.choices.map(\.title) == entry.options, !current.choices.isEmpty else { return nil }
        return current
    }

    @discardableResult
    func sendPairReply(_ reply: InputRequest, pair: Pair, text: String? = nil, choice: Int? = nil) async -> Bool {
        guard !sending, !sendingKeys, !composing, confirmation == nil, collectionError == nil,
              reply.pairId == pair.id, pair.agent(reply.agent) != nil else { return false }
        rejectedReply = nil
        if let choice, let current = pairChoice(reply, pair: pair) {
            let before = sentLetters
            await answerQuestion(current, choice: choice, pairReply: reply)
            return sentLetters != before
        }
        guard reply.origin == .textQuestion, !reply.isChoice, let text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        sending = true
        clearFeedback()
        defer { sending = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try PairActions.send(text: text, pairId: reply.pairId, agent: reply.agent, replyTo: reply.id)
            }.value
            sentLetters += 1
            sendFeedback = "回答を送りました"
            return true
        } catch {
            rejectStaleReply(reply, error: error)
            showSendFailure(error)
            return false
        }
    }

    @discardableResult
    func sendRecordAnswer(_ answers: [[String]], reply: InputRequest, pair: Pair,
                          answer: @escaping @Sendable ([[String]], String, AgentKind, String) throws -> Void = {
                              try PairActions.answer($0, pairId: $1, agent: $2, replyTo: $3)
                          }) async -> Bool {
        guard !sending, !sendingKeys, !composing, confirmation == nil, collectionError == nil,
              reply.origin == .claudeRecord, reply.agent == .claude, reply.pairId == pair.id,
              pair.agent(reply.agent) != nil, !answers.isEmpty, answers.count == reply.questions.count,
              zip(reply.questions, answers).allSatisfy({ question, values in
                  !values.isEmpty && (question.multiSelect || values.count == 1)
                      && values.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
              }) else { return false }
        rejectedReply = nil
        sending = true
        clearFeedback()
        defer { sending = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try answer(answers, pair.id, reply.agent, reply.id)
            }.value
            sentLetters += 1
            sendFeedback = "回答を送りました"
            return true
        } catch {
            rejectStaleReply(reply, error: error)
            showSendFailure(error)
            return false
        }
    }

    func answerQuestion(_ question: PaneQuestion, text: String? = nil, choice: Int? = nil, pairReply: InputRequest? = nil) async {
        guard (pairReply != nil || self.question?.id == question.id), !sending, !sendingKeys, confirmation == nil, !composing,
              collectionError == nil else { return }
        let isDialog = question.id.reason == .dialog
        if isDialog {
            guard let choice, question.choices.indices.contains(choice) else { return }
        } else {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        }

        sending = true
        sendFeedback = nil
        defer { sending = false }
        do {
            let request = question.request
            let collect = self.collect
            let read = readScreen
            let send = self.send
            let sendKey = self.sendKey
            try await Task.detached(priority: .userInitiated) {
                func sendChoiceKey(_ key: DashboardKey, to agent: Agent) throws {
                    if let pairReply {
                        try PairActions.sendKey(key.rawValue, pairId: pairReply.pairId, agent: pairReply.agent,
                                                replyTo: pairReply.id)
                    } else {
                        try sendKey(agent, key, true)
                    }
                }
                let agents = try collect(request.tailLines)
                guard let current = agents.first(where: request.matches), current.kind != .watcher else {
                    throw SendCheckError.missingDestination
                }
                guard let latest = PaneQuestion(agent: current, count: request.tailLines), latest.id == question.id else {
                    throw SendCheckError.changedQuestion
                }
                if isDialog, let choice, let selected = latest.selection {
                    guard current.screenTail == request.confirmedScreenTail ||
                            PaneQuestion.normalized(current.screenTail) == PaneQuestion.normalized(request.confirmedScreenTail) else {
                        throw SendCheckError.changedQuestion
                    }
                    let step = selected < choice ? 1 : -1
                    var position = selected
                    while position != choice {
                        try sendChoiceKey(step == 1 ? .down : .up, to: current)
                        position += step
                        // Allow the terminal to redraw, then verify the same choices and expected position.
                        var verified = false
                        for _ in 0..<4 {
                            try await Task.sleep(for: .milliseconds(65))
                            guard let raw = read(current.surfaceRef, request.tailLines) else { break }
                            let sections = ScreenSections.parse(kind: current.kind, rawLines: raw)
                            let tail = raw.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                            guard sections.isDialog, PaneQuestion.normalized(sections.input) == question.id.lines,
                                  PaneQuestion.normalized(Array(tail.suffix(request.tailLines))) ==
                                    PaneQuestion.normalized(request.confirmedScreenTail) else {
                                throw SendCheckError.changedQuestion
                            }
                            let options = PaneQuestion.options(in: sections.input)
                            if options.indices.filter({ options[$0].selected }) == [position] {
                                verified = true
                                break
                            }
                        }
                        guard verified else { throw SendCheckError.changedQuestion }
                    }
                    try sendChoiceKey(.enter, to: current)
                } else if !isDialog, let text {
                    try send(current, text, false)
                } else {
                    throw SendCheckError.changedQuestion
                }
            }.value
            dismissedQuestions.insert(question.id)
            self.question = nil
            sendFailed = false
            sentLetters += 1
            sendFeedback = "回答を送りました"
            refreshPreview(request)
        } catch SendCheckError.changedQuestion {
            rejectedReply = pairReply
            sendFailed = true
            sendFeedback = "質問または選択位置が変わったため、送信を止めました。"
        } catch {
            if let pairReply { rejectStaleReply(pairReply, error: error) }
            showSendFailure(error)
        }
    }

    private func rejectStaleReply(_ reply: InputRequest, error: Error) {
        switch error {
        case PairActions.Failure.requestNoLongerPending, PairActions.Failure.pairNotFound,
             PairActions.Failure.agentNotFound, SendCheckError.missingDestination:
            rejectedReply = reply
        default: break
        }
    }

    func requestSend() {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            requestKey(.enter)
        } else {
            requestConfirmation(.draft(draft))
        }
    }

    func requestCommand(_ command: String) {
        requestConfirmation(.command(command))
    }

    private func requestConfirmation(_ operation: DashboardOperation) {
        guard canReview, let target else { return }
        let preview = recentPreviews[target.id].flatMap { $0.request.matches(target) ? $0 : nil }
        confirmation = SendRequest(agent: target, operation: operation, tailLines: preview?.count ?? snapshotTailLines,
                                   screenTail: preview?.lines)
        sendFeedback = nil
    }

    func requestKey(_ key: DashboardKey) {
        if key.requiresConfirmation {
            requestConfirmation(.key(key))
            return
        }
        guard canUseKeys, let target else { return }
        keyQueue.append(SendRequest(agent: target, operation: .key(key), tailLines: snapshotTailLines))
        guard !sendingKeys else { return }
        sendingKeys = true
        sendFeedback = nil
        Task { await drainKeys() }
    }

    private func drainKeys() async {
        defer { sendingKeys = false }
        let sendKey = self.sendKey
        while !keyQueue.isEmpty {
            let request = keyQueue.removeFirst()
            guard let current = target, request.matches(current),
                  case .key(let key) = request.operation else { continue }
            let currentRequiresForce = current.status == .waiting && current.waitingReason == .dialog
            guard currentRequiresForce == request.force else {
                keyQueue.removeAll()
                sendFailed = true
                sendFeedback = "宛先の入力待ち状態が変わりました。キーを確認してから送り直してください。"
                break
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try sendKey(current, key, request.force)
                }.value
                refreshPreview(request)
            } catch {
                keyQueue.removeAll()
                showSendFailure(error)
            }
        }
    }

    private func refreshPreview(_ request: SendRequest) {
        pendingPreviewReads[request.agent.id] = request
        guard !readingPreview else { return }
        readingPreview = true
        Task { await readPreviews() }
    }

    private func readPreviews() async {
        defer { readingPreview = false }
        let read = readScreen
        while let (id, request) = pendingPreviewReads.first {
            pendingPreviewReads.removeValue(forKey: id)
            let started = ContinuousClock.now
            let count = requestedTailLines
            let surfaceRef = request.agent.surfaceRef
            let rawLines = await Task.detached(priority: .userInitiated) { read(surfaceRef, count) }.value
            if let rawLines, (collectionStarted.map { $0 < started } ?? true),
               agents.contains(where: request.matches) {
                let lines = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                recentPreviews[id] = PreviewUpdate(
                    request: request, started: started, count: count, lines: Array(lines.suffix(count)),
                    sections: ScreenSections.parse(kind: request.agent.kind, rawLines: rawLines)
                )
            }
        }
    }

    func confirm(_ request: SendRequest) async {
        guard !sending, !sendingKeys, confirmation?.id == request.id, !composing,
              let target, request.matches(target) else {
            confirmation = nil
            return
        }
        if case .draft(let text) = request.operation, text != draft {
            confirmation = nil
            return
        }
        sending = true
        confirmation = nil
        sendFeedback = nil
        defer { sending = false }
        let collect = self.collect
        let send = self.send
        let sendKey = self.sendKey
        do {
            try await Task.detached(priority: .userInitiated) {
                let latest = try collect(request.tailLines)
                guard let current = latest.first(where: request.matches), current.kind != .watcher else {
                    throw SendCheckError.missingDestination
                }
                guard current.status == request.agent.status,
                      current.waitingReason == request.agent.waitingReason else {
                    throw SendCheckError.changedStatus
                }
                if request.force && current.screenTail != request.confirmedScreenTail {
                    throw SendCheckError.changedQuestion
                }
                switch request.operation {
                case .draft(let text), .command(let text):
                    try send(current, text, request.force)
                case .key(let key):
                    try sendKey(current, key, request.force)
                }
            }.value
            sendFailed = false
            switch request.operation {
            case .draft(let text):
                if draft == text { draft = "" }
                sentLetters += 1
                sendFeedback = "送信しました"
            case .command:
                sentLetters += 1
                sendFeedback = "送信しました"
            case .key(let key):
                if key == .enter { sentLetters += 1 }
                sendFeedback = "\(key.label) を送りました"
            }
            refreshPreview(request)
        } catch SendCheckError.missingDestination {
            sendFailed = true
            sendFeedback = "送信先が変わりました。行を選び直してください。"
        } catch SendCheckError.changedStatus {
            sendFailed = true
            sendFeedback = "宛先の状態が変わりました。送信内容をもう一度確認してください。"
        } catch SendCheckError.changedQuestion {
            sendFailed = true
            sendFeedback = "宛先の質問・確認画面が変わりました。送信内容をもう一度確認してください。"
        } catch {
            showSendFailure(error)
        }
    }

    private func showSendFailure(_ error: Error) {
        sendFailed = true
        sendFeedback = (error as? PairActions.Failure)?.description ?? (error as? CmuxError)?.description ?? "送信できませんでした"
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> Self {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
