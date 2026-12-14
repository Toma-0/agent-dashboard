import AppKit
import DashboardCore
import SwiftUI

/// 初回のセットアップ画面: 起動するまでに要るものを確かめ、足りないものの入れ方を出す。
/// 確かめと台本の配置は Onboarding（DashboardCore）。子・ファイルを待つので、画面の外で行う
struct OnboardingSheet: View {
    /// 必須のものがすべてそろったとき（初回の自動表示をやめるため）
    var onReady: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(RolePresets.publicSkillsKey) private var usePublicSkills = false
    @State private var skillsAvailable = false
    @State private var checks: [Onboarding.Check] = []
    @State private var loading = false
    @State private var placing = false
    @State private var placeMessage: String?
    @State private var copiedCommand: String?

    init(onReady: @escaping () -> Void = {}) {
        self.onReady = onReady
    }

    private var ready: Bool { !checks.isEmpty && Onboarding.requiredReady(checks) }
    private var canPlaceScripts: Bool {
        checks.contains { $0.id == "scripts" && $0.state == .notPlaced }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("起動までの準備").font(.title2.bold())
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("確かめ中") }
                Button("もう一度確かめる") { Task { await load() } }
                    .buttonStyle(DashboardButtonStyle(primary: false))
                    .disabled(loading || placing)
            }
            Text("この Mac で直接のワークスペースを動かすのに要るものを確かめます。入れる・ログインするのは、ターミナルでご自身で行ってください。")
                .font(.caption)
                .foregroundStyle(DashboardTheme.muted)
            VStack(alignment: .leading, spacing: 5) {
                Toggle("公開スキルを導入（任意）", isOn: $usePublicSkills)
                    .toggleStyle(.switch)
                    .disabled(!skillsAvailable)
                Text(skillsAvailable || loading
                     ? "開発・マダミス制作・調査・修正・レビューの5種類、計22担当に対応。新規作成時と「つなぎ直す」時に、担当ごとの判断基準と手順を渡します。このアプリ内だけで有効です。"
                     : "同梱の公開スキルを確認できません。導入せずに利用できます。")
                    .font(.caption)
                    .foregroundStyle(DashboardTheme.muted)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dashboardSurface()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(checks) { check in row(check) }
                    Divider()
                    updateSteps
                }
                .padding(10)
            }
            .dashboardSurface()
            if let placeMessage {
                Text(verbatim: placeMessage).font(.caption).foregroundStyle(DashboardTheme.ink)
            }
            if ready {
                Text("準備ができました。一覧の見出し「ワークスペース」の横の「＋」から、直接のワークスペースを作れます。")
                    .foregroundStyle(DashboardTheme.mint)
            }
            HStack {
                if canPlaceScripts {
                    Button("台本を置く") { Task { await placeScripts() } }
                        .buttonStyle(DashboardButtonStyle(primary: true))
                        .disabled(loading || placing)
                        .help("~/.claude/agent-dashboard/scripts/ に置きます。違う中身があれば、日時付きの控えを作ってから置きます")
                }
                Spacer()
                Button("閉じる") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 600)
        .task { await load() }
    }

    private func row(_ check: Onboarding.Check) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol(check.state))
                .foregroundStyle(color(check))
                .font(.system(size: 16))
                .accessibilityLabel(stateLabel(check.state))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: check.title).font(.system(size: 13, weight: .semibold))
                    Text(needLabel(check.need))
                        .font(.caption2)
                        .foregroundStyle(DashboardTheme.muted)
                        .padding(.horizontal, 5)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DashboardTheme.line))
                    Text(stateLabel(check.state)).font(.caption).foregroundStyle(color(check))
                }
                Text(verbatim: check.purpose).font(.caption).foregroundStyle(DashboardTheme.muted)
                if let fix = check.fix {
                    Text(verbatim: fix).font(.caption).foregroundStyle(DashboardTheme.ink)
                }
                if let command = check.command { commandLine(command) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    /// 新しい版に入れ替える手順（scripts/setup.sh の --replace-app を使う）。アプリは何も動かさず、案内だけ出す
    private var updateSteps: some View {
        DisclosureGroup("アップデートするとき") {
            VStack(alignment: .leading, spacing: 6) {
                Text("リポジトリの写しがある Mac のターミナルで、リポジトリの一番上のフォルダから行います。")
                    .font(.caption).foregroundStyle(DashboardTheme.muted)
                updateStep("1. main を最新にする", command: "git pull")
                updateStep("2. このアプリを閉じる（動いたままだと、入れ替えずに止まります）", command: nil)
                updateStep("3. 組み立てて /Applications のアプリを入れ替える（台本も新しい中身にします。違う中身は控えを作ってから置きます）",
                           command: "scripts/setup.sh --replace-app")
                updateStep("4. アプリを開き直す", command: nil)
            }
            .padding(.top, 4)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.vertical, 4)
    }

    private func updateStep(_ text: String, command: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text).font(.caption).foregroundStyle(DashboardTheme.ink)
            if let command { commandLine(command) }
        }
    }

    private func commandLine(_ command: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(DashboardTheme.terminal, in: RoundedRectangle(cornerRadius: 4))
            Button(copiedCommand == command ? "写しました" : "写す") { copy(command) }
                .buttonStyle(DashboardButtonStyle(primary: false))
                .help("コマンドをクリップボードに写す")
        }
    }

    private func symbol(_ state: Onboarding.State) -> String {
        switch state {
        case .ok: "checkmark.circle.fill"
        case .unknown: "questionmark.circle"
        default: "exclamationmark.circle"
        }
    }

    private func color(_ check: Onboarding.Check) -> Color {
        switch check.state {
        case .ok: DashboardTheme.mint
        case .unknown: DashboardTheme.muted
        default: needsAttention(check) ? DashboardTheme.warning : DashboardTheme.muted
        }
    }

    /// 欠けていると先に進めないものか（Claude Code・Codex CLI は、片方がそろっていれば任意と同じ扱い）
    private func needsAttention(_ check: Onboarding.Check) -> Bool {
        switch check.need {
        case .required: true
        case .oneOfAgents: !Onboarding.agentsReady(checks)
        case .optional: false
        }
    }

    private func needLabel(_ need: Onboarding.Need) -> String {
        switch need {
        case .required: "必須"
        case .optional: "任意"
        case .oneOfAgents: "どちらか1つ必須"
        }
    }

    private func stateLabel(_ state: Onboarding.State) -> String {
        switch state {
        case .ok: "OK"
        case .missing: "見つかりません"
        case .notLoggedIn: "ログインしていません"
        case .unknown: "確かめられませんでした"
        case .notPlaced: "置いていません"
        case .linkDiffers: "リンクの中身が違います"
        }
    }

    private func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copiedCommand = command
    }

    @MainActor
    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        skillsAvailable = await Task.detached(priority: .userInitiated) {
            RolePresets.bundledSkillPresets != nil
        }.value
        let result = await Task.detached(priority: .userInitiated) { Onboarding.checkAll() }.value
        checks = result
        if Onboarding.requiredReady(result) { onReady() }
    }

    @MainActor
    private func placeScripts() async {
        guard !placing, let source = Onboarding.bundledScripts else { return }
        placing = true
        let destination = Onboarding.scriptsDestination
        let result = await Task.detached(priority: .userInitiated) {
            Onboarding.placeScripts(source: source, destination: destination)
        }.value
        placing = false
        placeMessage = Self.describe(result)
        await load()
    }

    /// 決まった文だけで結果を言う（ファイル名と控えの名前だけを入れる）
    static func describe(_ result: Onboarding.PlaceResult) -> String {
        var lines: [String] = []
        if !result.placed.isEmpty { lines.append("置いた: " + result.placed.joined(separator: "・")) }
        if !result.replaced.isEmpty { lines.append("置き換えた: " + result.replaced.joined(separator: "・")) }
        if !result.backups.isEmpty { lines.append("前の中身の控え: " + result.backups.joined(separator: "・")) }
        if !result.kept.isEmpty { lines.append("同じ中身なので、そのまま: " + result.kept.joined(separator: "・")) }
        if !result.skippedLinks.isEmpty { lines.append("リンクなので触らなかった: " + result.skippedLinks.joined(separator: "・")) }
        if !result.failed.isEmpty { lines.append("置けなかった: " + result.failed.joined(separator: "・")) }
        return lines.isEmpty ? "置くものはありませんでした。" : lines.joined(separator: "\n")
    }
}
