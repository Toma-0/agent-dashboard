import DashboardCore
import SwiftUI

// ワークスペースで AI が変えたファイルの一覧と差分を、別のウィンドウで見る。ファイルを開いて書き換えることもできる（段階2。WorkspaceFile）。
// 比べる元は「作ってから全部」（作ったときのコミット）と「コミット前だけ」（今の HEAD）を切り替える（ユーザーさんが選んだ形）。
// 読み込みは WorkspaceChanges。git を待つので、画面の外で読む

/// 変更のウィンドウを開く先。開いたときのワークスペースの値を持つ
struct ChangesTarget: Codable, Hashable {
    let pairID: String
    let name: String
    let folder: String
    let baseCommit: String?
    var useEditor: Bool? = nil
}

struct ChangesView: View {
    let target: ChangesTarget
    @ObservedObject var direct: DirectModel
    @State private var openedFiles: [String] = []
    private var recentFiles: [String] {
        direct.pairs.first { $0.id == target.pairID && $0.folder == target.folder }?.recentFiles ?? []
    }

    private enum Section: Hashable { case changes, history, activity }
    @State private var section: Section = .changes
    /// 履歴（ブランチの線つき。CommitGraph）
    @State private var graph: CommitGraph.Graph?
    @State private var selectedCommit: String?
    @State private var historyError: String?
    /// 「AI に頼む」の結果の文
    @State private var actionMessage: String?

    private var useEditor: Bool { target.useEditor == true }
    private var historical: Bool { section == .history }

    private enum Mode: Hashable {
        case sinceCreated, uncommitted
    }

    private enum Pane: Hashable {
        case diff, edit
    }

    /// 保存していない変更があるときに、ほかのファイルを開こうとした
    private struct PendingOpen {
        let path: String?
        let fromList: Bool
    }

    @State private var mode: Mode
    @State private var files: [WorkspaceChanges.File] = []
    /// 一覧で選んでいるファイル
    @State private var selected: WorkspaceChanges.File.ID?
    /// 右に出しているファイル（一覧で選んだもの、または「ファイルを開く」で選んだもの）
    @State private var openPath: String?
    @State private var pane: Pane = .diff
    @State private var diff: WorkspaceChanges.FileDiff?
    @State private var error: String?
    @State private var diffError: String?
    @State private var loading = false
    @State private var diffLoading = false
    /// 読み込みのたびに増やす。遅れて届いた前の読み込みの結果を入れない
    @State private var listGeneration = 0
    @State private var diffGeneration = 0
    // 編集（段階2）
    @State private var editor: WorkspaceFile.Loaded?
    @State private var editText = ""
    @State private var editError: String?
    /// 開いたあとに、ほかで書き換えられた（保存していない変更があるときだけ出す。無ければ黙って読み直す）
    @State private var changedOnDisk = false
    @State private var saving = false
    @State private var editGeneration = 0
    @State private var pendingOpen: PendingOpen?
    @State private var showingOpen = false

    init(target: ChangesTarget, direct: DirectModel) {
        self.target = target
        self.direct = direct
        _mode = State(initialValue: target.useEditor == true || target.baseCommit == nil ? .uncommitted : .sinceCreated)
    }

    private var folder: URL { URL(fileURLWithPath: target.folder) }

    private var base: WorkspaceChanges.Base {
        if historical, let selectedCommit { return .commit(selectedCommit) }
        switch mode {
        case .sinceCreated: return target.baseCommit.map { .since($0) } ?? .uncommitted
        case .uncommitted: return .uncommitted
        }
    }

    private var dirty: Bool { editor.map { $0.text != editText } ?? false }

    /// 右に出しているファイルの、一覧の行（一覧に無いファイルなら nil）
    private var openFile: WorkspaceChanges.File? { files.first { $0.path == openPath } }

