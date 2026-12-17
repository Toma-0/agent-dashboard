import SwiftUI
import QuartzCore
import DashboardCore
import UniformTypeIdentifiers
import ImageIO

private let accent = DashboardTheme.blue

@main
struct AgentDashboardMacApp: App {
    @StateObject private var direct = DirectModel()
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
            DashboardView(direct: direct)
                .preferredColorScheme(.dark)
                .frame(minWidth: 870, minHeight: 470)
        }
        .defaultSize(width: 1100, height: 760)
        // ワークスペースで変えたファイルの一覧と差分（ChangesWindow.swift）。ワークスペースごとに1つ
        WindowGroup("変更", id: "changes", for: ChangesTarget.self) { $target in
            if let target {
                ChangesView(target: target, direct: direct)
                    .preferredColorScheme(.dark)
            }
        }
        .defaultSize(width: 1100, height: 720)
    }
}

struct DashboardView: View {
    /// 直接の組（186番 追記3）
    @ObservedObject var direct: DirectModel
    @State private var devicePair: PairState?
    @State private var watchPair: PairState?
    private enum DirectSheet: Identifiable {
        case create
        case createProject
        case createCoordinator
        case rename(PairState)
        var id: String {
            switch self {
            case .create: "create"
            case .createProject: "createProject"
            case .createCoordinator: "createCoordinator"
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
    /// 工数（機能ごとの開発時間を月ごとに）
    @State private var showingEffort = false
    /// 全体の予定から AI が作った計画
    @State private var showingRoadmap = false
    /// 計画の画面で開く計画（計画を作ったワークスペースの ID）。nil は選んでいるワークスペース
    @State private var roadmapPairID: String?
    /// 左の一覧で選んだプロジェクト。nil は、選んでいるワークスペースが入るもの
    @State private var chosenProject: ProjectSelection?
    /// プロジェクトの画面（路線図と判断）を出しているか。ワークスペースを選ぶと外す
    @State private var showingOverview = false
    /// 今あるルールのファイル
    @State private var showingRules = false
    /// AI・iOS・Kotlin・マダミスのニュース（毎朝集める）
    @State private var showingNews = false
    @StateObject private var news = NewsModel()
    @State private var showingMentionTasks = false
    @StateObject private var mentionTasks = MentionTasksModel()
    @State private var showingAccounts = false
    /// プロジェクトの分け方に使う、計画の控え（roadmaps.json）
    @StateObject private var roadmapRecords = RoadmapRecords()
    /// 歯車メニューの「アップデート」
    @StateObject private var appUpdate = AppUpdateModel()
    private struct ManagementConfirmation: Identifiable {
        let action: PairManagementAction
        let pair: PairState
        var id: String { pair.id }
    }
    /// 「つなぎ直す…」「一覧から外す…」の確かめ
    @State private var managementConfirmation: ManagementConfirmation?
    /// 持ち主の判断が要るものの一覧（直接のワークスペースをまたぐ）
    @State private var showingInbox = false
    @State private var dashboardBurstID: UUID?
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

    private func orderedMembers(_ pair: PairState) -> [MemberState] {
        pair.members.sorted { ($0.target.role ?? "~") < ($1.target.role ?? "~") }
    }

    @State private var successGlow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sidebarVisible = true
    @State private var teamConversation = true
    /// まとめ役のカードから開いたとき、選び直しのあとも担当の会話のままにする
    @State private var keepMemberFor: String?
    /// 「新しいプロジェクト」で作ったプロジェクトの場所（PdM・PJM のいるワークスペース）の ID。1行に1つ
    @AppStorage("projectHubs") private var projectHubsText = ""
    /// PJM の計画から作ろうとして作れなかったストーリー（計画の鍵｜番号）。アプリを開き直すまで作り直さない
    @State private var autoStartFailed: Set<String> = []
    /// 今このアプリが作っているストーリー（計画の鍵｜番号）。残った印を消すときに外す
    @State private var startingSteps: Set<String> = []
    /// 作れたが控えに書けなかったストーリー。印を消さない（二度作らない）
    @State private var heldMarkers: Set<String> = []
    /// 今ストーリーを頼んでいる係（計画の鍵｜番号）。同じストーリーを二重に頼まない
    @State private var instructing: Set<String> = []
    /// プロジェクトの PdM・PJM に「ここでは作業しない」の決まりを送れた（届いたか分からないも含む）もの（hub の ID｜役｜会話の ID）。
    /// 同じ会話には二度送らない。「履歴を消してやり直す」で会話が変わったら、新しい会話にまた送る
    @AppStorage("hubRulesSent") private var hubRulesSentText = ""
    /// 今その決まりを送ろうとしているもの（hub の ID｜役）
    @State private var sendingHubRules: Set<String> = []
    /// 送ったときに会話の ID がまだ無かったもの（hub の ID｜役 → 送ったつなぎの世代）。ID が来たら hubRulesSent に移す。
    /// 世代はこのアプリの中だけの番号なので、控えには書かない（開き直したら、ID が来ていない分は送り直す）
    @State private var hubRulesAwaitingID: [String: Int] = [:]
    /// ストーリーを頼み終えたが、控えから消せなかったもの（計画の鍵｜番号）。次は送らずに消すだけやり直す
    @State private var deliveredInstructions: Set<String> = []
    /// 新しいプロジェクトの作成画面のフォーム（取消しても次に開いたとき残す）
    @State private var projectKickoff = ProjectChat.Kickoff()
    /// プロジェクトなしのまとめ役のワークスペース（ProjectOverview と同じ控え）
    @AppStorage("unassignedCoordinatorWorkspace") private var unassignedCoordinator = ""

    private var conversationContent: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                pairList.frame(width: 230)
                Divider().overlay(DashboardTheme.line)
            }
            VStack(spacing: 0) {
                if showingOverview {
                    ProjectOverview(direct: direct, watches: direct.watches, project: currentProject,
                                    workspaceIDs: currentWorkspaceIDs,
                                    toggleSidebar: { sidebarVisible.toggle() },
                                    openWorkspace: { openWorkspace($0) },
                                    openQuestion: { pair, request in answer(pair, request) },
                                    openRoadmap: { id in roadmapPairID = id; showingRoadmap = true },
                                    openWatch: { watchPair = $0 },
                                    openMember: { id, role, draft in openMember(id, role: role, draft: draft) },
                                    createCoordinator: { directSheet = .createCoordinator })
                    if let closeError { Text(closeError).foregroundStyle(DashboardTheme.warning).padding(8) }
                    PullWatchHandoffs(direct: direct, watches: direct.watches)
                } else {
                    workspaceHeader
                    Divider().overlay(DashboardTheme.sky.opacity(0.35))
                    if let closeError { Text(closeError).foregroundStyle(DashboardTheme.warning).padding(8) }
                    PullWatchHandoffs(direct: direct, watches: direct.watches)
                    if let pair = direct.selectedPair {
                        directPairView(pair).id(pair.id)
                    } else {
                        VStack(spacing: 16) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 38, weight: .light)).foregroundStyle(DashboardTheme.blue)
                            Text("どの作業を始めますか？").font(.system(size: 24, weight: .semibold))
                            Text("右の一覧から選ぶか、ワークスペースを作成してください。")
                                .font(.system(size: 15)).foregroundStyle(DashboardTheme.muted)
                            Button { directSheet = .createProject } label: { Label("新しいプロジェクト", systemImage: "plus") }
                                .buttonStyle(DashboardButtonStyle(primary: true)).padding(.top, 6)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if sidebarVisible {
                Divider().overlay(DashboardTheme.line)
                workspaceColumn.frame(width: 250)
            }
        }
        .foregroundStyle(DashboardTheme.ink)
        .background(DashboardTheme.terminal)
    }

