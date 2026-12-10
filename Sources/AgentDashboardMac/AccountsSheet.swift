import AppKit
import DashboardCore
import SwiftUI

/// ワークスペースごとに使う Claude・Codex のアカウント（会社用・個人用など）を登録する画面（AgentAccounts）。
/// アプリはログインしない・設定を写さない。ログインと設定の写しは、持ち主がターミナルで動かす命令を見せるだけ
struct AccountsSheet: View {
    /// 登録が変わったら呼ぶ（作る画面の選択肢を読み直すため）
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var accounts: [AgentAccount] = []
    @State private var kind: AgentKind = .claude
    @State private var name = ""
    @State private var folder = "~/.claude-"
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("アカウント").font(.headline)
            Text(verbatim: "いつもの（~/.claude・~/.codex）のほかに使うアカウントを、設定フォルダで分けて登録します。ワークスペースを作るときに選べます。あとから変えられません。")
                .font(.caption).foregroundStyle(DashboardTheme.muted)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if accounts.isEmpty {
                        Text("登録したアカウントはありません").foregroundStyle(DashboardTheme.muted)
                    }
                    ForEach(accounts) { account in row(account) }
                }
            }
            .frame(maxHeight: 320)
            Divider()
            Text("足す").font(.subheadline.weight(.semibold))
            Picker("種類", selection: Binding(get: { kind }, set: { chooseKind($0) })) {
                Text("Claude").tag(AgentKind.claude)
                Text("Codex").tag(AgentKind.codex)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 200)
            TextField("名前（例: 個人）", text: $name)
            TextField("設定フォルダ（例: ~/.claude-personal）", text: $folder)
            if let error { Text(error).foregroundStyle(DashboardTheme.pink) }
            HStack {
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("足す") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(busy).padding(20).frame(width: 560)
        .task { await reload() }
    }

    private func row(_ account: AgentAccount) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(account.agentKind == .codex ? "Codex" : "Claude").font(.caption).foregroundStyle(DashboardTheme.muted)
                Text(account.name).font(.body.weight(.semibold))
                Text(account.folder).font(.caption).foregroundStyle(DashboardTheme.muted).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("外す") { remove(account) }
            }
            if let login = AgentAccounts.loginCommand(account) {
                command("1. ログイン（ターミナルで1回だけ。ブラウザで、このアカウントでログインする）", login)
            }
            if let copy = AgentAccounts.copySettingsCommand(account) {
                command("2. いつもの設定を写す（使うときだけ。\(AgentAccounts.settingsToCopy(account.agentKind ?? .claude).joined(separator: "・"))。あるものは上書きしない）", copy)
            }
        }
        .padding(10)
        .background(DashboardTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func command(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(DashboardTheme.muted)
            HStack(alignment: .top) {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button("写す") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
        }
    }

    /// 種類を変えたら、フォルダの例も変える（打ちかけなら残す）
    private func chooseKind(_ next: AgentKind) {
        let old = "~/" + (AgentAccounts.folderPrefix(kind) ?? "") + "-"
        kind = next
        if folder.isEmpty || folder == old { folder = "~/" + (AgentAccounts.folderPrefix(next) ?? "") + "-" }
    }

    /// ファイルを読むので、画面の外で（AGENTS.md 5）
    private func reload() async {
        let loaded = await Task.detached(priority: .userInitiated) { () -> [AgentAccount]? in try? AccountStore().load() }.value
        if let loaded { accounts = loaded } else { error = "アカウントの一覧（accounts.json）を読めませんでした" }
    }

    private func add() {
        busy = true
        let name = name, kind = kind, folder = folder
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) { _ = try AccountStore().add(name: name, kind: kind, folderText: folder) }.value
                self.name = ""
                self.folder = "~/" + (AgentAccounts.folderPrefix(kind) ?? "") + "-"
                error = nil
                await reload()
                changed()
            } catch { self.error = (error as? PairHubError)?.description ?? "保存できませんでした。" }
        }
    }

    private func remove(_ account: AgentAccount) {
        busy = true
        let id = account.id
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) { try AccountStore().remove(id: id, pairs: PairStore()) }.value
                error = nil
                await reload()
                changed()
            } catch { self.error = (error as? PairHubError)?.description ?? "外せませんでした。" }
        }
    }
}
