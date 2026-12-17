import Foundation
import DashboardCore

// 試し用: 履歴の線（CommitGraph）と、チェリーピック・リバート。本物の Claude・Codex・gh は動かさない（利用枠を使わない）。
// --commit-graph-probe: git の出力を読むところと線の置き方（git を動かさない）のあとに、
// 一時フォルダに作ったリポジトリで本物の git を動かして、読む・チェリーピック・リバート・ぶつかったときの中止を確かめる
// 出すのは合否だけ。合否の表示と終わりは main.swift で行う

func commitGraphProbe() {
    typealias G = CommitGraph
    func id(_ c: Character) -> String { String(repeating: c, count: 40) }
    let (m, two, side, three, one) = (id("a"), id("b"), id("c"), id("d"), id("e"))

    print("== git log の出力を読む")
    let log = [m, three + " " + two, "2026-12-15", "probe", "HEAD -> main, tag: v1", "Merge branch 'feat'",
               two, one, "2026-12-14", "probe", "feat", "two",
               side, three, "2026-12-14", "", "side", "conflict",
               three, one, "2026-12-13", "probe", "", "three",
               one, "", "2026-12-12", "probe", "", "one"].joined(separator: "\0") + "\0"
    let parsed = (try? G.parseLog(log)) ?? []
    guard parsed.count == 5 else { check(false, "5 件を読む（\(parsed.count) 件）"); return }
    check(parsed.map(\.subject) == ["Merge branch 'feat'", "two", "conflict", "three", "one"], "件を出力の順に読む")
    check(parsed.first?.parents == [three, two] && parsed.last?.parents == [], "親を読む（マージは2つ・最初のコミットは無し）")
    check(parsed.first?.refs == ["HEAD -> main", "tag: v1"] && parsed[3].refs == [], "ブランチ・タグを , で分ける（無ければ空）")
    check(parsed[2].author == "" && parsed[2].date == "2026-12-14", "空の欄もずらさずに読む")
    check((try? G.parseLog("")) == [], "空の出力 → なし")
    check((try? G.parseLog(["--all", "", "d", "a", "", "s"].joined(separator: "\0"))) == nil, "ID の形が違えば読まない")
    check((try? G.parseLog([one, "--all", "d", "a", "", "s"].joined(separator: "\0"))) == nil, "親の ID の形が違えば読まない")

    print("== 線の置き方")
    let rows = G.layout(parsed)
    typealias S = G.Segment
    check(rows.map(\.lane) == [0, 1, 2, 0, 1], "点の列（\(rows.map(\.lane))）")
    check(rows[0].up == [] && rows[0].down == [S(from: 0, to: 0, color: 0), S(from: 0, to: 1, color: 1)],
          "マージ: 1つ目の親は同じ列、2つ目の親は右の新しい列へ分ける")
    check(rows[1].up == [S(from: 0, to: 0, color: 0), S(from: 1, to: 1, color: 1)]
          && rows[1].down == [S(from: 0, to: 0, color: 0), S(from: 1, to: 1, color: 1)], "待っている列に置き、ほかの列は通り過ぎる")
    check(rows[2].color == 2 && rows[2].width == 3
          && rows[2].down == [S(from: 0, to: 0, color: 0), S(from: 1, to: 1, color: 1), S(from: 2, to: 0, color: 0)],
          "どの列も待っていないブランチの先頭は新しい色・空いた列に置き、もう待たれている親の列へつなぐ")
    check(rows[3].down == [S(from: 1, to: 1, color: 1), S(from: 0, to: 1, color: 1)], "親がほかの列で待たれていれば、その列へまとめる")
    check(rows[4].up == [S(from: 1, to: 1, color: 1)] && rows[4].down == [] && rows[4].width == 2, "最初のコミットで線が終わる")
    check(G.layout([]) == [], "空 → なし")
    check(G.ancestors(of: three, in: parsed) == [three, one], "HEAD から届くコミット")
    check(G.ancestors(of: m, in: parsed) == [m, three, two, one], "マージからは両方の親をたどる（ほかのブランチの先は入らない）")

    print("== ブランチの印（--decorate=full）と stack")
    check(G.decoration("HEAD -> refs/heads/main") == ("HEAD -> main", "main") && G.decoration("refs/heads/a/b") == ("a/b", "a/b"),
          "ローカルのブランチ（名前に / があってもそのまま）")
    check(G.decoration("refs/remotes/origin/feat/x") == ("origin/feat/x", "feat/x") && G.decoration("refs/remotes/origin/HEAD") == ("origin/HEAD", nil),
          "リモートのブランチはリモートの名前を外す・origin/HEAD はブランチにしない")
    check(G.decoration("tag: refs/tags/v1") == ("tag: v1", nil) && G.decoration("HEAD") == ("HEAD", nil) && G.decoration("feat") == ("feat", nil),
          "タグ・切り離した HEAD・短い形はブランチにしない")
    func c(_ id: String, _ parents: [String], _ branches: [String]) -> G.Commit {
        G.Commit(id: id, parents: parents, date: "", author: "", refs: branches, branches: branches, subject: "")
    }
    let (s1, s2, s3, s4, s5) = (id("1"), id("2"), id("3"), id("4"), id("5"))
    // main(s1) ← a(s2) ← b(s3)。c(s5) は main の上に直接
    let stackLog = [c(s3, [s2], ["b"]), c(s5, [s1], ["c"]), c(s2, [s1], ["a"]), c(s1, [], ["main"])]
    check(G.stacked(stackLog) == [s3: ["b"]], "main 以外のブランチ（a）の上に積んだ b だけ stack（\(G.stacked(stackLog))）")
    check(G.stacked([c(s3, [s2], ["feat"]), c(s2, [s1], ["feat"]), c(s1, [], ["main"])]) == [:],
          "同じ名前（feat と origin/feat）の先と後は積んだとみなさない")
    check(G.stacked([c(s4, [s3], ["b"]), c(s3, [s2], ["main"]), c(s2, [s1], ["a"]), c(s1, [], [])]) == [:],
          "main に入ったブランチ（a）の上は積んだとみなさない")
    check(G.stacked([c(s2, [s1], ["b"]), c(s1, [], ["a"])]) == [s2: ["b"]], "main が無ければ、ほかのブランチの上は stack")

    // 本物の git で
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("graph-probe-\(UUID().uuidString.prefix(8))")
    let repo = base.appendingPathComponent("repo")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
    @discardableResult
    func git(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", repo.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    func write(_ path: String, _ text: String) { try? Data(text.utf8).write(to: repo.appendingPathComponent(path)) }
    func read(_ path: String) -> String? { (try? Data(contentsOf: repo.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) } }
    func subjects() -> [String] { (git(["log", "--format=%s"]) ?? "").split(separator: "\n").map(String.init) }

    print("== 本物の git で読む")
    // 試しの git でコミットを作るので、試しの名前とメールを環境に入れる（子に引き継がれる）
    for (key, value) in probeIdentity { setenv(key, value, 1) }
    git(["init", "-q", "-b", "main"])
    git(["config", "commit.gpgsign", "false"])
    let unborn = try? G.read(folder: repo)
    check(unborn != nil && unborn?.rows == [] && unborn?.head == nil, "コミットが無ければ、読めて空（読めないのは不合格）")
    write("f.txt", "a\n"); git(["add", "f.txt"]); git(["commit", "-q", "-m", "one"])
    git(["checkout", "-q", "-b", "feat"]); write("g.txt", "feat\n"); git(["add", "g.txt"]); git(["commit", "-q", "-m", "feat work"])
    git(["checkout", "-q", "-b", "clash", "main"]); write("f.txt", "clash\n"); git(["commit", "-q", "-am", "clash"])
    git(["checkout", "-q", "main"]); write("f.txt", "a\nb\n"); git(["commit", "-q", "-am", "main work"])
    write("f.txt", "stashed\n"); git(["stash", "-q"])
    let graph = try? G.read(folder: repo)
    check(Set(graph?.rows.map(\.commit.subject) ?? []) == ["one", "feat work", "clash", "main work"],
          "全部のブランチを読み、stash は入れない（\(graph?.rows.map(\.commit.subject) ?? [])）")
    check(graph?.rows.last?.commit.subject == "one", "親より子が先に並ぶ")
    check(graph?.head == git(["rev-parse", "HEAD"]) && graph?.stopped == nil, "HEAD と、途中のものが無いこと")
    let feat = graph?.rows.first { $0.commit.subject == "feat work" }?.commit
    let mainWork = graph?.rows.first { $0.commit.subject == "main work" }?.commit
    let clash = graph?.rows.first { $0.commit.subject == "clash" }?.commit
    check(feat.map { graph?.inHead.contains($0.id) == false } == true && mainWork.map { graph?.inHead.contains($0.id) == true } == true,
          "HEAD から届くか（feat は届かない・main work は届く）")
    check(graph?.rows.first { $0.commit.subject == "main work" }?.commit.refs.contains("HEAD -> main") == true, "HEAD のブランチの印")
    check(graph?.stacked == [:], "積んだブランチが無ければ stack は無し")
    git(["checkout", "-q", "-b", "on-feat", "feat"]); write("h.txt", "on\n"); git(["add", "h.txt"]); git(["commit", "-q", "-m", "on feat"])
    git(["checkout", "-q", "main"])
    let stackedGraph = try? G.read(folder: repo)
    let onFeat = stackedGraph?.rows.first { $0.commit.subject == "on feat" }?.commit
    check(onFeat.map { stackedGraph?.stacked == [$0.id: ["on-feat"]] } == true && onFeat?.refs == ["on-feat"],
          "feat の上に積んだ on-feat だけ stack（\(stackedGraph?.stacked ?? [:])）")

    print("== 途中で止まっているのを読む")
    // ぶつかるチェリーピックを試しの git で起こす（アプリは git を書き換えない）
    git(["cherry-pick", feat?.id ?? ""])
    git(["cherry-pick", "--no-edit", clash?.id ?? ""])
    check(G.inProgress(folder: repo) == .cherryPick && (try? G.read(folder: repo))?.stopped == .cherryPick, "止まっているチェリーピックを読める")
    git(["cherry-pick", "--abort"])
    check(G.inProgress(folder: repo) == nil && (try? G.read(folder: repo))?.stopped == nil, "中止したら止まっていない")

    print("== AI に頼む文")
    let sha = feat?.id ?? ""
    let pick = G.request(.cherryPick, commit: sha, merge: false) ?? ""
    check(pick.contains("`git cherry-pick \(sha)`") && pick.contains("ぶつかったら直さずに止めて"), "チェリーピックを頼む文（コマンドと、ぶつかったら止める）")
    check(G.request(.revert, commit: sha, merge: true)?.contains("`git revert --no-edit -m 1 \(sha)`") == true, "マージのリバートは -m 1")
    check(G.request(.cherryPick, commit: "--abort", merge: false) == nil && G.request(.revert, commit: "HEAD", merge: false) == nil,
          "ID の形でないものは文に入れない")
    check(!pick.contains(feat?.subject ?? "feat work"), "コミットの題は文に入れない")
    check(G.abortRequest(.revert).contains("`git revert --abort`") && G.abortRequest(.cherryPick).contains("`git cherry-pick --abort`"),
          "中止を頼む文")

    print("== 今のブランチにまだコミットが無い")
    git(["checkout", "-q", "--orphan", "lonely"])
    let orphan = try? G.read(folder: repo)
    check(orphan?.head == nil && orphan?.inHead == [] && orphan?.rows.contains { $0.commit.subject == "feat work" } == true,
          "ほかのブランチの履歴は出る（HEAD は無し）")
}

/// 試しのコミットの名前とメール（個人の値を入れない）
private let probeIdentity = ["GIT_AUTHOR_NAME": "probe", "GIT_AUTHOR_EMAIL": "probe@example.invalid",
                             "GIT_COMMITTER_NAME": "probe", "GIT_COMMITTER_EMAIL": "probe@example.invalid"]