    // MARK: - プロジェクト（計画1つ）→ ワークスペース → AI

    private var grouping: (projects: [WorkspaceProject], unassigned: [String]) {
        WorkspaceProjects.group(direct.pairs, records: roadmapRecords.records, hubs: projectHubs)
    }

    /// 選んでいるワークスペースが入るまとまり
    private func selection(containing pairID: String?, in grouping: (projects: [WorkspaceProject], unassigned: [String])) -> ProjectSelection {
        guard let pairID, let project = grouping.projects.first(where: { $0.workspaceIDs.contains(pairID) }) else {
            return grouping.projects.isEmpty || grouping.unassigned.contains(pairID ?? "") ? .unassigned
                : .project(grouping.projects[0].id)
        }
        return .project(project.id)
    }

    /// 今見ているまとまり。選んだプロジェクトが消えていたら、選んでいるワークスペースが入るものにする
    private var activeSelection: ProjectSelection {
        let grouping = self.grouping
        if let chosenProject {
            switch chosenProject {
            case .unassigned: return .unassigned
            case .project(let id) where grouping.projects.contains(where: { $0.id == id }): return .project(id)
            case .project: break
            }
        }
        return selection(containing: direct.selectedPairID, in: grouping)
    }

    private var currentProject: WorkspaceProject? {
        guard case .project(let id) = activeSelection else { return nil }
        return grouping.projects.first { $0.id == id }
    }

    private var projectHubs: Set<String> { Set(projectHubsText.split(separator: "\n").map(String.init)) }

    private var currentWorkspaceIDs: [String] {
        currentProject?.workspaceIDs ?? grouping.unassigned
    }

    private func openWorkspace(_ id: String) {
        showingOverview = false
        selectDirect(id)
    }

    /// まとめ役のカードから: そのワークスペースの、その担当の会話を開く。draft は入力欄の終わりに足す
    /// justCreated: 作った直後（選び直しの知らせがまだ来ていない）
    private func openMember(_ id: String, role: String, draft: String?, justCreated: Bool = false) {
        guard !direct.composing, !direct.sending else { return }
        // 選び直しの知らせが来たときも担当の会話のままにする。来ないとき（同じワークスペース）は覚えない
        keepMemberFor = justCreated || direct.selectedPairID != id ? id : nil
        openWorkspace(id)
        teamConversation = false
        direct.selectedRole = role
        if let draft { direct.appendDraft(draft, pairId: id) }
        focusRequest += 1
    }

    /// 新しいプロジェクトの計画で、始められるストーリーのワークスペースを作り、実装係に頼む。
    /// 作る前に計画の控えへ印を書くので、同じストーリーを二度作らない
    @MainActor
    private func autoStartSteps() async {
        guard !direct.composing, !direct.sending else { return }
        await reconcileStartingMarkers()
        sendHubRules()
        resumePendingInstructions()
        for project in grouping.projects where project.isHub {
            guard let roadmap = project.roadmap else { continue }
            let key = RoadmapStore.key(pairId: project.planPairID, roadmap: roadmap)
            for step in WorkspaceProjects.startable(roadmap, record: roadmapRecords.records[key] ?? RoadmapStore.Record())
            where !autoStartFailed.contains("\(key)|\(step.number)") {
                guard !direct.composing, !direct.sending, currentFolder(hub: project.planPairID, key: key) != nil else { return }
                let claimed = try? await Task.detached(priority: .utility) { try RoadmapStore().claim(key, step: step.number) }.value
                guard claimed != nil else { await roadmapRecords.reload(); continue }
                startingSteps.insert("\(key)|\(step.number)")
                defer { startingSteps.remove("\(key)|\(step.number)") }
                // 待っている間に、プロジェクトが外された・PJM が計画を書き直したら作らない
                guard let folder = currentFolder(hub: project.planPairID, key: key), !direct.composing, !direct.sending else {
                    _ = try? await Task.detached(priority: .utility) { try RoadmapStore().unclaim(key, step: step.number) }.value
                    await roadmapRecords.reload()
                    return
                }
                do {
                    let plan = await stepPlan(hub: project.planPairID, preset: step.preset)
                    let id = try await direct.create(name: step.title, folder: URL(fileURLWithPath: folder),
                                                     plan: plan, worktree: false, select: false)
                    // 作ったワークスペースと「まだ頼んでいない」を控えに書く。書けるまで何度か試し、書けなければ印を残したまま（二度作らない）
                    var recorded = false
                    for _ in 0..<5 where !recorded {
                        recorded = (try? await Task.detached(priority: .utility) {
                            try RoadmapStore().update(key) { record in
                                record.workspaces[String(step.number)] = id
                                record.pendingInstructions = (record.pendingInstructions ?? [:]).merging([String(step.number): id]) { $1 }
                                return true
                            }
                        }.value) != nil
                        if !recorded { try? await Task.sleep(for: .seconds(1)) }
                    }
                    if !recorded { heldMarkers.insert("\(key)|\(step.number)") }
                    await roadmapRecords.reload()
                    resumeInstruction(key: key, step: step, workspace: id, roadmap: roadmap)
                } catch {
                    autoStartFailed.insert("\(key)|\(step.number)")
                    _ = try? await Task.detached(priority: .utility) { try RoadmapStore().unclaim(key, step: step.number) }.value
                    await roadmapRecords.reload()
                }
            }
        }
    }

    /// 新しいプロジェクトの PdM（b）・PJM（c）に、アプリから直接「ここでは作業せず計画だけ書く・ワークスペースの使い分け」を1回だけ送る。
    /// 作った直後も、前から動いているプロジェクトも同じ（古い決まりを持っている AI に上書きを伝える）。入力欄には入れない（持ち主が話すのは案内役だけ）
    private func sendHubRules() {
        let sent = Set(hubRulesSentText.split(separator: "\n").map(String.init))
        for hub in projectHubs {
            guard let pair = direct.pairs.first(where: { $0.id == hub }) else { continue }
            for (duty, role) in [("pdm", ProjectChat.summarizerRole), ("pjm", ProjectChat.plannerRole)] {
                // 決まりの文を変えたら版を上げる（前の版を受け取った人にも新しい文を送る）
                let mark = "\(hub)|\(role)|v\(ProjectChat.hubRuleVersion)"
                guard let member = pair.members.first(where: { $0.target.role == role }), !sendingHubRules.contains(mark) else { continue }
                if hubRulesAwaitingID[mark] == member.target.generation {
                    // 送ったつなぎのまま会話の ID が来たら、印を ID で控える
                    if let conversation = member.target.conversation {
                        recordHubRule(mark, "\(mark)|\(conversation)")
                        hubRulesAwaitingID[mark] = nil
                    }
                    continue
                }
                guard member.target.conversation.map({ !sent.contains("\(mark)|\($0)") }) ?? true,
                      let rule = ProjectChat.hubRule(duty: duty) else { continue }
                sendingHubRules.insert(mark)
                Task { @MainActor in
                    var receiver: TargetKey?
                    _ = await instructWhenReady(hub, text: rule, role: role, draftIfUnreachable: false, sent: { receiver = $0 })
                    // 送った相手（待っている間に変わった今の相手ではなく）の会話の ID を控える。まだ無ければそのつなぎの世代を覚えておき、
                    // 同じつなぎのまま ID が来たら控える（つなぎ直し・やり直しで世代が変わったら、新しい相手にまた送る）
                    if let receiver {
                        if let conversation = receiver.conversation {
                            recordHubRule(mark, "\(mark)|\(conversation)")
                        } else {
                            hubRulesAwaitingID[mark] = receiver.generation
                        }
                    }
                    sendingHubRules.remove(mark)
                }
            }
        }
    }

