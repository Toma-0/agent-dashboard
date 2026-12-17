import Foundation
import DashboardCore

// 試し用: プロジェクト（計画1つ）へのワークスペースの分け方・路線図の列・ルールのファイルの並べ方。画面は持たない。
// --projects-probe
// 合否の表示と終わりは main.swift で行う
func projectsProbe() {
    let fm = FileManager.default

    func roadmap(_ created: Double, _ steps: [[String: Any]]) -> Roadmap? {
        Roadmap.parse(["title": "計画", "source": "", "created_at": created, "steps": steps])
    }
    func step(_ number: Int, depends: [Int] = [], owner: String = "") -> [String: Any] {
        ["number": number, "title": "S\(number)", "text": "", "depends": depends, "owner": owner, "done": false]
    }

    print("== 路線図の列")
    // 1 → (2, 3, 4 が同時) → 5（2・3・4 を待つ）
    if let parallel = roadmap(1, [step(1), step(2, depends: [1]), step(3, depends: [1]), step(4, depends: [1], owner: "デザイン"),
                                  step(5, depends: [2, 3, 4])]) {
        check(WorkspaceProjects.lanes(parallel) == [1: 0, 2: 0, 3: 1, 4: 2, 5: 0], "同時に進むストーリーは別の列、合流したら 0 の列に戻る")
        check(parallel.steps.map(WorkspaceProjects.predecessors(of:)) == [[], [1], [1], [1], [2, 3, 4]], "依存があれば依存から続く")
    } else { check(false, "路線図の試しの計画を読めない") }
    // 依存が書いていなければ、1つ上から続く（上から順の1本の線）
    if let line = roadmap(2, [step(1), step(2), step(3)]) {
        check(WorkspaceProjects.lanes(line) == [1: 0, 2: 0, 3: 0], "依存が無ければ1本の線")
        check(line.steps.map(WorkspaceProjects.predecessors(of:)) == [[], [1], [2]], "依存が無ければ1つ上から続く")
    } else { check(false, "1本の線の試しの計画を読めない") }

    print("== プロジェクトへの分け方")
    guard let planA = roadmap(1_700_000_000, [step(1), step(2), step(3)]),
          let planB = roadmap(1_700_000_500, [step(1), step(2)]) else {
        check(false, "分け方の試しの計画を読めない")
        return
    }
    let keyA = RoadmapStore.key(pairId: "direct:a", roadmap: planA)
    let keyB = RoadmapStore.key(pairId: "direct:b", roadmap: planB)
    var recordA = RoadmapStore.Record()
    // 3 番は一覧から外したワークスペース（入れない）。2 番は b（計画 B を作ったワークスペース）
    recordA.workspaces = ["1": "direct:x", "2": "direct:b", "3": "direct:gone"]
    var recordB = RoadmapStore.Record()
    // x は計画 A が先に取るので、計画 B には入れない
    recordB.workspaces = ["1": "direct:y", "2": "direct:x"]
    let workspaces: [(id: String, roadmap: Roadmap?)] = [
        ("direct:z", nil), ("direct:a", planA), ("direct:x", nil), ("direct:b", planB), ("direct:y", nil),
    ]
    let grouped = WorkspaceProjects.group(workspaces: workspaces, records: [keyA: recordA, keyB: recordB])
    check(grouped.projects.map(\.id) == [keyA], "計画を作ったワークスペースがほかの計画に入っていれば、その計画は別のプロジェクトにしない")
    check(grouped.projects.first?.workspaceIDs == ["direct:a", "direct:x", "direct:b"],
          "計画を作ったワークスペースが先、あとはストーリーの順。一覧に無いワークスペースは入れない")
    check(grouped.projects.first?.stepWorkspaces == [1: "direct:x", 2: "direct:b"], "ストーリー → ワークスペースは一覧にあるものだけ")
    check(grouped.unassigned == ["direct:z", "direct:y"], "どこにも入らないワークスペースは「プロジェクトなし」に一覧の順で")

    let alone = WorkspaceProjects.group(workspaces: [("direct:b", planB), ("direct:y", nil), ("direct:x", nil)],
                                        records: [keyB: recordB])
    check(alone.projects.map(\.workspaceIDs) == [["direct:b", "direct:y", "direct:x"]] && alone.unassigned.isEmpty,
          "控えが無くても計画を作ったワークスペースはプロジェクトになり、控えのワークスペースを入れる")
    let empty = WorkspaceProjects.group(workspaces: [("direct:q", planA)], records: [:])
    check(empty.projects.map(\.workspaceIDs) == [["direct:q"]] && empty.projects.first?.stepWorkspaces == [:],
          "控えが無い計画は、計画を作ったワークスペースだけ")

    print("== 新しいプロジェクト（PdM・PJM の場所 = hub）")
    let hubs = WorkspaceProjects.group(workspaces: [("direct:h", nil), ("direct:z", nil), ("direct:p", planA)], records: [:],
                                       hubs: ["direct:h", "direct:p"], names: ["direct:h": "申し込みフォーム"])
    check(hubs.projects.map(\.id) == ["direct:h", "direct:p"] && hubs.projects.allSatisfy(\.isHub),
          "hub は計画が無くてもプロジェクトになり、鍵は hub の ID（計画ができても変わらない）")
    check(hubs.projects.first?.title == "申し込みフォーム" && hubs.projects.first?.roadmap == nil && hubs.projects.first?.stepCount == 0,
          "計画の無い hub は hub の名前で出す")
    check(hubs.projects.last?.title == "計画" && hubs.unassigned == ["direct:z"], "計画のある hub は計画の名前。hub でないものはプロジェクトなし")
    func doneStep(_ number: Int) -> [String: Any] {
        ["number": number, "title": "S\(number)", "text": "", "depends": [Int](), "owner": "", "done": true]
    }
    if let fresh = roadmap(5, [step(1), step(2), step(3, depends: [1]), step(4, owner: "デザイン")]),
       let started = roadmap(6, [doneStep(1), step(2), step(3, depends: [1]), step(4, depends: [1], owner: "デザイン")]) {
        var record = RoadmapStore.Record()
        check(WorkspaceProjects.startable(fresh, record: record).map(\.number) == [1],
              "PJM が作るのは前のストーリーが済んだものだけ（依存が無ければ1つ上を待つ。路線図と同じ）")
        check(WorkspaceProjects.startable(started, record: record).map(\.number) == [2, 3],
              "1が済めば、1の次（2）と1に依存する3を作る。ほかの人の担当（4）は作らない")
        record.workspaces = ["2": "\(RoadmapStore.startingMarker):100"]
        check(WorkspaceProjects.startable(started, record: record).map(\.number) == [3], "作っている途中の印があれば二度作らない")
        check(RoadmapStore.isStarting(record.workspace(for: 2)) && RoadmapStore.startedAt(record.workspace(for: 2)) == Date(timeIntervalSince1970: 100)
              && !RoadmapStore.isStarting("direct:x"), "印から書いた時刻を読める（止まって残った印を消すため）")
    } else { check(false, "PJM が作る試しの計画を読めない") }

    print("== まとめ役")
    let team: [(role: String, duty: String?)] = [("a", "実装係"), ("b", "PdM"), ("c", "PJM"), ("d", nil)]
    check(ProjectChat.partnerRole(team, hasPlan: false) == "b", "計画ができるまでの話し相手は PdM")
    check(ProjectChat.partnerRole(team, hasPlan: true) == "c", "計画ができたら話し相手は PJM")
    check(ProjectChat.partnerRole([("a", nil)], hasPlan: true) == nil, "PJM がいなければ相手なし")
    check(ProjectChat.guideRole == "a" && ProjectChat.projectDuties.first == .some(nil)
          && ProjectChat.role("pdm", in: ProjectChat.projectDuties) == ProjectChat.summarizerRole
          && ProjectChat.role("pjm", in: ProjectChat.projectDuties) == ProjectChat.plannerRole,
          "新しいプロジェクトの場所は a = 案内役（担当なし）、b = PdM、c = PJM")
    let kickoff = ProjectChat.Kickoff(want: " 申し込みをフォームにしたい \n")
    let presets = RolePresets.builtIn
    let text = kickoff.text(presets: presets)
    check(kickoff.isReady && !ProjectChat.Kickoff(want: " \n").isReady, "やりたいことが空ならまだ作れない")
    check(text.contains("## やりたいこと\n申し込みをフォームにしたい") && text.contains("roadmap.sh <自分の役> preset")
          && text.contains("- development（開発）: PdM・PJM・実装係・レビュー係") && text.contains("notify.sh b"),
          "案内役への文に、やりたいこと・PdM への渡し方・PdM・PJM が選ぶ役の型の一覧と決め方が入る")
    if let pdm = ProjectChat.hubRule(duty: "pdm"), let pjm = ProjectChat.hubRule(duty: "pjm") {
        check(pdm.contains("ここでは、調べもの・コードを書く・ファイルを変える・コミットや PR を作るといった作業はしません") && pdm.contains("notify.sh c")
              && pdm.contains("あなたの作業は終わりです") && pjm.contains("あなたの作業は終わりです") && pjm.contains("型は必ず")
              && pdm.contains("調べもの: 調査のワークスペース（型 research）がする")
              && pdm.contains("roadmap.sh b preset") && pjm.contains("roadmap.sh c new") && pjm.contains("開始の操作は無く") && pjm.contains("ワークスペースの使い分け:") && pjm.contains("この決まりが優先です")
              && ProjectChat.hubRule(duty: "dev") == nil,
              "プロジェクトの PdM・PJM への決まりに、作業しない・計画の書き方・自動でワークスペースを作ることが入る")
    } else { check(false, "PdM・PJM への決まりがある") }
    check(ProjectChat.stepRoles(presets[0]).map(\.id) == ["dev", "review"],
          "PJM の計画から作るワークスペースは、型の役からプロジェクトにいる PdM・PJM を除いた上流からの順")
    if let mystery = presets.first(where: { $0.id == "murder-mystery" }) {
        check(!ProjectChat.stepRoles(mystery).contains { $0.id == "pjm" || $0.id == "pdm" }
              && ProjectChat.stepRoles(mystery).count == min(mystery.roles.filter { $0.id != "pjm" && $0.id != "pdm" }.count, RolePresets.maxMembers),
              "ほかの型でも PdM・PJM を除く（5人まで）")
    }
    check(ProjectChat.role("pjm", in: ProjectChat.coordinatorDuties) == "b", "プロジェクトなしのまとめ役は、PdM の次の PJM（b）")

    print("== ルールのファイル")
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("projects-probe-\(UUID().uuidString.prefix(8))")
    defer { try? fm.removeItem(at: base) }
    let home = base.appendingPathComponent("home")
    let repo = base.appendingPathComponent("repo")
    do {
        try fm.createDirectory(at: home.appendingPathComponent(".claude/rules"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try "k".write(to: home.appendingPathComponent(".claude/rules/kotlin.md"), atomically: true, encoding: .utf8)
        try "f".write(to: home.appendingPathComponent(".claude/rules/flutter.md"), atomically: true, encoding: .utf8)
        try "x".write(to: home.appendingPathComponent(".claude/rules/memo.txt"), atomically: true, encoding: .utf8)
        try "c".write(to: home.appendingPathComponent(".claude/CLAUDE.md"), atomically: true, encoding: .utf8)
        try "r".write(to: repo.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: repo.appendingPathComponent("CLAUDE.md"), withIntermediateDirectories: true)
    } catch {
        check(false, "ルールの試しのファイルを置けない")
        return
    }
    let files = RuleFiles.list(home: home, folders: [repo.path, repo.path])
    check(files.map(\.title) == ["~/.claude/rules/flutter.md", "~/.claude/rules/kotlin.md", "~/.claude/CLAUDE.md",
                                 repo.standardizedFileURL.path + "/AGENTS.md"],
          "言語のルール（.md だけ・名前の順）→ AI の使い方のルール。無いファイル・フォルダ・同じファイルは出さない")
    check(files.map(\.group) == [.language, .language, .ai, .ai], "言語と AI の使い方に分ける")
    check(files.first.flatMap { RuleFiles.read($0.path) } == "f", "中身を読む")
    check(files.first.flatMap { RuleFiles.read($0.path, limit: 0) } == nil, "大きすぎるファイルは読まない")
}
