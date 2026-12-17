import Foundation

/// プロジェクト = 全体の予定から作った計画1つ（Roadmap）。計画を作ったワークスペースと、計画のストーリーから作ったワークスペースが入る。
/// - 計画は計画を作ったワークスペースの PairState.roadmap、ストーリーから作ったワークスペースは RoadmapStore の控え（Record.workspaces）から見る
/// - どの計画にも入らないワークスペースは「プロジェクトなし」
/// - ここは様子から組み立てるだけで、ファイルは読み書きしない
public struct WorkspaceProject: Identifiable, Equatable, Sendable {
    /// 計画だけのプロジェクトは RoadmapStore の鍵（計画を作ったワークスペースの ID｜始めた時刻）。
    /// 「新しいプロジェクト」で作ったもの（PdM・PJM のいるプロジェクトの場所 = hub）は、その場所の ID（計画ができても変わらない）
    public let id: String
    /// 計画を持つ（持つことになる）ワークスペース。hub のときは hub
    public let planPairID: String
    /// 計画。hub で PJM がまだ書いていなければ nil
    public let roadmap: Roadmap?
    /// 一覧に出す名前（計画の名前。計画が無ければ hub の名前）
    public let title: String
    /// 「新しいプロジェクト」で作った（PdM・PJM はワークスペースの一覧に出さず、計画のワークスペースは PJM が作る）
    public let isHub: Bool
    /// ストーリーの番号 → そのストーリーから作ったワークスペースの ID（一覧にあるものだけ）
    public let stepWorkspaces: [Int: String]
    /// 入るワークスペースの ID。計画を作ったワークスペースが先、あとはストーリーの番号の順。重ならない
    public let workspaceIDs: [String]

    public init(id: String, planPairID: String, roadmap: Roadmap?, title: String? = nil, isHub: Bool = false,
                stepWorkspaces: [Int: String], workspaceIDs: [String]) {
        self.id = id
        self.planPairID = planPairID
        self.roadmap = roadmap
        self.title = title ?? roadmap?.title ?? ""
        self.isHub = isHub
        self.stepWorkspaces = stepWorkspaces
        self.workspaceIDs = workspaceIDs
    }

    public var doneCount: Int { roadmap?.doneCount ?? 0 }
    public var stepCount: Int { roadmap?.steps.count ?? 0 }
}

public enum WorkspaceProjects {
    /// ワークスペースをプロジェクトに分ける。プロジェクトは一覧の順（計画を作ったワークスペースの並び）。
    /// 1つのワークスペースは、先に出てきたプロジェクトにだけ入る。unassigned は「プロジェクトなし」の ID（一覧の順）。
    /// hubs は「新しいプロジェクト」で作った場所の ID。計画がまだ無くてもプロジェクトになる
    public static func group(_ pairs: [PairState], records: [String: RoadmapStore.Record], hubs: Set<String> = [])
        -> (projects: [WorkspaceProject], unassigned: [String]) {
        group(workspaces: pairs.map { ($0.id, $0.roadmap) }, records: records, hubs: hubs,
              names: Dictionary(pairs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }))
    }

    /// group の中身（試しから呼べるよう、ID と計画だけを受ける）
    public static func group(workspaces: [(id: String, roadmap: Roadmap?)], records: [String: RoadmapStore.Record],
                             hubs: Set<String> = [], names: [String: String] = [:])
        -> (projects: [WorkspaceProject], unassigned: [String]) {
        let existing = Set(workspaces.map(\.id))
        var taken = Set<String>()
        var projects: [WorkspaceProject] = []
        for workspace in workspaces {
            guard !taken.contains(workspace.id) else { continue }
            let isHub = hubs.contains(workspace.id)
            guard let roadmap = workspace.roadmap else {
                if isHub {
                    taken.insert(workspace.id)
                    projects.append(WorkspaceProject(id: workspace.id, planPairID: workspace.id, roadmap: nil,
                                                     title: names[workspace.id] ?? "", isHub: true,
                                                     stepWorkspaces: [:], workspaceIDs: [workspace.id]))
                }
                continue
            }
            let key = RoadmapStore.key(pairId: workspace.id, roadmap: roadmap)
            let record = records[key] ?? RoadmapStore.Record()
            var stepWorkspaces: [Int: String] = [:]
            for step in roadmap.steps {
                if let id = record.workspace(for: step.number), existing.contains(id) { stepWorkspaces[step.number] = id }
            }
            var ids = [workspace.id]
            taken.insert(workspace.id)
            for step in roadmap.steps {
                guard let id = stepWorkspaces[step.number], !taken.contains(id) else { continue }
                ids.append(id)
                taken.insert(id)
            }
            projects.append(WorkspaceProject(id: isHub ? workspace.id : key, planPairID: workspace.id, roadmap: roadmap,
                                             isHub: isHub, stepWorkspaces: stepWorkspaces, workspaceIDs: ids))
        }
        return (projects, workspaces.map(\.id).filter { !taken.contains($0) })
    }

    /// PJM が自分で作るワークスペース（hub のプロジェクトだけ）: 前のストーリー（路線図と同じ。依存が無ければ1つ上）が済んだ・
    /// 持ち主の担当・済んでいない・まだ作っていない（作っている途中の印も含む）ストーリー
    public static func startable(_ roadmap: Roadmap, record: RoadmapStore.Record) -> [Roadmap.Step] {
        let done = Set(roadmap.steps.filter(\.done).map(\.number))
        return roadmap.steps.filter { step in
            step.owner == nil && !step.done && record.workspace(for: step.number) == nil
                && predecessors(of: step).allSatisfy { done.contains($0) }
        }
    }

    /// 路線図で、そのストーリーが前のどれから続くか。依存が書いてあればそれ、無ければ1つ上のストーリー（計画は上から順に進むので）
    public static func predecessors(of step: Roadmap.Step) -> [Int] {
        if !step.depends.isEmpty { return step.depends }
        return step.number > 1 ? [step.number - 1] : []
    }

    /// 路線図の線（列）。同時に進められるストーリー（前のストーリーからの段が同じもの）は別の列に並べる。
    /// 段 = 前のストーリーの段のいちばん大きいもの + 1。同じ段のストーリーは番号の順に 0, 1, 2… の列
    public static func lanes(_ roadmap: Roadmap) -> [Int: Int] {
        var level: [Int: Int] = [:]
        for step in roadmap.steps {
            level[step.number] = (predecessors(of: step).compactMap { level[$0] }.max() ?? -1) + 1
        }
        var used: [Int: Int] = [:]
        var lanes: [Int: Int] = [:]
        for step in roadmap.steps {
            let l = level[step.number] ?? 0
            lanes[step.number] = used[l, default: 0]
            used[l, default: 0] += 1
        }
        return lanes
    }
}