    /// その人（hub の ID｜役）の決まりを送った印を1つにする（前の会話・つなぎの印は外す。増え続けないように）
    private func recordHubRule(_ mark: String, _ entry: String) {
        let now = Set(hubRulesSentText.split(separator: "\n").map(String.init)).filter { !$0.hasPrefix(mark + "|") }.union([entry])
        hubRulesSentText = now.sorted().joined(separator: "\n")
    }

    /// 控えに「まだ頼んでいない」が残っているストーリー（アプリを開き直したときなど）を頼み直す
    private func resumePendingInstructions() {
        for project in grouping.projects where project.isHub {
            guard let roadmap = project.roadmap else { continue }
            let key = RoadmapStore.key(pairId: project.planPairID, roadmap: roadmap)
            for (number, id) in roadmapRecords.records[key]?.pendingInstructions ?? [:] {
                guard let step = roadmap.steps.first(where: { String($0.number) == number }) else { continue }
                resumeInstruction(key: key, step: step, workspace: id, roadmap: roadmap)
            }
        }
    }

    /// そのストーリーを頼む係を1つだけ動かす。頼めた（届いたか分からないときも）・入力欄に入れた・ワークスペースが無くなったら控えから消す。
    /// 送る前に「送り始めた」を控えに書く。それが残っていた（前に送っている途中で止まった）ときは送り直さず、入力欄に入れる（送るかは持ち主）。
    /// 頼み終えたのに控えから消せなかったときは、次は送らずに消すだけやり直す
    private func resumeInstruction(key: String, step: Roadmap.Step, workspace id: String, roadmap: Roadmap) {
        let mark = "\(key)|\(step.number)"
        guard !instructing.contains(mark) else { return }
        instructing.insert(mark)
        let number = step.number
        let delivered = deliveredInstructions.contains(mark)
        let uncertain = roadmapRecords.records[key]?.sendingInstructions?[String(number)] != nil
        Task { @MainActor in
            if !delivered {
                let text = RoadmapStore.workspaceDraft(roadmap, step)
                if uncertain {
                    await draftWhenPossible(id, text: text)
                } else {
                    await instructWhenReady(id, text: text, reserve: {
                        (try? await Task.detached(priority: .utility) {
                            try RoadmapStore().reserveInstruction(key, step: number, workspace: id)
                        }.value) != nil
                    }, release: {
                        _ = try? await Task.detached(priority: .utility) { try RoadmapStore().releaseInstruction(key, step: number) }.value
                    })
                }
                deliveredInstructions.insert(mark)
            }
            do {
                _ = try await Task.detached(priority: .utility) { try RoadmapStore().finishInstruction(key, step: number) }.value
                deliveredInstructions.remove(mark)
            } catch {}
            instructing.remove(mark)
            await roadmapRecords.reload()
        }
    }

    /// まだ hub で、計画がその鍵のままなら hub のフォルダ
    private func currentFolder(hub: String, key: String) -> String? {
        guard projectHubs.contains(hub), let pair = direct.pairs.first(where: { $0.id == hub }), let roadmap = pair.roadmap,
              RoadmapStore.key(pairId: hub, roadmap: roadmap) == key else { return nil }
        return pair.folder
    }

    /// アプリが途中で止まって残った「作っている途中」の印（このアプリで作っていない・10分より前）を消す
    @MainActor
    private func reconcileStartingMarkers() async {
        let now = Date()
        for (key, record) in roadmapRecords.records {
            for (step, value) in record.workspaces where RoadmapStore.isStarting(value) && !startingSteps.contains("\(key)|\(step)")
                && !heldMarkers.contains("\(key)|\(step)") {
                guard let number = Int(step), now.timeIntervalSince(RoadmapStore.startedAt(value) ?? .distantPast) > 600 else { continue }
                _ = try? await Task.detached(priority: .utility) { try RoadmapStore().unclaim(key, step: number) }.value
            }
        }
    }

    /// PJM が作るストーリーのワークスペースの人（PdM・PJM が決めた型の、プロジェクトにいる PdM・PJM を除いた役。a がいちばん上流の役）。
    /// 型の勧める種類がこの Mac に無ければ、ある種類にする。任せられない種類がいれば、決まりは「聞く」
    @MainActor
    private func stepPlan(hub: String, preset stepPreset: String? = nil) async -> PairPlan {
        // プロジェクト（hub）で持ち主が選んだ決まり（任せる・聞く）をそのまま使う。分からなければ「聞く」
        let hubAccess = direct.pairs.first { $0.id == hub }?.members.compactMap(\.defaultAccess).first ?? .ask
        let (installed, delegation) = await Task.detached(priority: .utility) { () -> (Set<AgentKind>, Set<AgentKind>) in
            let kinds = Onboarding.installedKinds()
            let supports = DirectSource.Factory.live.supportsDelegation
            return (kinds, kinds.filter { supports($0) })
        }.value
        // PdM・PJM が決めた役の型（無い・読めない型なら「開発」）から、プロジェクトにいる PdM・PJM を除いた役を上流から
        // ストーリーに型が書いてあればそれ（調べものは research など）、無ければプロジェクトの型
        let chosen = stepPreset ?? direct.pairs.first { $0.id == hub }?.projectPreset
        let presets = await Task.detached(priority: .utility) { RolePresets.load().presets }.value
        let preset = presets.first { $0.id == chosen } ?? presets.first { $0.id == "development" }
            ?? RolePresets.builtIn[0]
        var plan = PairPlan()
        plan.preset = preset.id
        plan.members = ProjectChat.stepRoles(preset).map { role in
            let recommended = role.recommendedKind
            let kind = installed.contains(recommended) ? recommended
                : [AgentKind.claude, .codex].first { installed.contains($0) && role.allows($0) } ?? recommended
            return PairPlan.Member(kind: kind, duty: role.id)
        }
        plan.defaultAccess = hubAccess
        if hubAccess == .delegated && !plan.members.allSatisfy({ delegation.contains($0.kind) }) { plan.defaultAccess = .ask }
        return plan
    }

