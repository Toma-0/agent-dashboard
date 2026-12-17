import Foundation
import SwiftUI
import LocalAuthentication
import DashboardCore

/// 直接の組（アプリが Claude と Codex を子として動かす組）の画面用のモデル（186番 追記3）。
/// PairHub(sources: [DirectSource()]) だけを見る。
/// - 宛先（TargetKey）は覚えておかず、送る直前の最新の様子から取る（会話の ID が決まると、前の宛先は staleTarget になるため）
/// - 失敗は PairHubError のまま投げる（部品が description を出す）。送る本文は記録に残さない
@MainActor
final class DirectModel: ObservableObject {
    @Published private(set) var pairs: [PairState] = []
    @Published private(set) var sourceErrors: [PairOrigin: String] = [:]
    /// 選んでいる組の履歴（開いているあいだの分）
    @Published private(set) var messages: [PairMessage] = []
    private(set) var conversationOrder: [Int] = []
    @Published var selectedPairID: String?
    /// 選んでいる人の役の名前（a・b）。同じ種類が2人いても見分けられるよう、種類ではなく役で持つ（#27）
    @Published var selectedRole = "a"
    @Published var draft = ""
    @Published var composing = false
    @Published private(set) var sending = false
    @Published private(set) var feedback: String?
    @Published private(set) var failed = false
    /// 送れた回数（成功の演出に使う）
    @Published private(set) var sentLetters = 0
    /// 許可・拒否を押せたとき（弾ける演出に使う。#131）。許可と拒否は同じ演出・同じ数え方にする（許可をあおらない）
    @Published private(set) var decisionBurst: DecisionBurst?
    /// 判断のあとに、そのワークスペースの進み具合が進んだとき（「あなたの判断で進んだよ」の演出。#131）
    @Published private(set) var progressBurst: ProgressBurst?
    /// 今日の判断の数と、判断のあとに進んだ段階の数（今日の貢献カード。#131）
    @Published private(set) var today: DecisionTally = DirectModel.loadTally()
    /// 持ち主が判断してから、まだ進み具合が増えていないワークスペース（直前の進み具合を控える）
    private var awaitingProgress: [String: TaskProgress?] = [:]

    let watches = PullWatches()
    /// 工数（機能ごとの開発時間）。サイドバーの今月の時間と「工数」シートが見る
    let effort: EffortModel
    let hub: PairHub
    private var drafts: [String: String] = [:]

    init(hub: PairHub? = nil) {
        var factory = DirectSource.Factory.live
        factory.authenticateFullAccess = { target in
            let context = LAContext()
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
            let reason = "\(target.agent.rawValue)（\(target.role ?? "")）に今回の接続だけフルアクセスを許可します。"
            return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
        }
        factory.openPullWatchPairs = { [weak watches] in watches?.openPairIDs ?? [] }
        factory.pullWatchRequested = { [weak watches] in watches?.receive($0) }
        let effort = EffortModel()
        self.effort = effort
        self.hub = hub ?? PairHub(sources: [DirectSource(factory: factory, effortLog: effort.log)])
    }

    var selectedPair: PairState? { pairs.first { $0.id == selectedPairID } }

    func member(_ role: String, in pair: PairState? = nil) -> MemberState? {
        (pair ?? selectedPair)?.members.first { $0.target.role == role }
    }