    /// 書き換えられるか（消したファイル・バイナリは差分だけ）。もう開いて書き換えているときは、そのあと消されても
    /// 本文と「上書きして保存」を出し続ける（Codex の指摘）
    private var editable: Bool {
        guard !historical, openPath != nil else { return false }
        if editor != nil { return true }
        guard let file = openFile else { return true }
        return file.status != .deleted && !file.binary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(useEditor ? "コードエディタ" : "変更").font(.title2.bold())
                Text(verbatim: target.name).font(.title3).foregroundStyle(DashboardTheme.muted).lineLimit(1)
                Spacer()
                if !historical {
                    Picker("比べる元", selection: $mode) {
                        Text("作ってから全部").tag(Mode.sinceCreated)
                        Text("コミット前だけ").tag(Mode.uncommitted)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 260)
                    .disabled(target.baseCommit == nil)
                    .help("作ってから全部: ワークスペースを作ったときのコミットから今まで（コミットした変更も含む）。コミット前だけ: 今のコミットから、まだコミットしていない変更")
                }
                if loading { ProgressView().controlSize(.small).accessibilityLabel("読み込み中") }
                Button("読み直す") { Task { await loadList() } }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .disabled(loading)
                Button("ファイルを開く…") { showingOpen = true }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .help("ワークスペースのフォルダの中のファイルを選んで、アプリの中で書き換える（隠しファイルは除く）")
            }
            if useEditor {
                HStack {
                    Picker("一覧", selection: $section) {
                        Text("変更").tag(Section.changes)
                        Text("履歴").tag(Section.history)
                        Text("AIの操作").tag(Section.activity)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 270)
                    if historical {
                        Text("全部のブランチ・新しい\(CommitGraph.maxCommits)件・右クリックで AI にチェリーピック／リバートを頼む").font(.caption)
                    } else {
                        Label("自動更新", systemImage: "arrow.triangle.2.circlepath").font(.caption)
                    }
                    Spacer()
                    if dirty { Text("未保存の編集あり").font(.caption).foregroundStyle(DashboardTheme.warning) }
                }
                if !openedFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(openedFiles, id: \.self) { path in
                                Button {
                                    section = .changes
                                    request(path, fromList: false)
                                } label: {
                                    Text(verbatim: (path == openPath && dirty ? "● " : "") + (path as NSString).lastPathComponent)
                                        .foregroundStyle(path == openPath ? DashboardTheme.sky : DashboardTheme.muted)
                                }
                                .help(path)
                            }
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            } else if target.baseCommit == nil {
                Text("このワークスペースは作ったときのコミットを記録していないので、コミット前の変更だけを出します。")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.muted)
            }
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    if historical { historyList }
                    if section == .activity {
                        activityList
                    } else if !historical || selectedCommit != nil {
                        fileList
                    }
                }
                .frame(minWidth: 220, idealWidth: 300, maxWidth: 480)
                rightPane
                    .frame(minWidth: 360, maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 460)
        .background(DashboardTheme.canvas)
        .background(DraftCloseGuard(hasDraft: dirty))
        .task(id: base) {
            diff = nil
            files = []
            await loadList()
        }
        .task(id: section) {
            guard useEditor else { return }
            if historical { await loadHistory() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                if historical {
                    await loadHistory()
                } else if !loading && !saving && !diffLoading {
                    await loadList(silent: true)
                }
            }
        }
        .task(id: editGeneration) { await watchDisk() }
        .onChange(of: pane) {
            if pane == .edit && editor == nil { Task { await loadEditor() } }
            if useEditor && pane == .diff { Task { await loadDiff() } }
        }
        .sheet(isPresented: $showingOpen) {
            OpenFileSheet(folder: folder) { path in section = .changes; request(path, fromList: false) }
        }
        .alert("保存していない変更があります", isPresented: Binding(get: { pendingOpen != nil }, set: { if !$0 { pendingOpen = nil } }),
               presenting: pendingOpen) { pending in
            Button("編集を続ける", role: .cancel) {}
            Button("変更を捨てて開く", role: .destructive) { open(pending.path, fromList: pending.fromList) }
        } message: { _ in
            Text("ほかのファイルを開くと、いま書き換えている内容は消えます。")
        }
    }

    /// 履歴: ブランチの線つきで並べる（Fork・VS Code の Git Graph のような形）。右クリックで AI にチェリーピック・リバートを頼む
    private var historyList: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let historyError { Text(historyError).foregroundStyle(DashboardTheme.warning) }
            else if graph?.rows.isEmpty == true { Text("コミットはありません。").foregroundStyle(DashboardTheme.muted) }
            if let stopped = graph?.stopped {
                HStack(spacing: 8) {
                    Text("\(stopped.title)が途中で止まっています（ぶつかったところがあります）。")
                        .font(.caption)
                        .foregroundStyle(DashboardTheme.warning)
                    Spacer(minLength: 0)
                    Button("AI に中止を頼む") { askAI(CommitGraph.abortRequest(stopped)) }
                        .help("中止してもらう文を、このワークスペースの入力欄に入れる（送る相手を選んで送る）")
                }
            }
            if let actionMessage { Text(verbatim: actionMessage).font(.caption).foregroundStyle(DashboardTheme.muted) }
            if let graph, graph.rows.count >= CommitGraph.maxCommits {
                Text("新しい \(CommitGraph.maxCommits) 件だけ出しています。").font(.caption).foregroundStyle(DashboardTheme.muted)
            }
            ScrollView {
                // 行の高さは決まった値（線を行の上の端から下の端までつなぐため）
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(graph?.rows ?? []) { row in
                        CommitGraphRow(row: row, isHead: row.id == graph?.head, selected: row.id == selectedCommit,
                                       stacked: graph?.stacked[row.id] ?? [])
                            .contentShape(Rectangle())
                            .onTapGesture { selectedCommit = row.id; pane = .diff }
                            .contextMenu { actionMenu(for: row.commit) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actionMenu(for commit: CommitGraph.Commit) -> some View {
        let inHead = graph?.inHead.contains(commit.id) == true
        let merge = commit.parents.count > 1
        Button("AI にチェリーピックを頼む") { askAI(CommitGraph.request(.cherryPick, commit: commit.id, merge: merge)) }
            .disabled(inHead || graph?.stopped != nil)
        Button("AI にリバートを頼む") { askAI(CommitGraph.request(.revert, commit: commit.id, merge: merge)) }
            .disabled(!inHead || graph?.stopped != nil)
    }

    /// 頼む文を、このワークスペースの入力欄の下書きに足す。アプリ自身は git を書き換えない（子が書き換えられる .git を、
    /// 囲いの外から書き換えると、フォルダの外に書かされることがあるため。Codex のセキュリティの指摘）。
    /// 送る相手と送るかどうかは、持ち主がいつもの入力欄で決める
    private func askAI(_ text: String?) {
        guard let text else { return }
        actionMessage = direct.appendDraft(text, pairId: target.pairID)
            ? "頼む文をこのワークスペースの入力欄に入れました。メインの画面で、頼む AI を選んで送ってください。"
            : "いまは入力欄に入れられませんでした（送っている途中など）。少し待ってからもう一度選んでください。"
    }

    private var activityList: some View {
        VStack(alignment: .leading) {
            Text("AIが操作を開始したファイル（直近30件）").font(.caption)
            if recentFiles.isEmpty { Text("対象のファイルはありません。").foregroundStyle(DashboardTheme.muted) }
            List(recentFiles, id: \.self) { path in
                Button { request(path, fromList: false) } label: {
                    Text(verbatim: path).lineLimit(2).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(path)
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden)
        }
    }

    @MainActor
    private func loadHistory() async {
        let folder = folder
        let result = await Task.detached(priority: .utility) { Result { try CommitGraph.read(folder: folder) } }.value
        guard !Task.isCancelled, historical else { return }
        switch result {
        case .success(let read):
            historyError = nil
            if graph != read { graph = read }
            if !read.rows.contains(where: { $0.id == selectedCommit }) {
                selectedCommit = read.rows.contains { $0.id == read.head } ? read.head : read.rows.first?.id
            }
        case .failure(let failure):
            historyError = (failure as? CommitGraph.Failure)?.description ?? CommitGraph.Failure.readFailed.description
        }
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(files.isEmpty ? "変わったファイル" : "変わったファイル \(files.count) 件")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DashboardTheme.muted)
            if files.isEmpty && !loading && error == nil {
                Text("変わったファイルはありません。").foregroundStyle(DashboardTheme.muted)
            }
            if files.count >= WorkspaceChanges.maxFiles {
                Text("\(WorkspaceChanges.maxFiles) 件より多いかもしれません。")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.warning)
            }
            List(files, selection: Binding(get: { selected }, set: { request($0, fromList: true) })) { file in
                ChangedFileRow(file: file).tag(file.id)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder
    private var rightPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            if historical && selectedCommit == nil {
                Text("左の履歴からコミットを選んでください。").foregroundStyle(DashboardTheme.muted)
                Spacer()
            } else if let openPath {
                HStack {
                    Text(verbatim: openPath).font(.callout.monospaced().weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if diffLoading || saving { ProgressView().controlSize(.small).accessibilityLabel("読み込み中") }
                    if editable {
                        Picker("見せ方", selection: $pane) {
                            Text("差分").tag(Pane.diff)
                            Text(dirty ? "編集 ●" : "編集").tag(Pane.edit)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 150)
                    }
                }
                if pane == .edit && editable {
                    editorPane
                } else if openFile == nil {
                    Text("このファイルは変わっていないので、差分はありません。").foregroundStyle(DashboardTheme.muted)
                    Spacer(minLength: 0)
                } else {
                    if let diffError { Text(verbatim: diffError).foregroundStyle(DashboardTheme.warning) }
                    if let diff { DiffBody(diff: diff) }
                    Spacer(minLength: 0)
                }
            } else {
                Text("左の一覧からファイルを選ぶと、足した行・消した行を出します。「編集」で、アプリの中で書き換えられます。")
                    .foregroundStyle(DashboardTheme.muted)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .dashboardSurface()
    }

    @ViewBuilder
    private var editorPane: some View {
        if changedOnDisk {
            HStack(spacing: 8) {
                Text("開いたあとに、このファイルがほかで書き換えられました（AI が書いているかもしれません）。")
                    .font(.callout)
                    .foregroundStyle(DashboardTheme.warning)
                Spacer()
                Button("読み直す（自分の変更を捨てる）") { Task { await loadEditor() } }
                if !useEditor { Button("上書きして保存") { Task { await save(overwrite: true) } } }
            }
        }
        if let editError { Text(verbatim: editError).foregroundStyle(DashboardTheme.warning) }
        if editor != nil {
            CodeTextView(text: $editText)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Text(dirty ? "保存していない変更があります" : "保存済み")
                    .font(.caption)
                    .foregroundStyle(dirty ? DashboardTheme.warning : DashboardTheme.muted)
                Spacer()
                Button("変更を戻す") { editText = editor?.text ?? "" }
                    .disabled(!dirty || saving)
                    .help("最後に開いた・保存したときの中身に戻す")
                Button("保存") { Task { await save(overwrite: false) } }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!dirty || saving || (useEditor && changedOnDisk))
                    .help("保存する（⌘S）。開いたあとにほかで書き換えられていたら、保存せずに知らせます")
            }
        } else {
            Spacer(minLength: 0)
        }
    }

    /// ファイルを開く。保存していない変更があれば、先に確かめる
    private func request(_ path: String?, fromList: Bool) {
        guard !saving else { return }
        if useEditor, path == nil { return }
        if !fromList && path == openPath { pane = .edit; return }
        guard path != openPath || (fromList && selected != path) else { return }
        if dirty && path != openPath {
            pendingOpen = PendingOpen(path: path, fromList: fromList)
        } else {
            open(path, fromList: fromList)
        }
    }

    private func open(_ path: String?, fromList: Bool) {
        selected = files.contains { $0.path == path } ? path : nil
        if useEditor, let path, !historical, !openedFiles.contains(path) {
            openedFiles = Array(([path] + openedFiles).prefix(20))
        }
        let changed = path != openPath
        openPath = path
        if changed {
            editor = nil
            editText = ""
            editError = nil
            changedOnDisk = false
            editGeneration += 1
        }
        if !fromList { pane = .edit } else if useEditor { pane = .diff }
        if !editable { pane = .diff }
        Task {
            await loadDiff()
            if pane == .edit && editor == nil { await loadEditor() }
        }
    }

    @MainActor
    private func loadList(silent: Bool = false) async {
        listGeneration += 1
        let generation = listGeneration
        if !silent { loading = true }
        let folder = folder
        let base = base
        let result: Result<[WorkspaceChanges.File], Error> = await Task.detached(priority: .userInitiated) {
            Result { try WorkspaceChanges.list(folder: folder, base: base) }
        }.value
        // 待っているあいだに、切り替え・読み直しがあった
        guard generation == listGeneration, base == self.base else { return }
        loading = false
        switch result {
        case .success(let list):
            if files != list { files = list }
            error = nil
        case .failure(let failure):
            files = []
            error = (failure as? WorkspaceChanges.Failure)?.description ?? WorkspaceChanges.Failure.readFailed.description
        }
        selected = files.contains { $0.path == openPath } ? openPath : nil
        if !silent || pane == .diff { await loadDiff(silent: silent) }
    }

    @MainActor
    private func loadDiff(silent: Bool = false) async {
        diffGeneration += 1
        let generation = diffGeneration
        guard let file = openFile else {
            diff = nil
            diffError = nil
            diffLoading = false
            return
        }
        if !silent { diffLoading = true }
        let folder = folder
        let base = base
        let result: Result<WorkspaceChanges.FileDiff, Error> = await Task.detached(priority: .userInitiated) {
            Result { try WorkspaceChanges.diff(folder: folder, base: base, file: file) }
        }.value
        guard generation == diffGeneration, base == self.base, file.path == openPath else { return }
        diffLoading = false
        switch result {
        case .success(let value):
            if diff != value { diff = value }
            diffError = nil
        case .failure(let failure):
            diff = nil
            diffError = (failure as? WorkspaceChanges.Failure)?.description ?? WorkspaceChanges.Failure.readFailed.description
        }
    }

    /// ファイルを読み直す。expected があるとき（自動の読み直し）は、読んでいるあいだに持ち主が打ったら入れ替えず、
    /// ほかで変わったことを知らせる（打った分を黙って消さない。Codex の指摘）
    @MainActor
    private func loadEditor(expected: String? = nil) async {
        editGeneration += 1
        let generation = editGeneration
        guard let path = openPath else { return }
        let folder = folder
        let result: Result<WorkspaceFile.Loaded, Error> = await Task.detached(priority: .userInitiated) {
            Result { try WorkspaceFile.load(folder: folder, path: path) }
        }.value
        // 待っているあいだに、ほかのファイルを開いた・読み直した・保存した
        guard generation == editGeneration, openPath == path else { return }
        if let expected, editText != expected {
            changedOnDisk = true
            return
        }
        switch result {
        case .success(let loaded):
            editor = loaded
            editText = loaded.text
            editError = nil
        case .failure(let failure):
            editor = nil
            editText = ""
            editError = (failure as? WorkspaceFile.Failure)?.description ?? WorkspaceFile.Failure.readFailed.description
        }
        changedOnDisk = false
    }

    @MainActor
    private func save(overwrite: Bool) async {
        guard let loaded = editor, let path = openPath, !saving else { return }
        let generation = editGeneration
        let text = editText
        let folder = folder
        saving = true
        let result: Result<WorkspaceFile.Loaded, Error> = await Task.detached(priority: .userInitiated) {
            Result { try WorkspaceFile.save(folder: folder, loaded: loaded, text: text, overwrite: overwrite) }
        }.value
        saving = false
        guard generation == editGeneration, openPath == path else { return }
        switch result {
        case .success(let saved):
            // 保存しているあいだに打った分は、まだ保存していない変更として残る（editText は触らない）
            editor = saved
            editError = nil
            changedOnDisk = false
            editGeneration += 1
            await loadList()
        case .failure(let failure):
            if failure as? WorkspaceFile.Failure == .changedOnDisk {
                changedOnDisk = true
            } else {
                editError = (failure as? WorkspaceFile.Failure)?.description ?? WorkspaceFile.Failure.writeFailed.description
            }
        }
    }

    /// 開いているあいだ、2秒ごとにディスクの中身を見る。ほかで変わったら、保存していない変更が無ければ黙って読み直し、
    /// あれば知らせる（上書きするか、読み直すかは持ち主が選ぶ）
    @MainActor
    private func watchDisk() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let loaded = editor, !saving, !changedOnDisk else { continue }
            let generation = editGeneration
            let folder = folder
            let changed = await Task.detached(priority: .utility) { WorkspaceFile.changedOnDisk(folder: folder, loaded: loaded) }.value
            guard !Task.isCancelled, generation == editGeneration, editor == loaded, changed else { continue }
            if dirty {
                changedOnDisk = true
            } else {
                await loadEditor(expected: editText)
                return
            }
        }
    }
}