    /// 作ったワークスペースの a（ストーリーのワークスペースはいちばん上流の役、プロジェクトの場所は案内役）がつながったら、文を送る。1分待ってもつながらなければ入力欄に入れておく（送るのは持ち主）。
    /// role: 送る相手の役（ふつうは a）。draftIfUnreachable が false なら、1分でつながらなくても入力欄には入れずにやめる（false を返す。次の見回りでまた試す）。
    /// reserve: 送る直前に呼ぶ（「送り始めた」を控えに書く）。false なら送らずに入力欄へ。release: 送れていないと分かったときに呼ぶ。
    /// sent: 送れた（届いたか分からないも含む）とき、送った相手（送る前に確かめたつなぎ・会話）で呼ぶ。
    /// 送れた・届いたか分からない・入力欄に入れたら true
    @MainActor
    @discardableResult
    private func instructWhenReady(_ pairId: String, text: String, role: String = "a", draftIfUnreachable: Bool = true,
                                   reserve: (() async -> Bool)? = nil, release: (() async -> Void)? = nil,
                                   sent: ((TargetKey) -> Void)? = nil) async -> Bool {
        for _ in 0..<30 {
            if let pair = direct.pairs.first(where: { $0.id == pairId }),
               let member = pair.members.first(where: { $0.target.role == role }),
               member.connection == .connected, member.pending.isEmpty, !direct.sending {
                if let reserve, !(await reserve()) { break }
                // 届いたか分からないときも二度は送らない
                if await direct.instruct(text, to: member.target) != .notSent { sent?(member.target); return true }
                await release?()
            }
            try? await Task.sleep(for: .seconds(2))
        }
        guard draftIfUnreachable else { return false }
        return await draftWhenPossible(pairId, text: text)
    }

