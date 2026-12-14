import Foundation
import DashboardCore

// 試し用: ワークスペースの変更の一覧と差分（WorkspaceChanges）。本物の Claude・Codex・gh は動かさない（利用枠を使わない）。
// --changes-parse-probe: git の出力の形を読むところだけ（git を動かさない）
// --changes-probe: 一時フォルダに作ったリポジトリで、本物の git を動かして一覧と差分を読む
// 出すのは合否だけ。合否の表示と終わりは main.swift で行う

func changesParseProbe() {
    typealias W = WorkspaceChanges

    print("== 印の一覧（--name-status -z）")
    let names = W.parseNameStatus("M\0src/a.swift\0A\0new file.txt\0D\0old\0T\0link\0U\0both\0X\0odd\0")
    check(names.map { $0.path } == ["src/a.swift", "new file.txt", "old", "link", "both", "odd"], "場所を出力の順に読む（空白入りもそのまま）")
    check(names.map { $0.status } == [.modified, .added, .deleted, .typeChanged, .unmerged, .other], "印を読む（知らない印は other）")
    check(W.parseNameStatus("").isEmpty, "空の出力 → なし")
    check(W.parseNameStatus("M\0").isEmpty, "場所の欠けた最後の1件は読まない")

    print("== 数の一覧（--numstat -z）")
    let counts = W.parseNumstat("3\t1\tsrc/a.swift\0-\t-\timage.png\0" + "10\t0\tdir/tab\there.txt\0bad\0")
    check(counts["src/a.swift"]?.added == 3 && counts["src/a.swift"]?.removed == 1 && counts["src/a.swift"]?.binary == false, "足した数・消した数")
    check(counts["image.png"]?.binary == true && counts["image.png"]?.added == nil, "- はバイナリ（数なし）")
    check(counts["dir/tab\there.txt"]?.added == 10, "場所にタブが入っていても、3つ目の欄を場所として読む")
    check(counts.count == 3, "形の違う件は読まない（\(counts.count) 件）")

    print("== 合わせる")
    let merged = W.merge(nameStatus: names, numstat: counts)
    check(merged.first == W.File(path: "src/a.swift", status: .modified, added: 3, removed: 1, binary: false), "印と数を合わせる")
    check(merged.count == names.count && merged[1].added == nil, "数の無い件も印の一覧の順に残す")

    print("== 差分（unified）")
    let text = """
    diff --git a/a.txt b/a.txt
    index 1111111..2222222 100644
    --- a/a.txt
    +++ b/a.txt
    @@ -1,4 +1,5 @@ func top()
     one
    -two
    +TWO
    +diff --git looks like a header
     three
    -@@ -9 +9 @@ looks like a hunk
    +four
    @@ -20 +21,0 @@
    -last
    \\ No newline at end of file

    """
    let diff = W.parseUnifiedDiff(text)
    check(diff.note == nil && diff.hunks.count == 2, "塊は2つ（\(diff.hunks.count)）")
    let first = diff.hunks.first
    check(first?.oldStart == 1 && first?.newStart == 1, "1つ目の塊の頭")
    check(first?.lines.map(\.kind) == [.context, .removed, .added, .added, .context, .removed, .added], "行の種類と順")
    check(first?.lines.map(\.text) == ["one", "two", "TWO", "diff --git looks like a header", "three", "@@ -9 +9 @@ looks like a hunk", "four"],
          "中身が diff・@@ で始まる行も、塊の行として読む")
    check(first?.lines.map(\.oldNumber) == [1, 2, nil, nil, 3, 4, nil], "元の行番号")
    check(first?.lines.map(\.newNumber) == [1, nil, 2, 3, 4, nil, 5], "今の行番号")
    let second = diff.hunks.dropFirst().first
    check(second?.oldStart == 20 && second?.newStart == 21, "数の無い @@ -20 は 1 行")
    check(second?.lines == [W.Line(kind: .removed, oldNumber: 20, newNumber: nil, text: "last"),
                            W.Line(kind: .noNewline, oldNumber: nil, newNumber: nil, text: "")], "改行なしの印")

    check(W.parseUnifiedDiff("diff --git a/x b/x\nBinary files a/x and b/x differ\n").note == .binary, "バイナリ")
    check(W.parseUnifiedDiff("diff --git a/x b/x\nold mode 100644\nnew mode 100755\n").note == .empty, "モードだけ → 差分なし")
    check(W.parseUnifiedDiff("").note == .empty, "空 → 差分なし")
    let broken = W.parseUnifiedDiff("@@ -1,3 +1,3 @@\n a\n?bad\n b\n")
    check(broken.hunks.first?.lines.map(\.text) == ["a"], "数と合わない行で塊を止める")
    let blank = W.parseUnifiedDiff("@@ -1,2 +1,2 @@\n\n-x\n+y\n")
    check(blank.hunks.first?.lines.map(\.kind) == [.context, .removed, .added], "空の行は空の文脈の行")
    check(W.parseUnifiedDiff("@@ -a +1 @@\n+x\n").note == .empty, "形の違う @@ は読まない")

    let crlf = W.parseUnifiedDiff("@@ -1,2 +1,2 @@\n a\r\n-b\r\n+B\r\n")
    check(crlf.hunks.first?.lines == [W.Line(kind: .context, oldNumber: 1, newNumber: 1, text: "a"),
                                      W.Line(kind: .removed, oldNumber: 2, newNumber: nil, text: "b"),
                                      W.Line(kind: .added, oldNumber: nil, newNumber: 2, text: "B")], "CRLF のファイルも行ごとに読む（末尾の \\r は除く）")

    print("== 新しいファイル")
    let new = W.newFileDiff("a\nb")
    check(new.hunks.first?.lines == [W.Line(kind: .added, oldNumber: nil, newNumber: 1, text: "a"),
                                     W.Line(kind: .added, oldNumber: nil, newNumber: 2, text: "b"),
                                     W.Line(kind: .noNewline, oldNumber: nil, newNumber: nil, text: "")], "全部足した行。最後の改行なしの印")
    check(W.newFileDiff("a\n").hunks.first?.lines.count == 1, "最後の改行は行にしない")
    check(W.newFileDiff("").note == .empty, "空のファイル → 差分なし")
    check(W.newFileDiff("a\r\nb\r\n").hunks.first?.lines.map(\.text) == ["a", "b"], "CRLF の新しいファイルは2行で、最後の改行ありと読む")

    print("== コミットの ID の形")
    check(W.isCommitId(String(repeating: "a", count: 40)) && W.isCommitId(String(repeating: "0", count: 64)), "40 字・64 字の16進")
    check(!W.isCommitId("HEAD") && !W.isCommitId(String(repeating: "A", count: 40)) && !W.isCommitId(String(repeating: "a", count: 39))
          && !W.isCommitId("--output=" + String(repeating: "a", count: 31)), "ほかの形は受けない（大文字・長さ違い・旗）")
}

