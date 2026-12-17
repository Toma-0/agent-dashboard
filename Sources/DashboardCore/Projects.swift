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
    /// 新しいプロジェクトを作ったときに、アプリが PdM・PJM に直接送る決まり（プロジェクトの場所では作業せず、計画だけ書く）。
    /// duty は "pdm" か "pjm"。ほかは nil
    /// hubRule の文の版。文を変えたら上げる（アプリが前の版を受け取った PdM・PJM にも送り直す）
    public static let hubRuleVersion = 3

    public static func hubRule(duty: String) -> String? {
        let script = "bash ~/.claude/agent-dashboard/scripts"
        let common = [
            "[アプリから] このワークスペースは「新しいプロジェクト」の場所です。ここでは、調べもの・コードを書く・ファイルを変える・コミットや PR を作るといった作業はしません。作業は、PJM の計画からアプリが作るワークスペースでします。",
            "前に「計画を作っただけではワークスペースは作らない。どれを動かすかは持ち主がアプリの『計画』で決める」と伝えていても、このプロジェクトではこの決まりが優先です。",
            "",
            "役の分担:",
            "- 案内役（\(guideRole)）: 持ち主と1対1で話す。持ち主と話すのは案内役だけ",
            "- PdM（\(summarizerRole)）: 持ち主のやりたいことを明確にするところまで（要件・受け入れ条件・未決点）。できたら PJM に渡す",
            "- PJM（\(plannerRole)）: 明確になったやりたいことを計画（スケジュール）にするところまで",
            "- 調べもの: 調査のワークスペース（型 research）がする。PdM・PJM が明確にする・計画にするために調べものが要るときも、自分で調べずに調査に回す",
            "- 実装: 開発のワークスペース（型 development）の実装係がする",
            "",
            "ワークスペースの使い分け:",
            "- このワークスペース（プロジェクトの場所）: 案内役・PdM・PJM が話して、やりたいことを明確にし、計画を書く。作業はしない",
            "- ストーリーのワークスペース: 計画のストーリー1つにつき1つ、アプリが作る。中の人は、そのストーリーの型（無ければプロジェクトの型）から PdM・PJM を除いた役。ストーリーはいちばん上流の役（a）にアプリが頼む",
            "- 「プロジェクトなし」に並ぶワークスペースは、このプロジェクトとは別",
            "",
            "決まり:",
            "- 計画のストーリーには、型を必ず書く（`roadmap.sh \(plannerRole) add \"<題>\" \"<中身>\" \"<依存>\" \"\" \"<型のID>\"`。調べものは research、実装は development）。担当は空（ほかの人の分だけ、その人の名前）",
            "- 担当が空で、前のストーリー（依存。無ければ1つ上）が済んだストーリーは、アプリが自動でワークスペースを作って頼みます。開始の操作は無く、持ち主の OK も要りません。",
            "- 調べものの結果をどこに残すか（持ち主のリポジトリにファイルを足すかなど）は、そのストーリーの中身に書く。決まっていなければ案内役を通して持ち主に聞く",
            "- 持ち主への質問は、案内役（\(guideRole)）に `\(script)/notify.sh \(guideRole) \"<質問>\"` で渡します。",
        ]
        switch duty {
        case "pdm":
            return (common + [
                "- PdM（\(summarizerRole)）のあなたは、案内役から受けたやりたいことを明確にし（要件・受け入れ条件・未決点）、PJM（\(plannerRole)）に `\(script)/notify.sh \(plannerRole) \"<要件>\"` で渡したら、あなたの作業は終わりです。明確にするために調べものが要るときは、PJM に調査のストーリー（型 research）を計画に足してもらいます。プロジェクトの型は PJM と相談して `\(script)/roadmap.sh \(summarizerRole) preset \"<型のID>\"` で決めます。",
            ]).joined(separator: "\n")
        case "pjm":
            return (common + [
                "- PJM（\(plannerRole)）のあなたは、PdM が明確にしたやりたいことを計画（スケジュール）にし、`\(script)/roadmap.sh \(plannerRole) new \"<計画の名前>\" \"<出どころ>\"` と `roadmap.sh \(plannerRole) add`（担当は空・型は必ず）で書いたら、あなたの作業は終わりです。各ストーリーの中身には成果物を書きます（要件・受け入れ基準、設計の記録、テスト、レビュー記録のうちそのストーリーで作るもの）。計画にするために調べものが要るときは、自分で調べずに調査のストーリー（型 research）を先に足します。ストーリーが済んだら `roadmap.sh \(plannerRole) done <番号>` にします。",
            ]).joined(separator: "\n")
        default:
            return nil
        }
    }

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