    /// 送っている・書いている途中は入れられないので、入るまで待って入力欄に入れる（ストーリーの文をなくさない）。ワークスペースが無くなったらやめる（false）
    @MainActor
    @discardableResult
    private func draftWhenPossible(_ pairId: String, text: String) async -> Bool {
        while direct.pairs.contains(where: { $0.id == pairId }) {
            if direct.appendDraft(text, pairId: pairId) { return true }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }

    /// 判断のカードから: そのワークスペースの、その人の質問を開く（判断待ちの一覧と同じ）
    private func answer(_ pair: PairState, _ request: PendingRequest) {
        showingOverview = false
        selectDirect(pair.id)
        if let role = request.key.target.role { direct.selectedRole = role }
        dismissedDirectQuestions.remove(request.key)
        openDirectQuestion = request.key
    }

    private func pendingCount(in ids: [String]) -> Int {
        direct.pairs.filter { ids.contains($0.id) }.reduce(0) { sum, pair in sum + pair.members.reduce(0) { $0 + $1.pending.count } }
    }

    /// 右の列: 見ているまとまりのワークスペースを「対応待ち・作業中・待機」に分ける。選んでいるワークスペースは AI メンバーまで出す
    private var workspaceColumn: some View {
        // プロジェクトの PdM・PJM の場所（hub）はワークスペースの一覧に出さない（まとめ役のカードから話す）
        let pairs = currentWorkspaceIDs.filter { !projectHubs.contains($0) }.compactMap { id in direct.pairs.first { $0.id == id } }
        let waiting = pairs.filter { $0.members.contains { !$0.pending.isEmpty } }
        let running = pairs.filter { pair in !waiting.contains { $0.id == pair.id }
            && pair.members.contains { $0.connection == .connected && $0.status == .running } }
        let rest = pairs.filter { pair in !waiting.contains { $0.id == pair.id } && !running.contains { $0.id == pair.id } }
        return VStack(alignment: .leading, spacing: 6) {
            Text("ワークスペース").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 6)
            if let error = direct.sourceErrors[.direct] {
                Text(error).font(.caption).foregroundStyle(DashboardTheme.warning)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    workspaceGroup("対応待ち", waiting)
                    workspaceGroup("作業中", running)
                    workspaceGroup("待機", rest)
                    if pairs.isEmpty {
                        Text("ワークスペースはまだありません。").font(.caption).foregroundStyle(DashboardTheme.muted).padding(6)
                    }
                }
            }
        }
        .font(.system(size: 14))
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 12)
        .background(DashboardTheme.canvas)
    }

    @ViewBuilder
    private func workspaceGroup(_ title: String, _ pairs: [PairState]) -> some View {
        if !pairs.isEmpty {
            Text("\(title) · \(pairs.count)").font(.system(size: 12)).foregroundStyle(DashboardTheme.muted)
                .padding(.horizontal, 6).padding(.top, 6)
            ForEach(pairs) { pair in
                workspaceRow(pair)
                if pair.id == direct.selectedPairID && !showingOverview {
                    memberLines(pair)
                }
            }
        }
    }

    /// 選んでいるワークスペースの AI メンバー。押すとその人の会話へ
    private func memberLines(_ pair: PairState) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(orderedMembers(pair), id: \.target) { member in
                Button { selectMember(member.target.role ?? "") } label: {
                    HStack(spacing: 6) {
                        Text(pair.displayName(member.target)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(PendingRequest.waitingLabel(for: member.pending)
                             ?? (member.connection == .connected ? (member.status == .running ? "作業中" : "待機") : "未接続"))
                            .foregroundStyle(member.pending.isEmpty ? DashboardTheme.muted : DashboardTheme.pink)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 10).frame(height: 24).contentShape(Rectangle())
                }
                .disabled(direct.composing || direct.sending)
            }
        }
        .padding(.leading, 14)
    }

    private var workspaceHeader: some View {
        HStack(spacing: 14) {
            Button { sidebarVisible.toggle() } label: {
                Image(systemName: "sidebar.left").font(.system(size: 17)).frame(width: 24, height: 28)
            }
            .buttonStyle(.plain).help("一覧の表示を切り替える")
            .accessibilityLabel("ワークスペース一覧の表示を切り替える")
            if let pair = direct.selectedPair {
                if let project = currentProject {
                    Button { showingOverview = true } label: {
                        Label(project.title, systemImage: "chevron.left").lineLimit(1)
                    }
                    .help("プロジェクトの路線図と判断に戻る")
                    .frame(maxWidth: 180)
                }
                Text(pair.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    .help(pair.folder ?? pair.name)
                Spacer(minLength: 4)
                if !sidebarVisible {
                    Button { showingInbox = true } label: {
                        Label("判断待ち \(pendingCount)", systemImage: "tray")
                    }
                }
                Button {
                    guard let folder = pair.folder else { return }
                    openWindow(id: "changes", value: ChangesTarget(pairID: pair.id, name: pair.name, folder: folder,
                                                                  baseCommit: pair.baseCommit, useEditor: pair.useEditor))
                } label: {
                    Label(pair.useEditor ? "コードエディタ" : "変更", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .disabled(pair.folder == nil)
                DeliverablesButton(pair: pair, messages: direct.messages,
                                   open: { openedImage = ConversationImageSelection(image: $0, pairID: pair.id) },
                                   openFile: { openedFile = DeliverableFileSelection(file: $0, folder: pair.folder) })
                Menu {
                    workspaceMenuItems(pair)
                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("ワークスペースの操作")
            } else {
                Text("Agent Dashboard").font(.headline)
                Spacer()
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 18).frame(height: 52)
        .background {
            LinearGradient(colors: [DashboardTheme.marine, DashboardTheme.terminalHeader, DashboardTheme.surface],
                           startPoint: .leading, endPoint: .trailing)
            Canvas { context, size in
                var traces = Path()
                for y in stride(from: CGFloat(2), to: size.height, by: 4) {
                    traces.move(to: CGPoint(x: 0, y: y))
                    traces.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(traces, with: .color(DashboardTheme.sky.opacity(0.06)), lineWidth: 1)
            }
            .allowsHitTesting(false)
        }
    }

    var body: some View {
        conversationContent
        .disabled(activeDirectQuestion != nil || directReview != nil)
        .accessibilityHidden(activeDirectQuestion != nil || directReview != nil)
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
        .onChange(of: direct.decisionBurst?.id) { _, id in
            if !showingInbox { dashboardBurstID = id }
        }
        .overlay {
            if let dashboardBurstID {
                // 文と数は出さず、紙飛行機が飛んでいく（ユーザーさん 2026-12-10）
                DecisionBurstOverlay()
                    .id(dashboardBurstID)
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
        .onChange(of: direct.selectedPairID) { _, id in
            // ほかの所（判断待ちの一覧・計画の「開く」など）から選んだら、そのワークスペースが入るまとまりを見せる
            // 「プロジェクトなし」は控えに残さない。計画の控えが後から読めたら、そのプロジェクトに入る
            if let id, !currentWorkspaceIDs.contains(id) {
                let found = selection(containing: id, in: grouping)
                chosenProject = found == .unassigned ? nil : found
            }
            if id != nil { showingOverview = false }
            openedImage = nil
            openedFile = nil
            teamConversation = keepMemberFor != id
            keepMemberFor = nil
            if direct.member(direct.selectedRole) == nil {
                direct.selectedRole = direct.selectedPair?.members.first?.target.role ?? "a"
            }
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
            case .createProject:
                PairNameSheet(startsProject: true, kickoff: $projectKickoff) { name, folder, plan, worktree in
                    guard let folder else { throw PairHubError.failed("フォルダを選んでください") }
                    let id = try await direct.create(name: name, folder: folder, plan: plan, worktree: worktree)
                    // PJM がいるときだけプロジェクトの場所にする（いなければふつうのワークスペースとして一覧に出す）
                    let duties = plan.preset == nil ? [] : plan.members.map(\.duty)
                    guard ProjectChat.role("pjm", in: duties) != nil else { openWorkspace(id); return }
                    projectHubsText = (projectHubs.union([id])).sorted().joined(separator: "\n")
                    // 案内役（a）との1対1を開き、やりたいことを案内役に送る（書いたのは持ち主。つながるまで待ち、だめなら入力欄に）
                    let presets = await Task.detached(priority: .userInitiated) { RolePresets.load().presets }.value
                    let text = projectKickoff.text(presets: presets)
                    projectKickoff = ProjectChat.Kickoff()
                    openMember(id, role: ProjectChat.guideRole, draft: nil, justCreated: true)
                    Task { await instructWhenReady(id, text: text) }
                }
            case .createCoordinator:
                PairNameSheet(initialName: "まとめ役", startsCoordinator: true) { name, folder, plan, worktree in
                    guard let folder else { throw PairHubError.failed("フォルダを選んでください") }
                    let id = try await direct.create(name: name, folder: folder, plan: plan, worktree: worktree)
                    unassignedCoordinator = id
                    if plan.preset != nil, let role = ProjectChat.role("pjm", in: plan.members.map(\.duty)) {
                        openMember(id, role: role, draft: nil, justCreated: true)
                    } else {
                        openWorkspace(id)
                    }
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
        .sheet(isPresented: $showingEffort) {
            EffortSheet(effort: direct.effort)
        }
        .sheet(isPresented: $showingRules) {
            RulesSheet(folders: Array(NSOrderedSet(array: currentWorkspaceIDs.compactMap { id in
                direct.pairs.first { $0.id == id }?.folder })).compactMap { $0 as? String })
        }
        .sheet(isPresented: $showingAccounts) {
            AccountsSheet(changed: {})
        }
        .sheet(isPresented: $showingNews) {
            NewsSheet(news: news)
        }
        .sheet(isPresented: $showingMentionTasks) {
            MentionTasksSheet(tasks: mentionTasks)
        }
        .task { await news.poll() }
        .task { await mentionTasks.poll() }
        .task { await roadmapRecords.poll() }
        .task {
            // PJM の計画から、始められるストーリーのワークスペースを作る（新しいプロジェクトだけ。持ち主の決め: OK なしで PJM が作る）
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await autoStartSteps()
            }
        }
        .alert("「\(managementConfirmation?.pair.name ?? "")」\(managementConfirmation?.action == .remove ? "を一覧から外しますか？" : "をつなぎ直しますか？")",
               isPresented: Binding(get: { managementConfirmation != nil }, set: { if !$0 { managementConfirmation = nil } }),
               presenting: managementConfirmation) { confirmation in
            Button("取消", role: .cancel) {}
            Button(confirmation.action == .remove ? "一覧から外す" : "つなぎ直す", role: .destructive) {
                manage(confirmation.action, confirmation.pair)
            }
        } message: { _ in Text("ワークスペースの接続を終了します。会話の記録は残ります。") }
        .sheet(isPresented: $showingRoadmap, onDismiss: {
            roadmapPairID = nil
            Task { await roadmapRecords.reload() }
        }) {
            RoadmapSheet(direct: direct, pairID: roadmapPairID ?? direct.selectedPairID, open: { openWorkspace($0) })
        }
        .task { await direct.effort.poll() }
        .sheet(isPresented: $showingInbox, onDismiss: { showNextQuestion() }) {
            HumanInboxSheet(direct: direct) { pair, request in
                selectDirect(pair.id)
                if let role = request.key.target.role { direct.selectedRole = role }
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
        .task { await appUpdate.onLaunch() }
        .overlay {
            if let review = directReview {
                ZStack {
                    DashboardTheme.canvas.opacity(0.68).ignoresSafeArea()
                    confirmationPanel(title: "この文章を送信しますか？", destination: "\(review.name) / \(review.recipient)",
                                      text: review.text, cancel: {
                        guard directReview?.id == review.id else { return }
                        directReview = nil
                        focusComposer()
                    }) {
                        guard directReview?.id == review.id else { return }
                        directReview = nil
                        Task {
                            await direct.send(review.text, to: review.target)
                            focusComposer()
                        }
                    }
                    .id(review.id)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DashboardTheme.line))
                }
            }
        }
    }

    /// 下書きが残っているか（閉じるときの確認）
    private var hasDraft: Bool { direct.hasDraft }

    /// 直接の組を選ぶ
    private func selectDirect(_ id: String?) {
        guard let id else { return }
        direct.select(id)
    }

    private var pendingCount: Int {
        direct.pairs.reduce(0) { sum, pair in sum + pair.members.reduce(0) { $0 + $1.pending.count } }
    }

    /// 左の一覧: プロジェクト（計画1つ）と「プロジェクトなし」、ぜんぶのプロジェクトにまたがるもの、残りの利用枠、設定
    private var pairList: some View {
        let grouping = self.grouping
        let active = activeSelection
        return VStack(alignment: .leading, spacing: 6) {
            Button { directSheet = .createProject } label: {
                Label("新しいプロジェクト", systemImage: "square.and.pencil")
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .foregroundStyle(DashboardTheme.sky)
                    .background(DashboardTheme.blueTint.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DashboardTheme.sky.opacity(0.4)))
            }
            .disabled(direct.composing || direct.sending)
            sectionTitle("プロジェクト")
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(grouping.projects) { project in
                        projectRow(title: project.title, count: pendingCount(in: project.workspaceIDs),
                                   progress: (project.doneCount, project.stepCount),
                                   selected: active == .project(project.id)) {
                            chosenProject = .project(project.id)
                            showingOverview = true
                        }
                    }
                    if !grouping.unassigned.isEmpty || grouping.projects.isEmpty {
                        projectRow(title: "プロジェクトなし", count: pendingCount(in: grouping.unassigned), progress: nil,
                                   selected: active == .unassigned) {
                            chosenProject = .unassigned
                            showingOverview = true
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
            Divider().padding(.vertical, 4)
            sectionTitle("ぜんぶのプロジェクト")
            Button { showingInbox = true } label: {
                HStack {
                    Label("判断待ち", systemImage: "tray")
                    Spacer()
                    if pendingCount > 0 {
                        Text("\(pendingCount)").monospacedDigit().foregroundStyle(DashboardTheme.pink)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(DashboardTheme.pink.opacity(0.14), in: Capsule())
                    }
                }.padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
            }
            sidebarButton("作業表", "checklist") { showingWorkBoard = true }
            sidebarButton("工数", "clock") { showingEffort = true }
            sidebarButton("ルール", "book.closed") { showingRules = true }
            NewsSidebarButton(news: news) { showingNews = true }
            MentionTasksSidebarButton(tasks: mentionTasks) { showingMentionTasks = true }
            Spacer(minLength: 0)
            Divider()
            RemainingLimits(pairs: direct.pairs)
                .padding(.horizontal, 8).padding(.vertical, 4)
            Divider()
            HStack {
                Menu {
                    Button("ワークスペースだけ作る…") { directSheet = .create }
                        .disabled(direct.composing || direct.sending)
                    Divider()
                    Button("準備") { showingOnboarding = true }
                    Button("アカウント…") { showingAccounts = true }
                    Button(appUpdate.menuTitle) { appUpdate.start() }
                    Divider()
                    ForEach(Feedback.Kind.allCases, id: \.self) { kind in
                        Button(kind == .problem ? "問題報告" : "要望") {
                            feedbackKind = kind
                            showingFeedback = true
                        }
                    }
                } label: {
                    Image(systemName: "gearshape").font(.system(size: 15))
                        .overlay(alignment: .topTrailing) {
                            if appUpdate.hasNews { Circle().fill(DashboardTheme.pink).frame(width: 6, height: 6).offset(x: 2, y: -2) }
                        }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("設定")
                Spacer()
            }
            .font(.system(size: 13)).padding(.horizontal, 10).frame(height: 32)
        }
        .font(.system(size: 14))
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 12)
        .background(DashboardTheme.canvas)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DashboardTheme.muted).padding(.horizontal, 12).padding(.top, 6)
    }

    private func sidebarButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading).contentShape(Rectangle())
        }
    }

    /// プロジェクトの行。名前（計画の名前）・判断待ちの数・計画の進み具合
    private func projectRow(title: String, count: Int, progress: (done: Int, total: Int)?, selected: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: title).lineLimit(1).font(.system(size: 14, weight: selected ? .semibold : .regular))
                    Spacer(minLength: 0)
                    if count > 0 { Text("\(count)").monospacedDigit().foregroundStyle(DashboardTheme.pink) }
                }
                if let progress {
                    WorkspaceProgressBar(done: progress.done, total: progress.total, compact: true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DashboardTheme.blueTint.opacity(selected ? 0.8 : 0), in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(DashboardTheme.sky).frame(width: 3)
                        .padding(.vertical, 10).shadow(color: DashboardTheme.sky.opacity(0.8), radius: 4)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(direct.sending || direct.composing)
    }

    /// ワークスペースの操作（ヘッダーの「⋯」と、右の一覧の右クリックで同じ中身）
    @ViewBuilder
    private func workspaceMenuItems(_ pair: PairState) -> some View {
        let active = pair.members.contains { $0.connection == .connected || $0.connection == .connecting }
        if pair.capabilities.contains(.manage) {
            Button("名前を変更") { manage(.rename, pair) }
            if active {
                Button("つなぎ直す…") { managementConfirmation = ManagementConfirmation(action: .open, pair: pair) }
            } else {
                Button("開く") { manage(.open, pair) }
            }
            if pair.preset == "fix" { Button("PR 監視") { watchPair = pair } }
            Button("仮想端末") { devicePair = pair }
        }
        Button("残りの作業") {
            openWorkspace(pair.id)
            showingIssues = true
        }
        .disabled(direct.sending || direct.composing)
        if !pair.workspaceRules.isEmpty {
            Menu("許可した種類 \(pair.workspaceRules.count)") {
                ForEach(pair.workspaceRules, id: \.self) { rule in
                    Button(rule + " を外す") { direct.removeWorkspaceRule(pair.id, rule: rule) }
                }
            }
        }
        if pair.capabilities.contains(.manage) {
            Divider()
            Button("一覧から外す…") { managementConfirmation = ManagementConfirmation(action: .remove, pair: pair) }
            if active {
                Button("ワークスペースを閉じる…") {
                    closeError = nil
                    workspaceToClose = .direct(pair)
                }.disabled(closingWorkspace || direct.sending || direct.composing)
            }
        }
    }

    private func workspaceRow(_ pair: PairState) -> some View {
        let pending = pair.members.flatMap(\.pending)
        let waiting = PendingRequest.waitingLabel(for: pending)
        let running = pair.members.filter { $0.connection == .connected && $0.status == .running }.count
        let active = pair.members.contains { $0.connection == .connected || $0.connection == .connecting }
        let selected = pair.id == direct.selectedPairID
        return Button { openWorkspace(pair.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(pair.name).lineLimit(1).font(.system(size: 14, weight: selected ? .semibold : .regular))
                    Spacer(minLength: 0)
                    EffortMonthBadge(effort: direct.effort, pairID: pair.id) { showingEffort = true }
                    if !pending.isEmpty { Text("\(pending.count)").foregroundStyle(DashboardTheme.pink) }
                }
                let cats = HStack(spacing: 6) {
                    ForEach([AgentKind.claude, .codex], id: \.self) { kind in
                        let members = pair.members.filter { $0.target.agent == kind }
                        if !members.isEmpty {
                            HStack(spacing: -11) {
                                ForEach(members, id: \.target) { member in
                                    let connected = member.connection == .connected
                                    PaneCat(kind: kind, status: connected ? member.status : .unknown)
                                        .opacity(connected ? 1 : 0.45)
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(kindName(kind)) \(members.count)人")
                        }
                    }
                }
                let status = Text(waiting ?? (!active ? "未接続" : running > 0 ? "\(running)人が作業中" : "\(pair.members.count)人 · 待機中"))
                    .foregroundStyle(waiting == nil ? DashboardTheme.muted : DashboardTheme.pink)
                    .font(.system(size: 12))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        cats
                        Spacer(minLength: 0)
                        status.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        cats
                        status.fixedSize(horizontal: false, vertical: true)
                    }
                }
                if waiting == nil, let progress = pair.progress {
                    WorkspaceProgressBar(done: progress.done, total: progress.total, compact: true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DashboardTheme.blueTint.opacity(selected ? 0.8 : 0), in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(DashboardTheme.sky).frame(width: 3)
                        .padding(.vertical, 10).shadow(color: DashboardTheme.sky.opacity(0.8), radius: 4)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(direct.sending || direct.composing)
        .contextMenu { workspaceMenuItems(pair) }
    }

    private func selectMember(_ role: String) {
        guard !direct.composing, !direct.sending, !role.isEmpty else { return }
        teamConversation = false
        direct.selectedRole = role
        focusRequest += 1
    }

    /// 吹き出しの「返信」: 宛先をその発言をした担当にして、本文を引用（> ）で入力欄に足す
    private func replyTo(_ message: PairMessage, in pair: PairState) {
        guard !direct.composing, !direct.sending, direct.selectedPairID == pair.id,
              case .agent(let kind) = message.from, let role = message.fromRole,
              direct.member(role)?.target.agent == kind else { return }
        let quote = message.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + $0 }.joined(separator: "\n")
        let written = !direct.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        direct.draft = (written ? direct.draft + "\n\n" : "") + quote + "\n\n"
        if teamConversation {
            direct.selectedRole = role
            focusRequest += 1
        } else {
            selectMember(role)
        }
    }

    private func memberTabs(_ pair: PairState, compact: Bool) -> some View {
        HStack(spacing: 7) {
            ForEach(orderedMembers(pair), id: \.target) { member in
                let role = member.target.role ?? ""
                let chosen = !teamConversation && direct.selectedRole == role
                let name = pair.displayName(member.target)
                let tint = member.pending.isEmpty
                    ? (member.target.agent == .claude ? DashboardTheme.violet : DashboardTheme.sky)
                    : DashboardTheme.pink
                Button { selectMember(role) } label: {
                    HStack(spacing: 7) {
                        PaneCat(kind: member.target.agent, status: member.status)
                        Text(compact && !chosen ? role : name).lineLimit(1)
                        if !member.pending.isEmpty {
                            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(DashboardTheme.pink)
                        }
                    }
                    .font(.system(size: 13, weight: chosen ? .semibold : .regular))
                    .padding(.horizontal, 11).frame(height: 35)
                    .foregroundStyle(chosen ? DashboardTheme.ink : DashboardTheme.muted)
                    .background(tint.opacity(chosen ? 0.14 : 0), in: Capsule())
                    .overlay {
                        if chosen {
                            Capsule().strokeBorder(tint.opacity(0.85))
                                .shadow(color: tint.opacity(0.6), radius: 4)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).help(name).accessibilityLabel(name)
                .accessibilityAddTraits(chosen ? .isSelected : [])
                .disabled(role.isEmpty)
            }
        }.fixedSize()
    }

    private func memberBar(_ pair: PairState) -> some View {
        let showingTeam = teamConversation
        return HStack(spacing: 10) {
            Button {
                teamConversation = true
            } label: {
                Label("全体", systemImage: "bubble.left.and.bubble.right")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 35)
                    .foregroundStyle(showingTeam ? DashboardTheme.sky : DashboardTheme.muted)
                    .background(DashboardTheme.sky.opacity(showingTeam ? 0.13 : 0), in: Capsule())
                    .overlay(Capsule().strokeBorder(DashboardTheme.sky.opacity(showingTeam ? 0.8 : 0)))
                    .contentShape(Capsule())
            }
            .fixedSize().buttonStyle(.plain)
            .accessibilityAddTraits(showingTeam ? .isSelected : [])
            .disabled(direct.composing || direct.sending)
            // 幅の試算で AppKit のメニューを作り直さない。狭いときだけ実体を置く。
            GeometryReader { space in
                let compactWidth = CGFloat(pair.members.count * 74 + (showingTeam ? 0 : 152)
                    + pair.members.filter { !$0.pending.isEmpty }.count * 22)
                HStack(spacing: 0) {
                    if space.size.width < compactWidth {
                        Menu {
                            ForEach(orderedMembers(pair), id: \.target) { member in
                                Button(pair.displayName(member.target)) { selectMember(member.target.role ?? "") }
                            }
                        } label: {
                            Text(showingTeam ? "担当別の会話" : direct.member(direct.selectedRole).map { pair.displayName($0.target) } ?? "担当を選択")
                                .lineLimit(1)
                        }.menuStyle(.borderlessButton)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            memberTabs(pair, compact: false)
                            memberTabs(pair, compact: true)
                        }
                    }
                }.frame(width: space.size.width, height: space.size.height, alignment: .leading)
            }
            .disabled(direct.composing || direct.sending)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 16).frame(height: 48)
    }

    private func directPairView(_ pair: PairState) -> some View {
        VStack(spacing: 0) {
            memberBar(pair).background(DashboardTheme.paper)
            if let member = direct.member(direct.selectedRole) {
                HStack(spacing: 12) {
                    if teamConversation {
                        Text(pair.displayName(member.target)).lineLimit(1)
                            .foregroundStyle(DashboardTheme.muted).help("送信先の状態と操作")
                    }
                    if let waiting = PendingRequest.waitingLabel(for: member.pending) {
                        Text(waiting).foregroundStyle(DashboardTheme.pink)
                    } else {
                        switch member.connection {
                        case .connected: AgentStatusLabel(kind: member.target.agent, state: member.status)
                        case .connecting: Text("接続中")
                        case .failed(let reason), .disconnected(let reason):
                            Text(reason).foregroundStyle(DashboardTheme.warning).lineLimit(1).help(reason)
                        }
                    }
                    if let progress = member.progress {
                        TaskProgressRing(done: progress.done, total: progress.total)
                    }
                    Spacer(minLength: 0)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ActivityDetails(hub: direct.hub, member: member)
                            memberControls(pair, member: member)
                        }.buttonStyle(.borderless).frame(height: 32)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .defaultScrollAnchor(.trailing)
                    .id(member.target)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 22).padding(.bottom, 6)
                .background(DashboardTheme.paper)
                Divider().overlay(DashboardTheme.line)
                FocusedConversation(pair: pair, member: teamConversation ? nil : member, messages: direct.messages,
                                    conversationOrder: direct.conversationOrder,
                                    openImage: { openedImage = ConversationImageSelection(image: $0, pairID: pair.id) },
                                    openFile: { openedFile = DeliverableFileSelection(file: $0, folder: pair.folder) },
                                    reply: { replyTo($0, in: pair) })
                    // 全体の会話でもワークスペースごとに作り直す。使い回すと、番号を ID にした行の中身が
                    // 切り替えで全部入れ替わり、LazyVStack の配置が収束せずに固まることがあった（v0.2.3）
                    .id(teamConversation ? AnyHashable(pair.id) : AnyHashable(member.target))
            } else {
                Spacer()
            }
            let pending = direct.pending
            if !pending.isEmpty && !direct.composing {
                GeometryReader { space in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            Button("判断待ち \(pending.count) 件") { showingInbox = true }
                                .buttonStyle(DashboardButtonStyle(primary: false))
                            ForEach(pair.members, id: \.target) { member in
                                if let request = pending.first(where: { $0.key.target == member.target }) {
                                    Button {
                                        openDirectQuestion = request.key
                                    } label: {
                                        Text(pair.displayName(member.target) + " · " +
                                             (PendingRequest.waitingLabel(for: [request]) ?? "確認待ち"))
                                    }.buttonStyle(DashboardButtonStyle(primary: false))
                                }
                            }
                        }.frame(minWidth: space.size.width, alignment: .center)
                    }
                }
                .frame(height: 30)
                .padding(.horizontal, 16).padding(.vertical, teamConversation ? 4 : 16)
            }
            if pending.isEmpty || direct.composing || teamConversation {
                composer.frame(maxWidth: 790).padding(.horizontal, 22).padding(.vertical, 14)
            }
        }
        .sheet(item: $openedImage) { selection in
            ConversationImageSheet(selection: selection, model: direct)
        }
        .sheet(item: $openedFile) { selection in
            DeliverableHTMLSheet(selection: selection)
        }
    }

    @ViewBuilder private func memberControls(_ pair: PairState, member: MemberState) -> some View {
        let role = member.target.role ?? ""
        let name = pair.displayName(member.target)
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
        MemberAccessMenu(member: member, name: name, choose: direct.setAccess)
        MemberModelMenu(member: member, name: name) { direct.setModel(role, model: $0) }
        MemberHistoryButton(kind: member.target.agent, messages: direct.messages, target: member.target,
                            title: name, sameKind: pair.hasRepeatedDirectKind)
        MemberResetButton(member: member, name: name) { direct.resetConversation(role) }
        // AI が見せた予定の命令を、まとめて承認する（#132）
        PlanButton(member: member, title: name, approve: direct.approvePlan)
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
        case .open:
            direct.run { try await direct.open(pair.id) }
        case .remove: direct.run { try await direct.remove(pair.id) }
        }
    }

    private func showNextQuestion() {
        guard workspaceToClose == nil, !closingWorkspace, directReview == nil, !direct.composing, !direct.sending else { return }
        guard !showingInbox, openDirectQuestion == nil else { return }
        if let next = direct.pending.first(where: { request in
            if case .permission = request.kind { return false }
            return !dismissedDirectQuestions.contains(request.key) &&
                direct.pending.first(where: { $0.key.target.agent == request.key.target.agent
                    && $0.key.target.role == request.key.target.role })?.key == request.key
        }) {
            openDirectQuestion = next.key
        }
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
        let enabled = member?.connection == .connected && !direct.sending && directReview == nil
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
        return VStack(alignment: .leading, spacing: 8) {
            Composer(text: draft, composing: composing, enabled: enabled,
                     focusRequest: focusRequest, onSubmit: review, onKey: { _ in })
                .frame(height: 20 + 21 * CGFloat(min(4, max(1, rows))))
                .overlay(alignment: .topLeading) {
                    if draft.wrappedValue.isEmpty && !composing.wrappedValue {
                        Text(member?.connection != .connected ? "つながっていません" : "メッセージを入力")
                            .font(.system(size: 16)).foregroundStyle(DashboardTheme.muted).padding(.leading, 12).padding(.top, 8)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            HStack(spacing: 12) {
                if let member, let directPair {
                    let recipient = Label(directPair.displayName(member.target), systemImage: "paperplane")
                        .font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .foregroundStyle(member.target.agent == .claude ? DashboardTheme.violet : DashboardTheme.sky)
                    if teamConversation {
                        Menu {
                            ForEach(orderedMembers(directPair), id: \.target) { candidate in
                                if let role = candidate.target.role {
                                    Button {
                                        guard direct.selectedPairID == directPair.id,
                                              direct.member(role)?.target == candidate.target,
                                              !direct.sending, !direct.composing else { return }
                                        direct.selectedRole = role
                                        focusRequest += 1
                                    } label: {
                                        let name = directPair.displayName(candidate.target)
                                        if role == direct.selectedRole { Label(name, systemImage: "checkmark") }
                                        else { Text(name) }
                                    }
                                }
                            }
                        } label: {
                            Label("宛先 · \(directPair.displayName(member.target))", systemImage: "paperplane")
                                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .disabled(direct.sending || direct.composing)
                        .help("このメッセージを送る担当を1人選ぶ")
                    } else {
                        recipient
                    }
                }
                Spacer()
                if let feedback {
                    Text(feedback).font(.callout).foregroundStyle(failed ? DashboardTheme.warning : DashboardTheme.muted)
                        .lineLimit(2).help(feedback)
                } else {
                    Text("Enter で確認 · Shift+Enter で改行").font(.caption).foregroundStyle(DashboardTheme.muted)
                        .lineLimit(1).layoutPriority(-1)
                }
                Button(action: review) {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        .frame(width: 32, height: 32)
                        .foregroundStyle(canReview ? DashboardTheme.canvas : DashboardTheme.muted)
                        .background(canReview ? DashboardTheme.sky : DashboardTheme.blueTint, in: Circle())
                }
                .buttonStyle(.plain).disabled(!canReview)
                .help("送信内容を確認").accessibilityLabel("送信内容を確認")
            }
            .padding(.leading, 10).padding(.trailing, 4)
        }
        .padding(9)
        .background(DashboardTheme.surface, in: RoundedRectangle(cornerRadius: 19))
        .overlay { successOutline(showUnlitBorder: true) }
    }

    private func successOutline(showUnlitBorder: Bool) -> some View {
        let lit = successGlow && !direct.failed
        return RoundedRectangle(cornerRadius: 19)
            .strokeBorder(lit ? DashboardTheme.sky : showUnlitBorder ? DashboardTheme.blue.opacity(0.58) : .clear,
                          lineWidth: lit ? 2 : 1)
            .shadow(color: lit && !reduceMotion ? DashboardTheme.sky.opacity(0.72) : .clear, radius: 5)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: lit)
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
                Flight(reduceMotion: reduceMotion)
                    .frame(width: 286, height: 46)
                    .accessibilityHidden(true)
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

    // 送信待ちの間も、会話画面のレイアウトを毎コマ更新しない。
    private struct Flight: NSViewRepresentable {
        let reduceMotion: Bool

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            let track = CALayer()
            view.layer = track
            view.wantsLayer = true
            let sky = NSColor(DashboardTheme.sky)
            for index in 0..<13 {
                let progress = CGFloat(index) / 12
                let dot = CALayer()
                dot.frame = CGRect(x: 13 + 258 * progress, y: 5 + 27 * progress, width: 5, height: 2)
                dot.cornerRadius = 1
                dot.backgroundColor = sky.cgColor
                dot.opacity = 0.35
                track.addSublayer(dot)
            }
            let plane = CALayer()
            let symbol = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: nil)
            let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
                .applying(.init(paletteColors: [sky]))
            plane.contents = symbol?.withSymbolConfiguration(config)
            plane.contentsGravity = .resizeAspect
            plane.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
            plane.position = CGPoint(x: 143, y: 23)
            plane.setAffineTransform(CGAffineTransform(rotationAngle: -26 * .pi / 180))
            plane.shadowColor = sky.cgColor
            plane.shadowOpacity = 0.75
            plane.shadowRadius = 7
            plane.shadowOffset = .zero
            track.addSublayer(plane)
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            guard let plane = view.layer?.sublayers?.last else { return }
            if reduceMotion {
                plane.removeAnimation(forKey: "flight")
            } else if plane.animation(forKey: "flight") == nil {
                let flight = CABasicAnimation(keyPath: "position")
                flight.fromValue = CGPoint(x: 14, y: 11)
                flight.toValue = CGPoint(x: 272, y: 34)
                flight.duration = 1.35
                flight.repeatCount = .infinity
                plane.add(flight, forKey: "flight")
            }
        }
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