func changesProbe() {
    typealias W = WorkspaceChanges
    let fm = FileManager.default
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("changes-probe-\(UUID().uuidString.prefix(8))")
    let repo = base.appendingPathComponent("repo")
    let outside = base.appendingPathComponent("outside")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
    try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
    @discardableResult
    func git(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=probe", "-c", "user.email=probe@example.invalid", "-C", repo.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    func write(_ path: String, _ text: String) {
        let url = repo.appendingPathComponent(path)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    print("== まだコミットが無い")
    git(["init", "-q"])
    check(W.baseCommit(of: repo) == nil, "コミットが無ければ nil")
    check((try? W.list(folder: repo, base: .uncommitted)) == [], "初回コミット前は空の一覧から始められる")
    check(W.baseCommit(of: outside) == nil, "リポジトリでないフォルダは nil")
    do { _ = try W.list(folder: outside, base: .uncommitted); check(false, "リポジトリでないフォルダは断る") }
    catch { check(error as? W.Failure == .notRepository, "リポジトリでないフォルダは notRepository") }

    write("keep.txt", "1\n2\n3\n")
    write("edit.txt", "a\nb\nc\n")
    write("gone.txt", "bye\n")
    write(".gitignore", "ignored.log\n")
    git(["add", "keep.txt"])
    let initial = (try? W.list(folder: repo, base: .uncommitted)) ?? []
    check(initial.map(\.path) == [".gitignore", "edit.txt", "gone.txt", "keep.txt"], "初回コミット前も追加済みと未追跡の両方を出す")
    if let staged = initial.first(where: { $0.path == "keep.txt" }) {
        check((try? W.diff(folder: repo, base: .uncommitted, file: staged))?.hunks.first?.lines.map(\.text) == ["1","2","3"], "初回の差分は全行追加")
    }
    git(["add", "-A"]); git(["commit", "-q", "-m", "first"])
    let created = W.baseCommit(of: repo)
    check(created != nil && created == git(["rev-parse", "HEAD"]), "作ったときのコミット（HEAD）")

    print("== コミットした変更と、まだの変更")
    write("edit.txt", "a\nB\nc\n")
    git(["commit", "-q", "-am", "agent edit"])
    write("keep.txt", "1\n2\n3\n4\n")
    try? fm.removeItem(at: repo.appendingPathComponent("gone.txt"))
    write("sub/new file.txt", "x\ny\n")
    write("ignored.log", "noise\n")
    try? Data([0x89, 0x50, 0x00, 0x01]).write(to: repo.appendingPathComponent("pic.bin"))
    try? fm.createSymbolicLink(at: repo.appendingPathComponent("link-out"), withDestinationURL: outside)
    try? Data("secret\n".utf8).write(to: outside.appendingPathComponent("s.txt"))

    let commits = (try? W.history(folder: repo)) ?? []
    check(commits.map(\.subject) == ["agent edit", "first"], "履歴は新しい順")
    let past = W.Base.commit(commits.first?.id ?? "")
    let pastFiles = (try? W.list(folder: repo, base: past)) ?? []
    check(pastFiles.map(\.path) == ["edit.txt"], "そのコミット以外の変更と未追跡のものを混ぜない")
    if let pastFile = pastFiles.first {
        check((try? W.diff(folder: repo, base: past, file: pastFile))?.hunks.first?.lines.map(\.text) == ["a", "b", "B", "c"], "履歴の差分を読める")
    }
    check((try? W.list(folder: repo, base: .commit(created ?? "")))?.count == 4, "最初のコミットも全件出す")
    git(["add", "keep.txt"])
    let since = (try? W.list(folder: repo, base: .since(created ?? ""))) ?? []
    check(since.map(\.path) == ["edit.txt", "gone.txt", "keep.txt", "link-out", "pic.bin", "sub/new file.txt"],
          "作ってから全部: コミットした edit.txt も入る。無視するファイルは入らない（\(since.map(\.path))）")
    func file(_ list: [W.File], _ path: String) -> W.File? { list.first { $0.path == path } }
    check(file(since, "edit.txt")?.status == .modified && file(since, "edit.txt")?.added == 1 && file(since, "edit.txt")?.removed == 1, "書き換えの数")
    check(file(since, "gone.txt")?.status == .deleted && file(since, "gone.txt")?.removed == 1, "消したファイル")
    check(file(since, "sub/new file.txt")?.status == .untracked && file(since, "sub/new file.txt")?.added == 2, "追跡していない新しいファイルの行の数")
    check(file(since, "pic.bin")?.binary == true, "NUL を含む新しいファイルはバイナリ")

    let uncommitted = (try? W.list(folder: repo, base: .uncommitted)) ?? []
    check(file(uncommitted, "edit.txt") == nil && file(uncommitted, "keep.txt") != nil, "コミット前だけ: コミットした edit.txt は入らない")

    print("== 差分")
    if let edit = file(since, "edit.txt"), let d = try? W.diff(folder: repo, base: .since(created ?? ""), file: edit) {
        check(d.hunks.first?.lines.map(\.kind) == [.context, .removed, .added, .context], "書き換えの差分の行の種類")
        check(d.hunks.first?.lines.filter { $0.kind != .context }.map(\.text) == ["b", "B"], "消した行・足した行の中身")
    } else { check(false, "edit.txt の差分を読めた") }
    if let new = file(since, "sub/new file.txt"), let d = try? W.diff(folder: repo, base: .since(created ?? ""), file: new) {
        check(d.hunks.first?.lines.map(\.text) == ["x", "y"] && d.hunks.first?.lines.allSatisfy { $0.kind == .added } == true, "新しいファイルは全部足した行")
    } else { check(false, "新しいファイルの差分を読めた") }
    if let pic = file(since, "pic.bin") {
        check((try? W.diff(folder: repo, base: .uncommitted, file: pic))?.note == .binary, "バイナリは差分を出さない")
    }
    if let link = file(since, "link-out") {
        // フォルダの外を指すリンクの先は読まない
        check((try? W.diff(folder: repo, base: .uncommitted, file: link)) == nil, "外を指すリンクの中身は読まない")
    } else { check(false, "外を指すリンクも一覧には出る") }
    let escape = W.File(path: "link-out/s.txt", status: .untracked, added: 1, removed: 0, binary: false)
    check((try? W.diff(folder: repo, base: .uncommitted, file: escape)) == nil, "リンクをたどった外のファイルは読まない")
    let dotdot = W.File(path: "../outside/s.txt", status: .untracked, added: 1, removed: 0, binary: false)
    check((try? W.diff(folder: repo, base: .uncommitted, file: dotdot)) == nil, ".. で外に出る場所は読まない")
    let huge = W.File(path: "keep.txt", status: .modified, added: W.maxDiffLines, removed: 1, binary: false)
    check((try? W.diff(folder: repo, base: .uncommitted, file: huge))?.note == .tooLarge, "行が多すぎる差分は出さない")

    print("== 外の道具を動かさない")
    // 差分の道具・textconv・フィルタを設定しても動かない（動いたら印のファイルができる）
    let marker = base.appendingPathComponent("ran")
    let tool = base.appendingPathComponent("tool.sh")
    try? Data("#!/bin/sh\ntouch '\(marker.path)'\ncat\n".utf8).write(to: tool)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    git(["config", "diff.external", tool.path])
    git(["config", "diff.probe.textconv", tool.path])
    git(["config", "filter.probe.clean", tool.path])
    write(".gitattributes", "*.txt diff=probe filter=probe\n")
    _ = try? W.list(folder: repo, base: .uncommitted)
    if let keep = file(uncommitted, "keep.txt") { _ = try? W.diff(folder: repo, base: .uncommitted, file: keep) }
    check(!fm.fileExists(atPath: marker.path), "diff.external・textconv・clean フィルタは動かない")

    print("== 比べる元が無い")
    do { _ = try W.list(folder: repo, base: .since(String(repeating: "0", count: 40))); check(false, "無いコミットは断る") }
    catch { check(error as? W.Failure == .baseMissing, "無いコミットは baseMissing") }
    do { _ = try W.list(folder: repo, base: .since("--output=/tmp/x")); check(false, "コミットの形でないものは断る") }
    catch { check(error as? W.Failure == .baseMissing, "コミットの形でないものは baseMissing") }

    print("== フォルダがリポジトリの中の一部")
    let subList = (try? W.list(folder: repo.appendingPathComponent("sub"), base: .uncommitted)) ?? []
    check(subList.map(\.path) == ["new file.txt"], "フォルダの中の変更だけを、フォルダからの場所で出す（\(subList.map(\.path))）")

    print("== 開いて書き換える（WorkspaceFile）")
    typealias F = WorkspaceFile
    func read(_ path: String) -> String? { fm.contents(atPath: repo.appendingPathComponent(path).path).map { String(decoding: $0, as: UTF8.self) } }
    func failure(_ body: () throws -> Void) -> F.Failure? {
        do { try body(); return nil } catch { return error as? F.Failure }
    }
    let opened = try? F.load(folder: repo, path: "keep.txt")
    check(opened?.text == "1\n2\n3\n4\n" && opened?.path == "keep.txt", "開いた中身")
    if let opened {
        let saved = try? F.save(folder: repo, loaded: opened, text: "1\n2\n", overwrite: false)
        check(saved != nil && read("keep.txt") == "1\n2\n", "ほかで変わっていなければ書ける")
        check(saved.map { !F.changedOnDisk(folder: repo, loaded: $0) } == true, "書いたあとの中身を覚える（変わっていない扱い）")
        // 開いたあとに AI が書き換えた
        write("keep.txt", "agent\n")
        check(F.changedOnDisk(folder: repo, loaded: saved ?? opened), "ほかで書き換えたら、変わったと分かる")
        check(failure { _ = try F.save(folder: repo, loaded: saved ?? opened, text: "mine\n", overwrite: false) } == .changedOnDisk,
              "ほかで書き換えたあとは、上書きしない（changedOnDisk）")
        check(read("keep.txt") == "agent\n", "AI の中身が残る")
        check((try? F.save(folder: repo, loaded: saved ?? opened, text: "mine\n", overwrite: true)) != nil && read("keep.txt") == "mine\n",
              "持ち主が上書きを選んだら書く")
    } else { check(false, "keep.txt を開けた") }
    let script = repo.appendingPathComponent("run.sh")
    try? Data("echo 1\n".utf8).write(to: script)
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    if let loaded = try? F.load(folder: repo, path: "run.sh") { _ = try? F.save(folder: repo, loaded: loaded, text: "echo 2\n", overwrite: false) }
    let mode = (try? fm.attributesOfItem(atPath: script.path))?[.posixPermissions] as? Int
    check(read("run.sh") == "echo 2\n" && mode == 0o755, "書いても権限（実行できる）は残る")
    if let loaded = try? F.load(folder: repo, path: "run.sh") {
        try? fm.removeItem(at: script)
        check(F.changedOnDisk(folder: repo, loaded: loaded), "消されたら、変わったと分かる")
        check(failure { _ = try F.save(folder: repo, loaded: loaded, text: "x\n", overwrite: false) } == .changedOnDisk, "消されたら上書きしない")
    }

    check(failure { _ = try F.load(folder: repo, path: ".gitignore") } == .hidden, "隠しファイルは開かない")
    check(failure { _ = try F.load(folder: repo, path: ".git/config") } == .hidden, "隠しフォルダの中も開かない")
    check(failure { _ = try F.load(folder: repo, path: "../outside/s.txt") } == .outsideFolder, ".. で外に出る場所は開かない")
    check(failure { _ = try F.load(folder: repo, path: "/etc/hosts") } == .outsideFolder, "絶対の場所は開かない")
    check(failure { _ = try F.load(folder: repo, path: "link-out/s.txt") } == .outsideFolder, "リンクをたどって外に出る場所は開かない")
    try? fm.createSymbolicLink(at: repo.appendingPathComponent("link-file"), withDestinationURL: repo.appendingPathComponent("edit.txt"))
    check(failure { _ = try F.load(folder: repo, path: "link-file") } == .notRegularFile, "リンクのファイルは開かない")
    try? fm.createSymbolicLink(at: repo.appendingPathComponent("link-git"), withDestinationURL: repo.appendingPathComponent(".git"))
    check(failure { _ = try F.load(folder: repo, path: "link-git/config") } == .hidden, "リンクで隠しフォルダに入る場所は開かない")
    check(failure { _ = try F.load(folder: repo, path: "pic.bin") } == .notText, "文字でないファイルは開かない")
    try? Data(repeating: 0x61, count: F.maxBytes + 1).write(to: repo.appendingPathComponent("big.txt"))
    check(failure { _ = try F.load(folder: repo, path: "big.txt") } == .tooLarge, "大きすぎるファイルは開かない")
    check(failure { _ = try F.load(folder: repo, path: "sub") } == .notRegularFile, "フォルダは開かない")
    if let loaded = try? F.load(folder: repo, path: "edit.txt") {
        check(failure { _ = try F.save(folder: repo, loaded: loaded, text: String(repeating: "a", count: F.maxBytes + 1), overwrite: false) } == .tooLarge,
              "大きすぎる中身は書かない")
    }
    check(F.isHidden("a/.b/c") && F.isHidden(".env") && !F.isHidden("a/b.c"), "隠しの場所の見分け")

    let candidates = (try? F.candidates(folder: repo)) ?? []
    check(candidates.contains("edit.txt") && candidates.contains("sub/new file.txt") && candidates.contains("big.txt"),
          "開く候補: 追跡しているものと、新しいもの")
    check(!candidates.contains(".gitignore") && !candidates.contains(".gitattributes") && !candidates.contains("ignored.log"),
          "開く候補に隠しファイル・無視するファイルは入らない")
    check(candidates == candidates.sorted() && Set(candidates).count == candidates.count, "場所の順で、重ならない")
}
