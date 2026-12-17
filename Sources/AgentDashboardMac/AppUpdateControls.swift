import AppKit
import DashboardCore
import SwiftUI

/// 歯車メニューの「アップデート」。新しい版の確かめ → 取り込みと組み立て（アプリは動いたまま） → 入れ替えて開き直す。
/// 子・ファイルを待つ処理は、すべて画面の外（Task.detached）で行う。確かめの画面は NSAlert（DraftCloseGuard と同じ形）
@MainActor
final class AppUpdateModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case building
        /// 組み立てが済み、入れ替えを待っている
        case ready(kit: URL, zip: URL)
    }

    @Published private(set) var phase: Phase = .idle
    /// 起動のときの確かめで分かった、新しい変更の数（無い・分からないときは nil）
    @Published private(set) var availableCount: Int?

    /// アプリが本当に終わるとき（applicationWillTerminate）に動かす入れ替え。閉じるのを取りやめたら消す
    static var pendingSwap: (() -> Void)?

    static func runPendingSwap() {
        let swap = pendingSwap
        pendingSwap = nil
        swap?()
    }

    /// 歯車に印を出すか
    var hasNews: Bool {
        if case .ready = phase { return true }
        return availableCount != nil
    }

    var menuTitle: String {
        switch phase {
        case .checking: return "アップデート（確かめ中…）"
        case .building: return "アップデート（組み立て中…）"
        case .ready: return "アップデート（入れ替え待ち）"
        case .idle: return availableCount.map { "アップデート（新しい変更 \($0) 件）" } ?? "アップデート…"
        }
    }

    /// 起動のとき: 前回の入れ替えの結果を見せ、記録したリポジトリの写しがあれば新しい版を確かめる（無ければ何もしない）
    func onLaunch() async {
        if let outcome = await Task.detached(priority: .utility, operation: { AppUpdate.takeResult() }).value {
            showOutcome(outcome)
        }
        guard let kit = await Task.detached(priority: .utility, operation: { AppUpdate.savedKit() }).value else { return }
        let status = await Task.detached(priority: .utility, operation: { AppUpdate.check(kit: kit) }).value
        guard phase == .idle else { return }
        if case .available(_, let count) = status { availableCount = count } else { availableCount = nil }
    }

    /// メニューから選んだとき
    func start() {
        switch phase {
        case .checking:
            return
        case .building:
            info("組み立て中です", "終わったら、入れ替えてよいかお聞きします。そのまま使っていてください。")
            return
        case .ready(let kit, let zip):
            Task { await askSwap(kit: kit, zip: zip) }
            return
        case .idle:
            break
        }
        phase = .checking
        Task {
            // 記録した写しの確かめもファイルを読むので、画面の外で行う（遅いボリュームで画面を止めない）
            var found = await Task.detached(priority: .userInitiated, operation: { AppUpdate.savedKit() }).value
            if found == nil {
                phase = .idle
                guard let chosen = await chooseKit() else { return }
                found = chosen
                phase = .checking
            }
            guard let kit = found else { return }
            let status = await Task.detached(priority: .userInitiated, operation: { AppUpdate.check(kit: kit) }).value
            guard phase == .checking else { return }
            switch status {
            case .failed(let message):
                phase = .idle
                info("新しい版を確かめられませんでした", message)
            case .upToDate:
                availableCount = nil
                await askBuild(kit: kit, count: 0)
            case .available(_, let count):
                availableCount = count
                await askBuild(kit: kit, count: count)
            }
        }
    }

    /// リポジトリの写しを選んでもらう（scripts/setup.sh が場所を記録する前に入れたとき）
    private func chooseKit() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Agent Dashboard のリポジトリの写し（scripts/setup.sh があるフォルダ）を選んでください"
        panel.prompt = "このフォルダを使う"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let usable = await Task.detached(priority: .userInitiated, operation: { () -> Bool in
            guard AppUpdate.isKit(url) else { return false }
            try? AppUpdate.remember(kit: url)
            return true
        }).value
        guard usable else {
            info("このフォルダは使えません", "scripts/setup.sh と scripts/build-app.sh がある、git のリポジトリの写しを選んでください。")
            return nil
        }
        return url
    }

    /// count: 新しい変更の数。0 なら最新で、今の中身で組み立て直すかを聞く（前回の組み立て・入れ替えに失敗したとき、やり直せるように）
    /// phase が .checking のときに呼ぶ（場所の確かめが済むまで .checking のままにして、二重に始めない）
    private func askBuild(kit: URL, count: Int) async {
        // 組み立て（build-app.sh）は写しの中のアプリを消して作り直すので、写しの中から動いているときは組み立てる前に断る
        let problem = await Self.swapProblem(kit: kit, app: Bundle.main.bundleURL)
        phase = .idle
        if let problem {
            info("アップデートできません", problem.description)
            return
        }
        let alert = NSAlert()
        if count > 0 {
            alert.messageText = "新しい変更が \(count) 件あります"
            alert.informativeText = "\(kit.path) で git pull --ff-only をしてから、アプリを組み立てます。組み立てには数分かかり、そのあいだもこのまま使えます。終わったら、入れ替えてよいかお聞きします。"
            alert.addButton(withTitle: "取り込んで組み立てる")
            alert.addButton(withTitle: "やめる")
        } else {
            alert.messageText = "最新です"
            alert.informativeText = "取り込める新しい変更はありません。前回の入れ替えがうまくいかなかったときは、\(kit.path) の今の中身で組み立て直して、入れ替えられます。"
            alert.addButton(withTitle: "閉じる")
            alert.addButton(withTitle: "組み立て直す")
        }
        guard alert.runModal() == (count > 0 ? .alertFirstButtonReturn : .alertSecondButtonReturn) else { return }
        phase = .building
        Task {
            let result = await Task.detached(priority: .utility, operation: { () -> Result<URL, AppUpdate.PrepareError> in
                do { return .success(try AppUpdate.prepare(kit: kit)) } catch let error as AppUpdate.PrepareError {
                    return .failure(error)
                } catch { return .failure(.buildFailed) }
            }).value
            guard phase == .building else { return }
            switch result {
            case .success(let zip):
                availableCount = nil
                phase = .ready(kit: kit, zip: zip)
                await askSwap(kit: kit, zip: zip)
            case .failure(let error):
                phase = .idle
                info("アップデートできませんでした", "\(error.description)。今の版のまま使えます。くわしい記録: ~/.claude/agent-dashboard/update.log")
            }
        }
    }

    private func askSwap(kit: URL, zip: URL) async {
        let app = Bundle.main.bundleURL
        if let problem = await Self.swapProblem(kit: kit, app: app) {
            info("入れ替えられません", problem.description)
            return
        }
        let alert = NSAlert()
        alert.messageText = "組み立てが済みました"
        alert.informativeText = "アプリを閉じて新しい版に入れ替え、開き直します。動いている AI の接続は閉じます（「つなぎ直す」で、保存した会話を再開できます）。"
        alert.addButton(withTitle: "入れ替えて開き直す")
        alert.addButton(withTitle: "あとで")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Self.pendingSwap = {
            try? AppUpdate.launchSwap(kit: kit, zip: zip, app: app)
        }
        NSApp.terminate(nil)
        // ここに戻るのは、閉じるのを取りやめたときだけ（入力中の内容を残すなど）
        Self.pendingSwap = nil
    }

    /// 入れ替えてよい場所かの確かめ（リンクをたどってファイルを読むので、画面の外で行う）
    private static func swapProblem(kit: URL, app: URL) async -> AppUpdate.SwapError? {
        await Task.detached(priority: .userInitiated, operation: { AppUpdate.swapProblem(kit: kit, app: app) }).value
    }

    private func showOutcome(_ outcome: AppUpdate.Outcome) {
        switch outcome {
        case .replaced:
            info("アップデートしました", "新しい版に入れ替えました。")
        case .replacedWithNote:
            info("アップデートしました", "新しい版に入れ替えました。リンクになっている台本は置き換えていません（「準備」で確かめられます）。")
        case .notReplaced(let message):
            info("アップデートできませんでした", "\(message)。くわしい記録: ~/.claude/agent-dashboard/update.log")
        }
    }

    private func info(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