/// 履歴の1行: 左にブランチの線と点、右にコミットの題・ブランチ・タグ・ID・日付・書いた人
private struct CommitGraphRow: View {
    let row: CommitGraph.Row
    let isHead: Bool
    let selected: Bool
    /// このコミットを指すブランチのうち、ほかのブランチの上に積んであるもの（stack の印を付ける）
    let stacked: Set<String>

    static let height: CGFloat = 40
    static let laneWidth: CGFloat = 12
    /// 線を描く列の数の上限（これより右の列は切る）
    static let maxLanes = 12
    static let palette: [Color] = [DashboardTheme.sky, DashboardTheme.pink, DashboardTheme.mint, DashboardTheme.violet,
                                   DashboardTheme.warning, DashboardTheme.blue]

    /// その印のあとに stack を出すか。同じブランチ（feat と origin/feat）は最初の印のあとだけに出す
    private func stackMark(at index: Int) -> Bool {
        let branches = row.commit.branches
        guard index < branches.count, let branch = branches[index], stacked.contains(branch) else { return false }
        return branches.firstIndex(of: branch) == index
    }

    private var graphWidth: CGFloat { CGFloat(min(row.width, Self.maxLanes)) * Self.laneWidth + 6 }

    var body: some View {
        HStack(spacing: 6) {
            Canvas { context, size in
                let mid = size.height / 2
                func x(_ lane: Int) -> CGFloat { CGFloat(lane) * Self.laneWidth + Self.laneWidth / 2 + 3 }
                func color(_ index: Int) -> Color { Self.palette[index % Self.palette.count] }
                func draw(_ segment: CommitGraph.Segment, from top: CGFloat, to bottom: CGFloat) {
                    var path = Path()
                    let start = CGPoint(x: x(segment.from), y: top)
                    let end = CGPoint(x: x(segment.to), y: bottom)
                    path.move(to: start)
                    if segment.from == segment.to {
                        path.addLine(to: end)
                    } else {
                        let half = (bottom - top) / 2
                        path.addCurve(to: end, control1: CGPoint(x: start.x, y: top + half), control2: CGPoint(x: end.x, y: bottom - half))
                    }
                    context.stroke(path, with: .color(color(segment.color)), lineWidth: 2)
                }
                for segment in row.up { draw(segment, from: 0, to: mid) }
                for segment in row.down { draw(segment, from: mid, to: size.height) }
                let center = CGPoint(x: x(row.lane), y: mid)
                let radius: CGFloat = isHead ? 5 : 4
                let dot = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                if row.commit.parents.count > 1 {
                    // マージのコミットは中を抜く
                    context.fill(dot, with: .color(DashboardTheme.canvas))
                    context.stroke(dot, with: .color(color(row.color)), lineWidth: 2)
                } else {
                    context.fill(dot, with: .color(color(row.color)))
                }
                if isHead {
                    let ring = Path(ellipseIn: CGRect(x: center.x - radius - 2, y: center.y - radius - 2,
                                                      width: (radius + 2) * 2, height: (radius + 2) * 2))
                    context.stroke(ring, with: .color(DashboardTheme.ink), lineWidth: 1)
                }
            }
            .frame(width: graphWidth, height: Self.height)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    ForEach(Array(row.commit.refs.enumerated()), id: \.offset) { index, name in
                        Text(verbatim: name)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Self.palette[row.color % Self.palette.count].opacity(0.25)))
                        if stackMark(at: index) {
                            Label("stack", systemImage: "square.stack.3d.up.fill")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .overlay(Capsule().stroke(DashboardTheme.violet, lineWidth: 1))
                                .help("ほかのブランチの上に積んであるブランチ（main・master 以外のブランチの先から続いている）")
                        }
                    }
                    Text(verbatim: row.commit.subject).lineLimit(1)
                }
                Text(verbatim: String(row.id.prefix(8)) + "  " + row.commit.date + "  " + row.commit.author)
                    .font(.caption.monospaced())
                    .foregroundStyle(DashboardTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(height: Self.height)
        .background(selected ? DashboardTheme.blueTint : Color.clear)
        .help(row.commit.subject)
    }
}

