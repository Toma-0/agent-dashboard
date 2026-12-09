import Foundation
import SwiftUI
import DashboardCore

/// 直接の組（アプリが Claude と Codex を子として動かす組）の画面用のモデル（186番 追記3）。
/// cmux の組は今までどおり DashboardModel が扱う。こちらは PairHub(sources: [DirectSource()]) だけを見る。
/// - 宛先（TargetKey）は覚えておかず、送る直前の最新の様子から取る（会話の ID が決まると、前の宛先は staleTarget になるため）
/// - 失敗は PairHubError のまま投げる（部品が description を出す）。送る本文は記録に残さない
@MainActor
final class DirectModel: ObservableObject {
    @Published private(set) var pairs: [PairState] = []
    @Published private(set) var sourceErrors: [PairOrigin: String] = [:]
    /// 選んでいる組の履歴（開いているあいだの分）
    @Published private(set) var messages: [PairMessage] = []
    @Published var selectedPairID: String?
    @Published var selectedAgent: AgentKind = .claude
    @Published var draft = ""
    @Published var composing = false
    @Published private(set) var sending = false
    @Published private(set) var feedback: String?
    @Published private(set) var failed = false
    /// 送れた回数（成功の演出に使う）
    @Published private(set) var sentLetters = 0

    let hub: PairHub
    private var drafts: [String: String] = [:]

    init(hub: PairHub = PairHub(sources: [DirectSource()])) {
        self.hub = hub
    }

    var selectedPair: PairState? { pairs.first { $0.id == selectedPairID } }

    func member(_ kind: AgentKind, in pair: PairState? = nil) -> MemberState? {
        (pair ?? selectedPair)?.members.first { $0.target.agent == kind }
    }

    /// 選んでいる組の、古い順の要求（2人分）
    var pending: [PendingRequest] {
        (selectedPair?.members ?? []).flatMap(\.pending).sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    /// 選んでいる人に、今送れるか
    var canSend: Bool {
        guard !sending, let member = member(selectedAgent) else { return false }
        return member.connection == .connected && member.pending.isEmpty
    }

    /// 閉じるときの確認に使う。表示中の下書きと、ほかの組に退避した下書きだけを見る（193番 必須2）
    var hasDraft: Bool {
        Self.filled(draft) || drafts.contains { $0.key != selectedPairID && Self.filled($0.value) }
    }

    private static func filled(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        if pairs != snapshot.pairs { pairs = snapshot.pairs }
        if sourceErrors != snapshot.sourceErrors { sourceErrors = snapshot.sourceErrors }
        if let id = selectedPairID {
            if pairs.contains(where: { $0.id == id }) {
                let history = await hub.history(pairId: id)
                if selectedPairID == id, messages != history { messages = history }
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
        messages = []
        clearFeedback()
        Task { await refresh() }
    }

    func clearFeedback() {
        feedback = nil
        failed = false
    }

    // MARK: - 組の管理（PairNameSheet・PairManagementMenu から呼ぶ）

    /// 作る。作った組を選ぶ
    func create(name: String, folder: URL) async throws {
        let id = try await hub.createDirectPair(name: name, folder: folder)
        await refresh()
        select(id)
    }

    func rename(_ pairId: String, name: String) async throws {
        try await hub.renameDirectPair(pairId, name: name)
        await refresh()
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
    private func confirmedTarget(pairId: String, kind: AgentKind, seen: TargetKey) async -> TargetKey? {
        await refresh()
        guard let latest = member(kind, in: pairs.first { $0.id == pairId }), latest.target == seen,
              latest.connection == .connected, latest.pending.isEmpty else { return nil }
        return seen
    }

    /// 下書きを、選んでいる人に送る。宛先は押した時点の相手に固定する
    @discardableResult
    func send(_ text: String, to seen: TargetKey) async -> Bool {
        let pairId = seen.pairId
        guard !sending, Self.filled(text), selectedPairID == pairId, selectedAgent == seen.agent else {
            return false
        }
        sending = true
        clearFeedback()
        defer { sending = false }
        guard let target = await confirmedTarget(pairId: pairId, kind: seen.agent, seen: seen) else {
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

    /// 画像を、選んでいる組の kind の人に送る（会話の画像を相方に渡すときなど。195番）。下書きは触らない。
    /// text が空白だけなら「画像を送ります。」を添える
    @discardableResult
    func sendImages(_ paths: [String], text: String, to kind: AgentKind) async -> Bool {
        guard !sending, !paths.isEmpty, let pairId = selectedPairID, let seen = member(kind)?.target else { return false }
        sending = true
        clearFeedback()
        defer { sending = false }
        guard let target = await confirmedTarget(pairId: pairId, kind: kind, seen: seen) else {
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
        await refresh()
    }

    /// 作業を止める。宛先は押した時点の相手に固定し、最新でも同じつなぎのときだけ止める（193番 必須1）
    func interrupt(_ kind: AgentKind) {
        guard let pairId = selectedPairID, let seen = member(kind)?.target else { return }
        run { [self] in
            await refresh()
            guard let latest = member(kind, in: pairs.first { $0.id == pairId }), latest.target == seen,
                  latest.connection == .connected else { throw PairHubError.staleTarget }
            try await hub.interrupt(seen)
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
