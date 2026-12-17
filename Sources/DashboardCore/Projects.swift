import Foundation

/// プロジェクト = 全体の予定から作った計画1つ（Roadmap）。計画を作ったワークスペースと、計画のストーリーから作ったワークスペースが入る。
/// - 計画は計画を作ったワークスペースの PairState.roadmap、ストーリーから作ったワークスペースは RoadmapStore の控え（Record.workspaces）から見る
/// - どの計画にも入らないワークスペースは「プロジェクトなし」
/// - ここは様子から組み立てるだけで、ファイルは読み書きしない
public struct WorkspaceProject: Identifiable, Equatable, Sendable {
    /// RoadmapStore の鍵（計画を作ったワークスペースの ID｜始めた時刻）
    public let id: String
    public let planPairID: String
    public let roadmap: Roadmap
    /// ストーリーの番号 → そのストーリーから作ったワークスペースの ID（一覧にあるものだけ）
    public let stepWorkspaces: [Int: String]
    /// 入るワークスペースの ID。計画を作ったワークスペースが先、あとはストーリーの番号の順。重ならない
    public let workspaceIDs: [String]

    public init(id: String, planPairID: String, roadmap: Roadmap, stepWorkspaces: [Int: String], workspaceIDs: [String]) {
        self.id = id
        self.planPairID = planPairID
        self.roadmap = roadmap
        self.stepWorkspaces = stepWorkspaces
        self.workspaceIDs = workspaceIDs
    }
}

public enum WorkspaceProjects {
    /// ワークスペースをプロジェクトに分ける。プロジェクトは一覧の順（計画を作ったワークスペースの並び）。
    /// 1つのワークスペースは、先に出てきたプロジェクトにだけ入る。unassigned は「プロジェクトなし」の ID（一覧の順）
    public static func group(_ pairs: [PairState], records: [String: RoadmapStore.Record])
        -> (projects: [WorkspaceProject], unassigned: [String]) {
        group(workspaces: pairs.map { ($0.id, $0.roadmap) }, records: records)
    }

    /// group の中身（試しから呼べるよう、ID と計画だけを受ける）
    public static func group(workspaces: [(id: String, roadmap: Roadmap?)], records: [String: RoadmapStore.Record])
        -> (projects: [WorkspaceProject], unassigned: [String]) {
        let existing = Set(workspaces.map(\.id))
        var taken = Set<String>()
        var projects: [WorkspaceProject] = []
        for workspace in workspaces {
            guard let roadmap = workspace.roadmap, !taken.contains(workspace.id) else { continue }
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
            projects.append(WorkspaceProject(id: key, planPairID: workspace.id, roadmap: roadmap,
                                             stepWorkspaces: stepWorkspaces, workspaceIDs: ids))
        }
        return (projects, workspaces.map(\.id).filter { !taken.contains($0) })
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

    /// 新しいプロジェクトで作ったワークスペースの、PdM の役
    public static func kickoffRole(duties: [String?]) -> String? { role("pdm", in: duties) }

    /// プロジェクトなしのまとめ役として作るワークスペースの担当（PJM ＋ ワークスペースは2人からなので PdM）
    public static let coordinatorDuties = ["pjm", "pdm"]

    /// PdM と始めるときに入力欄へ入れる文（送るのは持ち主）
    public static let kickoffDraft = """
    これからやりたいことを話すので、聞いてまとめてください。まとまったら PJM に渡して、PJM に計画（ストーリーの一覧）に落としてもらってください。

    やりたいこと:
    """
}