/// 「ファイルを開く」: ワークスペースのフォルダの中のファイル（git が追跡しているものと、無視していない新しいもの。隠しファイルを除く）から選ぶ
private struct OpenFileSheet: View {
    let folder: URL
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var paths: [String] = []
    @State private var query = ""
    @State private var picked: String?
    @State private var error: String?
    @State private var loading = true

    private static let shown = 500

    private var matches: [String] {
        let words = query.lowercased().split(separator: " ")
        let found = words.isEmpty ? paths : paths.filter { path in
            let lower = path.lowercased()
            return words.allSatisfy { lower.contains($0) }
        }
        return Array(found.prefix(Self.shown))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ファイルを開く").font(.title2.bold())
            TextField("名前で探す（空白で区切ると、全部を含むもの）", text: $query)
                .textFieldStyle(.roundedBorder)
            if let error { Text(verbatim: error).foregroundStyle(DashboardTheme.warning) }
            if loading { ProgressView().controlSize(.small).accessibilityLabel("読み込み中") }
            List(matches, id: \.self, selection: $picked) { path in
                Text(verbatim: path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { selection in
                if let path = selection.first { finish(path) }
            }
            HStack {
                Text(paths.count > Self.shown && matches.count == Self.shown ? "\(Self.shown) 件まで出しています。名前で絞ってください" : "\(matches.count) 件")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.muted)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("開く") { if let picked { finish(picked) } }
                    .buttonStyle(DashboardButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked == nil)
            }
        }
        .padding(20)
        .frame(width: 620, height: 520)
        .task {
            let folder = folder
            let result: Result<[String], Error> = await Task.detached(priority: .userInitiated) {
                Result { try WorkspaceFile.candidates(folder: folder) }
            }.value
            loading = false
            switch result {
            case .success(let list): paths = list
            case .failure(let failure):
                error = (failure as? WorkspaceFile.Failure)?.description ?? WorkspaceFile.Failure.readFailed.description
            }
        }
    }