    /// 選んでいる組の、古い順の要求（2人分）
    var pending: [PendingRequest] {
        (selectedPair?.members ?? []).flatMap(\.pending).sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    /// 選んでいる人に、今送れるか
    var canSend: Bool {
        guard !sending, let member = member(selectedRole) else { return false }
        return member.connection == .connected && member.pending.isEmpty
    }

    /// 閉じるときの確認に使う。表示中の下書きと、ほかの組に退避した下書きだけを見る（193番 必須2）
    var hasDraft: Bool {
        Self.filled(draft) || drafts.contains { $0.key != selectedPairID && Self.filled($0.value) }
    }

    private static func filled(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// その組の下書きの終わりに文を足す（変更のウィンドウの「AI に頼む」から）。送るのは持ち主が入力欄から（宛先を選び、確かめて送る）。
    /// 送っている・作っている途中は足さない（false）
    @discardableResult
    func appendDraft(_ text: String, pairId: String) -> Bool {
        guard !sending, !composing, pairs.contains(where: { $0.id == pairId }) else { return false }
        if selectedPairID == pairId {
            draft = (Self.filled(draft) ? draft + "\n\n" : "") + text
        } else {
            let saved = drafts[pairId] ?? ""
            // drafts は知らせない入れ物なので、閉じるときの確認（hasDraft）を見ている画面に知らせる
            objectWillChange.send()
            drafts[pairId] = (Self.filled(saved) ? saved + "\n\n" : "") + text
        }
        return true
    }

    // MARK: - 様子

    func poll() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func refresh() async {
        let snapshot = await hub.snapshot()
        guard !Task.isCancelled else { return }
        noticeProgress(snapshot.pairs)
        if pairs != snapshot.pairs { pairs = snapshot.pairs }
        if sourceErrors != snapshot.sourceErrors { sourceErrors = snapshot.sourceErrors }
        if let id = selectedPairID {
            if pairs.contains(where: { $0.id == id }) {
                let history = await hub.history(pairId: id)
                if selectedPairID == id, messages != history {
                    // 送達の確認を待つ間に返答が先に記録されることがある。
                    conversationOrder = history.indices.sorted {
                        (history[$0].date ?? .distantPast) < (history[$1].date ?? .distantPast)
                    }
                    messages = history
                }
            } else {
                select(nil)
            }
        }
    }

    /// 組を選ぶ（nil で直接の組の選択を外す）。下書きは組ごとに残す
    func select(_ pairId: String?) {
        guard pairId != selectedPairID else { return }
        // 退避は中身があるときだけ（空にした下書きを残さない。193番 必須2）
        if let current = selectedPairID { drafts[current] = Self.filled(draft) ? draft : nil }
        selectedPairID = pairId
        draft = pairId.flatMap { drafts[$0] } ?? ""
        conversationOrder = []
        messages = []
        clearFeedback()
        Task { await refresh() }
    }

    func clearFeedback() {
        feedback = nil
        failed = false
    }

    // MARK: - 組の管理（PairNameSheet・ワークスペースの操作のメニューから呼ぶ）

    /// 作る。作った組を選ぶ。plan は人数・種類・役の型・担当（PairNameSheet で選ぶ）。作った組の ID を返す
    @discardableResult
    /// select: 作ったワークスペースを選ぶか（PJM の計画から裏で作るときは選ばない）
    func create(name: String, folder: URL, plan: PairPlan, worktree: Bool, select: Bool = true) async throws -> String {
        let id = try await hub.createDirectPair(name: name, folder: folder, members: plan.members.map(\.kind), preset: plan.preset,
                                                duties: plan.preset == nil ? [] : plan.members.map(\.duty),
                                                accounts: plan.accounts, worktree: worktree, useEditor: plan.useEditor,
                                                defaultAccess: plan.defaultAccess)
        await refresh()
        if select { self.select(id) }
        return id
    }

    func rename(_ pairId: String, name: String) async throws {
        try await hub.renameDirectPair(pairId, name: name)
        await refresh()
    }

    /// 予定の命令をまとめて承認する（#132）。承認で人が判断したので、押した瞬間の演出も出す
    func approvePlan(_ target: TargetKey, _ commands: [String], _ seen: [String]) async throws {
        try await hub.approvePlan(target, commands: commands, seen: seen)
        if !commands.isEmpty { decided(pairId: target.pairId) }
        await refresh()
    }

    /// 「このワークスペースでは許可」（#130）。人の判断なので、押した瞬間の演出も出す
    func allowInWorkspace(_ key: RequestKey) async throws {
        try await hub.allowInWorkspace(key)
        sentLetters += 1
        decided(pairId: key.target.pairId)
        await refresh()
    }

    func removeWorkspaceRule(_ pairId: String, rule: String) {
        run { [self] in
            try await hub.removeWorkspaceRule(pairId, rule: rule)
            await refresh()
        }
    }

    func open(_ pairId: String) async throws {
        try await hub.openDirectPair(pairId)
        await refresh()
    }

    func close(_ pairId: String) async throws {
        try await hub.closeDirectPair(pairId)
        await refresh()
    }

    /// 一覧と保存から外す（会話は消さない）
    func remove(_ pairId: String) async throws {
        try await hub.removeDirectPair(pairId)
        watches.removePair(pairId)
        if selectedPairID == pairId {
            draft = ""   // 選択を外すときに退避し直さない（193番 必須2）
            select(nil)
        }
        drafts[pairId] = nil
        await refresh()
    }

    /// 失敗を feedback に出す形の呼び出し（メニューのように、投げ先が無い操作に使う）
    func run(_ body: @escaping () async throws -> Void) {
        Task {
            do { try await body(); clearFeedback() } catch { show(error) }
        }
    }

    // MARK: - 送る・答える

    /// 操作した時点の相手（組・人・宛先）を控え、最新の様子と比べて同じで、つながっていて要求が無いときだけ使う（193番 必須1）
    private func confirmedTarget(pairId: String, role: String, seen: TargetKey) async -> TargetKey? {
        await refresh()
        guard let latest = member(role, in: pairs.first { $0.id == pairId }), latest.target == seen,
              latest.connection == .connected, latest.pending.isEmpty else { return nil }
        return seen
    }

    /// 下書きを、選んでいる人に送る。宛先は押した時点の相手に固定する
    @discardableResult
    func send(_ text: String, to seen: TargetKey) async -> Bool {
        let pairId = seen.pairId
        guard !sending, Self.filled(text), selectedPairID == pairId, let role = seen.role, selectedRole == role else {
            return false
        }
        sending = true
        clearFeedback()
        defer { sending = false }
        guard let target = await confirmedTarget(pairId: pairId, role: role, seen: seen) else {
            show(PairHubError.staleTarget)
            return false
        }
        do {
            try await hub.send(text, to: target)
            // 送った組の下書きだけを消す（別の組へ移っていたら、その組の下書きは触らない）
            if selectedPairID == pairId {
                if draft == text { draft = "" }
            } else if drafts[pairId] == text {
                drafts[pairId] = nil
            }
            sentLetters += 1
            feedback = "送信しました"
            await refresh()
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// instruct の結果。uncertain は書き始めたあとの失敗などで、届いたかもしれない（送り直さない）
    enum InstructResult { case sent, notSent, uncertain }

    /// 届いていないと分かる送信の失敗（書く前に止まった・断られた・相手が変わった）。ほかの失敗は届いたかもしれない
    nonisolated static func knownNotSent(_ error: Error) -> Bool {
        guard let error = error as? PairHubError else { return false }
        return error == .staleTarget || error == .changedStatus
            || error == .failed(ConnectionError.writeFailed.description) || error == .failed(ConnectionError.rejected.description)
    }

    /// アプリから決まった文を、組の role の人に送る（計画の「[計画から]」の頼みなど）。下書きと選択は触らない。
    /// seen は押した時点の相手（組・人・世代・会話）。読み直して同じで、つながっていて要求が無いときだけ送る
    @discardableResult
    func instruct(_ text: String, to seen: TargetKey) async -> InstructResult {
        let pairId = seen.pairId
        guard !sending, Self.filled(text), let role = seen.role else { return .notSent }
        sending = true
        clearFeedback()
        defer { sending = false }
        await refresh()
        guard let latestPair = pairs.first(where: { $0.id == pairId }), let latest = member(role, in: latestPair),
              latest.target == seen, latest.connection == .connected, latest.pending.isEmpty else {
            show(PairHubError.staleTarget)
            return .notSent
        }
        let target = seen
        do {
            try await hub.send(text, to: target)
            sentLetters += 1
            feedback = "送信しました"
            await refresh()
            return .sent
        } catch {
            show(error)
            return Self.knownNotSent(error) ? .notSent : .uncertain
        }
    }

    /// 画像を、選んでいる組の role（a・b）の人に送る（会話の画像を相方に渡すときなど。195番）。下書きは触らない。
    /// text が空白だけなら「画像を送ります。」を添える
    @discardableResult
    func sendImages(_ paths: [String], text: String, to role: String) async -> Bool {
        guard !sending, !paths.isEmpty, let pairId = selectedPairID, let seen = member(role)?.target else { return false }
        sending = true
        clearFeedback()
        defer { sending = false }
        guard let target = await confirmedTarget(pairId: pairId, role: role, seen: seen) else {
            show(PairHubError.staleTarget)
            return false
        }
        do {
            try await hub.send(Self.filled(text) ? text : "画像を送ります。", attachments: paths, to: target)
            sentLetters += 1
            feedback = "画像を送信しました"
            await refresh()
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// 要求に答える（DirectRequestView から呼ぶ）
    func answer(_ key: RequestKey, _ answers: [String: [String]]) async throws {
        try await hub.answer(key, answers: answers)
        sentLetters += 1
        await refresh()
    }

    /// 許可・拒否（DirectRequestView から呼ぶ）
    func decide(_ key: RequestKey, _ allow: Bool) async throws {
        try await hub.decide(key, allow: allow)
        sentLetters += 1
        decided(pairId: key.target.pairId)
        await refresh()
    }

    func decideCurrent(_ request: PendingRequest, allow: Bool) async throws {
        try await hub.decideIfCurrent(request, allow: allow)
        sentLetters += 1
        decided(pairId: request.key.target.pairId)
        await refresh()
    }

    private static let decisionTallyKey = "decisionTally"

    /// 今日の数を読む（UserDefaults。読めなければ 0 から）
    nonisolated private static func loadTally() -> DecisionTally {
        UserDefaults.standard.data(forKey: decisionTallyKey).flatMap { try? JSONDecoder().decode(DecisionTally.self, from: $0) }
            ?? DecisionTally(day: "", count: 0)
    }

    private func saveTally(_ next: DecisionTally) {
        today = next
        if let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data, forKey: Self.decisionTallyKey) }
    }

    /// 持ち主が判断した（許可・拒否・予定の承認。どれも同じ1回）。弾ける演出を出し、そのワークスペースの今の進み具合を控える
    private func decided(pairId: String) {
        let next = Self.loadTally().adding(at: Date())
        saveTally(next)
        decisionBurst = DecisionBurst(today: next.count)
        if awaitingProgress[pairId] == nil {
            awaitingProgress[pairId] = .some(pairs.first { $0.id == pairId }?.progress)
        }
    }

    /// 判断したワークスペースの進み具合が増えたら、「あなたの判断で進んだよ」を出し、今日の進んだ段階に足す。
    /// 判断していないワークスペースが進んでも出さない（AI が勝手に進めた分を、持ち主の手柄にしない）
    private func noticeProgress(_ next: [PairState]) {
        for (pairId, before) in awaitingProgress {
            guard let pair = next.first(where: { $0.id == pairId }) else { awaitingProgress[pairId] = nil; continue }
            let steps = DecisionTally.advanced(from: before, to: pair.progress)
            guard steps > 0, let now = pair.progress else {
                // 進み具合が消えた・減った（AI が新しい作業を書き直した）ら、今の値を起点にし直す（前の作業の値で待ち続けない）
                if pair.progress != before { awaitingProgress[pairId] = .some(pair.progress) }
                continue
            }
            awaitingProgress[pairId] = nil
            saveTally(Self.loadTally().addingSteps(steps, at: Date()))
            progressBurst = ProgressBurst(pairName: pair.name, done: now.done, total: now.total)
        }
    }

    /// 作業を止める。宛先は押した時点の相手に固定し、最新でも同じつなぎのときだけ止める（193番 必須1）
    func interrupt(_ role: String) {
        guard let pairId = selectedPairID, let seen = member(role)?.target else { return }
        run { [self] in
            await refresh()
            guard let latest = member(role, in: pairs.first { $0.id == pairId }), latest.target == seen,
                  latest.connection == .connected else { throw PairHubError.staleTarget }
            try await hub.interrupt(seen)
        }
    }

    func setAccess(_ target: TargetKey, _ access: MemberAccess?) {
        run { [self] in
            guard selectedPairID == target.pairId, let role = target.role,
                  await confirmedTarget(pairId: target.pairId, role: role, seen: target) != nil else {
                throw PairHubError.staleTarget
            }
            try await hub.setDirectAccess(target, access: access)
            await refresh()
        }
    }

    /// モデルを変える（#135。nil は決まりに戻す）。宛先は押した時点の相手に固定し、最新でも同じつなぎのときだけ変える
    func setModel(_ role: String, model: String?) {
        guard let pairId = selectedPairID, let seen = member(role)?.target else { return }
        run { [self] in
            await refresh()
            guard let latest = member(role, in: pairs.first { $0.id == pairId }), latest.target == seen else {
                throw PairHubError.staleTarget
            }
            try await hub.setDirectModel(seen, model: model)
            await refresh()
        }
    }

    /// 会話をやり直す（会話の ID と会話欄・履歴を消して、新しい会話で始める）。宛先は押した時点の相手に固定し、最新でも同じつなぎのときだけ行う
    func resetConversation(_ role: String) {
        guard let pairId = selectedPairID, let seen = member(role)?.target else { return }
        run { [self] in
            await refresh()
            guard let latest = member(role, in: pairs.first { $0.id == pairId }), latest.target == seen else {
                throw PairHubError.staleTarget
            }
            try await hub.resetDirectConversation(seen)
            await refresh()
        }
    }

    /// つなぎ直す（切れた・起動に失敗した人がいるとき。組ごと開き直す）
    func reconnect() {
        guard let pairId = selectedPairID else { return }
        run { [self] in try await open(pairId) }
    }

    private func show(_ error: Error) {
        failed = true
        if let error = error as? PairHubError {
            feedback = error == .staleTarget ? "相手の状態が変わりました。もう一度送ってください。" : error.description
        } else {
            feedback = "送信できませんでした"
        }
    }
}

extension PairState {
    /// 画面に出す人の名前。同じ種類が2人いるときだけ「Claude（a）」のように役の名前を添える（#27。取り次ぎの名札と同じ形）。
    /// 担当があれば「Claude・PdM」のように添える
    func displayName(_ target: TargetKey) -> String {
        let duty = target.role.flatMap { role in
            members.first { $0.target.role == role && $0.target.agent == target.agent }?.duty
        }.map { "・\($0)" } ?? ""
        guard let role = target.role, members.filter({ $0.target.agent == target.agent }).count > 1 else {
            return kindName(target.agent) + duty
        }
        return "\(kindName(target.agent))（\(role)）" + duty
    }

    /// 同じ種類が2人以上いるか
    var hasRepeatedDirectKind: Bool {
        Set(members.map(\.target.agent)).count < members.count
    }
}

/// 許可・拒否を押せた1回（#131）。id で演出を1回ずつ出し直す
struct DecisionBurst: Equatable, Identifiable {
    let id = UUID()
    /// 今日押した数（この1回を含む）
    let today: Int
}

/// 判断のあとに進んだ1回（#131）
struct ProgressBurst: Equatable, Identifiable {
    let id = UUID()
    let pairName: String
    let done: Int
    let total: Int
    var reachedGoal: Bool { done == total }
}