/// プロジェクトの話し相手（まとめ役）。やりたいことは PdM がまとめ、計画は PJM が立てて持つ
public enum ProjectChat {
    /// 計画ができるまでは PdM、できたら計画の持ち主の PJM
    public static func partnerDuty(hasPlan: Bool) -> String { hasPlan ? "PJM" : "PdM" }

    /// 話し相手の役（a・b…）。その担当がいなければ nil
    public static func partnerRole(_ members: [(role: String, duty: String?)], hasPlan: Bool) -> String? {
        let duty = partnerDuty(hasPlan: hasPlan)
        return members.first { $0.duty == duty }?.role
    }

    /// 作るときの担当の並び（型の役の ID）から、その担当の役（a・b…）を出す。役は並び順で a から付く。いなければ nil
    public static func role(_ duty: String, in duties: [String?]) -> String? {
        guard let index = duties.firstIndex(of: duty), index < MemberRole.allCases.count else { return nil }
        return MemberRole.allCases[index].rawValue
    }

    /// プロジェクトなしのまとめ役として作るワークスペースの担当（PJM ＋ ワークスペースは2人からなので PdM。上流からの順）
    public static let coordinatorDuties = ["pdm", "pjm"]

    /// 新しいプロジェクトの場所（hub）の担当（上流からの順）: a = 案内役（型の担当なし。持ち主と1対1で話し、PdM に渡す）、
    /// b = PdM（案内役から受けてやりたいことをまとめる）、c = PJM（計画を書く）。持ち主が話すのは案内役だけ
    public static let projectDuties: [String?] = [nil, "pdm", "pjm"]
    public static let guideRole = "a"
    public static let summarizerRole = "b"
    public static let plannerRole = "c"

    /// PJM の計画から作るワークスペースの人: PdM・PJM が決めた型の役から、プロジェクトにいる PdM・PJM を除いた上流からの順。
    /// 2人に足りなければ PJM だけ除く、それでも足りなければ型の役をそのまま。5人まで
    public static func stepRoles(_ preset: RolePreset) -> [RoleDefinition] {
        let withoutBoth = preset.roles.filter { $0.id != "pjm" && $0.id != "pdm" }
        let withoutPJM = preset.roles.filter { $0.id != "pjm" }
        let roles = withoutBoth.count >= 2 ? withoutBoth : withoutPJM.count >= 2 ? withoutPJM : preset.roles
        return Array(roles.prefix(RolePresets.maxMembers))
    }

    /// 新しいプロジェクトの作成画面のフォーム（やりたいことだけ）。作ったら案内役に送る文にする
    public struct Kickoff: Equatable, Sendable {
        public var want = ""

        public init(want: String = "") { self.want = want }

        public var isReady: Bool { !want.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        /// 案内役への最初の文。案内役は聞いて PdM に渡す。役の型は PdM・PJM が選ぶので、選べる型（ID・名前・役）と決め方も PdM へ渡してもらう
        public func text(presets: [RolePreset]) -> String {
            var lines = [
                "あなたはこのプロジェクトの案内役です。持ち主と1対1で話し、やりたいことを聞いてまとめてください。",
                "",
                "1. まとまったら、PdM（\(ProjectChat.summarizerRole)）に `bash ~/.claude/agent-dashboard/scripts/notify.sh \(ProjectChat.summarizerRole) \"<まとめ>\"` で渡してください。PdM が要件にまとめ、PJM（\(ProjectChat.plannerRole)）が計画（roadmap.sh）を書きます。ワークスペースは PJM の計画からアプリが作ります。",
                "2. ワークスペースの役の型は PdM と PJM が決めます。PdM に渡すとき、次の型の一覧と「PdM・PJM で相談して `bash ~/.claude/agent-dashboard/scripts/roadmap.sh <自分の役> preset \"<型のID>\"` で1つ決める」ことも一緒に伝えてください。",
            ]
            for preset in presets {
                lines.append("   - \(preset.id)（\(preset.name)）: " + preset.roles.map(\.name).joined(separator: "・"))
            }
            lines += [
                "3. 持ち主が話すのはあなただけです。PdM・PJM から持ち主への質問があれば、あなたが受けて持ち主に聞き、答えを返してください。",
                "",
                "## やりたいこと",
                want.trimmingCharacters(in: .whitespacesAndNewlines),
            ]
            return lines.joined(separator: "\n")
        }
    }
}