    private func finish(_ path: String) {
        dismiss()
        choose(path)
    }
}

private struct ChangedFileRow: View {
    let file: WorkspaceChanges.File

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.weight(.bold))
                .foregroundStyle(color)
                .frame(width: 30)
                .help(help)
            let name = (file.path as NSString).lastPathComponent
            let dir = (file.path as NSString).deletingLastPathComponent
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name).font(.callout).lineLimit(1).truncationMode(.middle)
                if !dir.isEmpty {
                    Text(verbatim: dir).font(.caption2).foregroundStyle(DashboardTheme.muted).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if file.binary {
                Text("バイナリ").font(.caption2).foregroundStyle(DashboardTheme.muted)
            } else {
                if let added = file.added, added > 0 {
                    Text("+\(added)").font(.caption.monospacedDigit()).foregroundStyle(DashboardTheme.mint)
                }
                if let removed = file.removed, removed > 0 {
                    Text("−\(removed)").font(.caption.monospacedDigit()).foregroundStyle(DashboardTheme.pink)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: String {
        switch file.status {
        case .added, .untracked: return "新"
        case .modified: return "変"
        case .deleted: return "消"
        case .typeChanged: return "種"
        case .unmerged: return "衝"
        case .other: return "他"
        }
    }

    private var help: String {
        switch file.status {
        case .added: return "足したファイル"
        case .untracked: return "足したファイル（まだ git に入れていない）"
        case .modified: return "書き換えたファイル"
        case .deleted: return "消したファイル"
        case .typeChanged: return "種類が変わったファイル（リンクになったなど）"
        case .unmerged: return "合わせるときにぶつかっているファイル"
        case .other: return "そのほかの変更"
        }
    }

    private var color: Color {
        switch file.status {
        case .added, .untracked: return DashboardTheme.mint
        case .deleted: return DashboardTheme.pink
        case .unmerged: return DashboardTheme.warning
        default: return DashboardTheme.blue
        }
    }
}

/// 差分の中身。行番号（元・今）と、足した行・消した行の色
private struct DiffBody: View {
    let diff: WorkspaceChanges.FileDiff

    var body: some View {
        if let note = diff.note {
            Text(noteText(note)).foregroundStyle(DashboardTheme.muted)
        }
        if !diff.hunks.isEmpty {
            // 縦横に動く ScrollView は、中身が枠より狭いと真ん中に、行が長いと途中から出ることがある（#128）。
            // 中身を枠の幅以上にして左上に寄せ、最初は左上（行番号のある側）から見せる
            GeometryReader { geometry in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                            Text(hunk.oldStart == 0 ? "今の \(hunk.newStart) 行目から" : "元の \(hunk.oldStart) 行目・今の \(hunk.newStart) 行目から")
                                .font(.caption.monospaced())
                                .foregroundStyle(DashboardTheme.sky)
                                .padding(.vertical, 4)
                                .padding(.leading, 6)
                            ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                                DiffLineRow(line: line)
                            }
                        }
                    }
                    .padding(.bottom, 8)
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height, alignment: .topLeading)
                }
                .defaultScrollAnchor(.topLeading)
            }
            .background(DashboardTheme.terminal)
        }
    }

    private func noteText(_ note: WorkspaceChanges.FileDiff.Note) -> String {
        switch note {
        case .binary: return "バイナリのファイルなので、差分は出しません。"
        case .tooLarge: return "大きすぎるので、差分は出しません。"
        case .empty: return "中身の差分はありません（権限・種類だけの変更など）。"
        }
    }
}

private struct DiffLineRow: View {
    let line: WorkspaceChanges.Line

    var body: some View {
        HStack(spacing: 0) {
            number(line.oldNumber)
            number(line.newNumber)
            Text(mark).frame(width: 16).foregroundStyle(markColor)
            if line.kind == .noNewline {
                Text("（最後の行に改行がありません）").foregroundStyle(DashboardTheme.terminalMuted)
            } else {
                Text(verbatim: line.text.isEmpty ? " " : line.text)
                    .foregroundStyle(DashboardTheme.terminalInk)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .foregroundStyle(DashboardTheme.terminalMuted)
            .frame(width: 46, alignment: .trailing)
            .padding(.trailing, 6)
    }

    private var mark: String {
        switch line.kind {
        case .added: return "+"
        case .removed: return "−"
        default: return " "
        }
    }

    private var markColor: Color {
        switch line.kind {
        case .added: return DashboardTheme.mint
        case .removed: return DashboardTheme.pink
        default: return DashboardTheme.terminalMuted
        }
    }

    private var background: Color {
        switch line.kind {
        case .added: return DashboardTheme.mint.opacity(0.14)
        case .removed: return DashboardTheme.pink.opacity(0.14)
        default: return .clear
        }
    }
}
