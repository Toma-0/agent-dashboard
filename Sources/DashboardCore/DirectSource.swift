import Foundation

/// 直接つなぐ組の持ち主（167番 3節、178番）。組ごとに Claude と Codex のつなぎを持つ。
/// - 知らせを読み続ける処理（Task）が、状態・発言・要求・使用率を組の様子に入れる。答え待ちで止めない
/// - つなぎ直すと世代が変わり、前の TargetKey・RequestKey は staleTarget・staleRequest
/// - 会話の ID が分かったら PairStore に保存し、openPair で再開する
/// - 履歴は、このアプリが開いている間に送ったもの・届いた発言だけ（再開前の会話は出ない。178番 D）
/// - 相方への取り次ぎ（190番）: 子が notify.sh で outbox/ に置いた文を見回りで拾い、相方が空いていれば送る
public actor DirectSource: ManagedPairSource, ScreenPairSource {
    /// つなぎを作る（試しでは、ふりに差し替える）。渡す値は子に渡す環境変数（AGENT_DASHBOARD_PAIR_ID）
    public struct Factory: Sendable {
        public var claude: @Sendable (_ environment: [String: String]) -> AgentConnection
        public var codex: @Sendable (_ environment: [String: String]) -> AgentConnection
        /// 開いたとき（作ったとき・開き直したとき）に、2人に ping・pong を送り合ってもらう（#16）。本物だけで入れる
        public var pingOnOpen = false
        public var supportsDelegation: @Sendable (AgentKind) -> Bool = { _ in false }
        public var authenticateFullAccess: @Sendable (TargetKey) async -> Bool = { _ in false }
        /// pong を待つ長さ
        public var pingTimeout: Duration = .seconds(180)
        /// 「実行してよいか」のうち、読むだけと分かるもの（PermissionTriage）を、アプリが許可する。
        /// ほかは今までどおり持ち主に回す。アプリが拒否を決めるのは、下の autoDenyUnallowable だけ
        public var autoAllowReadOnly = false
        /// 「実行してよいか」のうち、許可できない形（拒否しか押せない）ものは、持ち主に回さずアプリが拒否し、
        /// 決まった理由（autoDenyReason）を返す。画面の末尾に1行残す（ユーザーさんが 2026-12-10 に決めた。#130）
        public var autoDenyUnallowable = false
        /// 規則で持ち主に回した許可の求めを、AI に見てもらう（PermissionJudge）。どれにも説明を付け、
        /// PermissionTriage.aiMayAllow に当たるものは、AI が許可してよいと答えたらアプリが「今回だけ許可」を送る。nil なら使わない
        public var judge: PermissionJudge?
        /// 使っていない組を自動で閉じるまでの長さ（子のメモリを空けるため）。nil なら閉じない
        public var idleClose: Duration? = .seconds(5 * 60)
        public var openPullWatchPairs: (@MainActor @Sendable () -> Set<String>)?
        /// AI が watch-pr.sh で頼んだ PR の監視を受け取る（渡し先を決めるのはアプリ）。nil なら watch-requests/ を拾わない
        public var pullWatchRequested: (@MainActor @Sendable ([PullWatchRequest]) -> Void)?

        /// 本物の Claude・Codex。開発用に、アプリを起動するときの環境変数 AGENT_DASHBOARD_MOCK_CLAUDE・AGENT_DASHBOARD_MOCK_CODEX に
        /// scripts/mock-*.py の場所があれば、ふりに差し替える（利用枠を使わずに画面を試すため。保存した設定からは読まない）。
        /// ふりの Codex は、組のフォルダ名で場面を選ぶ（名前が pair のフォルダを使う）
        /// 本物の Claude にだけ、notify.sh・set-task.sh・board.sh（#65。本物ではまだ確かめていない）を許可なしで動かせる指定を足す（201番。くろが本物で確かめた形。
        /// dashboard-dump の --relay-real-probe にも同じ文字列がある。変えるときは2か所を合わせる）
        /// 台本を家の絶対パスで書いた形は ~/ の指定では通らず、許可を求められた（288番、本物で確かめた）ので、その形も足す
        /// 2人には起動時に、相方への送り方（partnerInstructions）を渡す。Claude は --append-system-prompt、Codex は developerInstructions。
        /// 役と相方の種類は、渡す環境変数（AGENT_DASHBOARD_AGENT・AGENT_DASHBOARD_PARTNER_KIND）から読む（#26）
        /// 担当の決まり（AGENT_DASHBOARD_ROLE_INSTRUCTIONS）があれば足し、Claude のスキル（AGENT_DASHBOARD_ROLE_PLUGIN）は --plugin-dir で渡す
        public static var live: Factory {
            let env = ProcessInfo.processInfo.environment
            let mockClaude = env["AGENT_DASHBOARD_MOCK_CLAUDE"].flatMap { $0.isEmpty ? nil : $0 }
            let mockCodex = env["AGENT_DASHBOARD_MOCK_CODEX"].flatMap { $0.isEmpty ? nil : $0 }
            var factory = Factory(
                claude: { childEnv in
                    ClaudeConnection(executable: mockClaude,
                                     extraArgs: mockClaude == nil ? ["--allowedTools", "Bash(bash ~/.claude/agent-dashboard/scripts/notify.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/board.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/deliver.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/plan.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/tag.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/watch-pr.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/roadmap.sh:*)",
                                                                     "Bash(bash ~/.claude/agent-dashboard/scripts/device.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/notify.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/set-task.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/board.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/deliver.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/plan.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/tag.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/watch-pr.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/roadmap.sh:*)",
                                                                     "Bash(bash \(NSHomeDirectory())/.claude/agent-dashboard/scripts/device.sh:*)",
                                                                     "--append-system-prompt",
                                                                     DirectSource.launchInstructions(environment: childEnv, kind: .claude)]
                                                                    + DirectSource.pluginArgs(environment: childEnv)
                                                                    + DirectSource.modelArgs(environment: childEnv)
                                                                  : ["--scenario", "pair"],
                                     environment: childEnv)
                },
                codex: { childEnv in
                    CodexConnection(executable: mockCodex,
                                    model: DirectSource.model(environment: childEnv),
                                    developerInstructions: DirectSource.launchInstructions(environment: childEnv, kind: .codex),
                                    environment: childEnv,
                                    extraArgs: mockCodex == nil ? DirectSource.liveCodexArgs(environment: childEnv) : [])
                })
            // ふりは ping・pong の頼みを知らないので、本物のときだけ
            factory.pingOnOpen = mockClaude == nil && mockCodex == nil
            factory.supportsDelegation = { kind in
                kind == .claude ? ClaudeConnection.supportsDelegation : CodexConnection.supportsDelegation
            }
            factory.autoAllowReadOnly = true
            factory.autoDenyUnallowable = true
            // 本物の Claude を使うときだけ（ふりのときは利用枠を使わないよう、AI に見てもらわない）
            factory.judge = mockClaude == nil ? PermissionJudge.live() : nil
            return factory
        }

        public init(claude: @escaping @Sendable ([String: String]) -> AgentConnection,
                    codex: @escaping @Sendable ([String: String]) -> AgentConnection) {
            self.claude = claude
            self.codex = codex
        }
    }

    private struct Member {
        /// 種類（#26。同じ種類が2人いることがある）
        var kind: AgentKind
        var connection: AgentConnection?
        var generation = 0
        var conversation: String?
        var status = AgentStatus.idle
        var state = MemberConnection.disconnected("開いていません")
        var contextPercent: Double?
        var fiveHour: Double?
        var sevenDay: Double?
        /// 届いた順
        var pending: [ConnectionRequest] = []
        var pendingDates: [String: Date] = [:]
        /// 止めたが、まだ子が終わったと分かっていない前のつなぎ。開き直すたびに引き継ぎ、全部の終わりを待ってから起動する
        /// （続けて開き直すと、間の起動前のつなぎはすぐ終わり扱いになり、最初の子の終わりを待たなくなるため。273番 必須）
        var stopping: [AgentConnection] = []
        /// 持ち主が、読むだけと言い切れない命令（cd を含むかもしれない）を許可した。Claude の命令は実行場所が届かないので、
        /// このあとは作業フォルダで動くと決められず、自動の許可をしない（つなぎ直すと子は作業フォルダから始まるので戻る）
        var cwdMayHaveMoved = false
        /// 要求ごとの AI の説明（PermissionJudge）
        var advice: [String: PermissionAdvice] = [:]
        /// AI が見ていて、許可してよいと答えたらアプリが許可を送ってよい要求。持ち主が答えたら外す（二度送らないため）
        var judging: Set<String> = []
        /// 選べるモデル（#135。Codex が model/list で返した名前。Claude は使わない）
        var models: [String] = []
        var replacementModel: String?
        var needsBoardResume = false
        var access: MemberAccess?
        var canDelegate = false
        /// 持ち主がまとめて承認した予定の命令（#132）と、承認したときのつなぎの世代・予定の印（plan.sh が書くたびに変わる）。
        /// つなぎ直した・予定が書き直された（同じ命令でも）ら使わない
        var approvedPlan: Set<String> = []
        var approvedPlanGeneration = -1
        var approvedPlanRevision: String?
    }

    private struct Runtime {
        var stored: StoredPair
        var delegationUnavailable = Set<MemberRole>()

        func defaultMode(for role: MemberRole) -> MemberAccess? {
            if stored.defaultAccess == .delegated && delegationUnavailable.contains(role) { return .ask }
            return stored.defaultAccess?.mode
        }
        /// 役ごと（#26）
        var members: [MemberRole: Member]
        var messages: [PairMessage] = []
        /// 人ごとの画面の末尾の行（届いた文・発言・使った道具。開き直しても残す。284番）
        var screens: [MemberRole: [ScreenRow]] = [:]
        var recentFiles: [String] = []
        /// 閉じている（開くまで・閉じたあと）。取り次ぎの見回りをしない
        var closed = true
        /// 取り次げない文を failed/ に移した、などの警告（本文は入れない）。開き直すと消える
        var relayWarning: String?
        /// 担当の役の画面に出す名前（開くときに役の型から読む。画面の名前に添えるため）
        var dutyNames: [MemberRole: String] = [:]
        /// 「このワークスペースでは許可」で覚えた種類（#130）。保存しない
        var workspaceRules: Set<String> = []
        /// 開いたあと、2人がつながったら ping・pong を始める（#16）
        var pingRequested = false
        /// 待っている pong の印。nil は待っていない
        var pingToken: String?
        /// 最後に「使っている」と見えた時（開いた・送った・子から知らせが届いた・見回りで作業中・答え待ち・起動中・確かめ中と見えた）。
        /// 使っていない組を閉じる見回りで使う
        var lastBusy = ContinuousClock.now
        /// 許可の AI 判定（PermissionJudge）に使う Claude のアカウントの設定フォルダ。開いたときに確かめたもの。nil はいつもの
        var judgeAccountFolder: String?

        init(stored: StoredPair) {
            self.stored = stored
            var members: [MemberRole: Member] = [:]
            for item in stored.resolvedMembers {
                if let role = MemberRole(rawValue: item.role), let kind = AgentKind(rawValue: item.kind) {
                    members[role] = Member(kind: kind)
                }
            }
            self.members = members
        }
    }

    /// 画面の1行。entry は足したときのまとまりの番号（送れなかった文の行を、あとから消すため。302番 必須3）
    private struct ScreenRow {
        let entry: Int
        let text: String
    }

    /// 画面に足したまとまりの通し番号
    private var screenEntry = 0
    /// 送っている途中の文のまとまり。届いていないと分かれば消すので、行の上限の数に入れない（307番 必須1）
    private var pendingScreen = Set<Int>()

    public nonisolated let origin = PairOrigin.direct
    /// 子に渡す環境変数
    /// - AGENT_DASHBOARD_PAIR_ID: direct-<UUID>
    /// - AGENT_DASHBOARD_DIR: 組の作業用の場所（<workRoot>/direct-<UUID>）。set-task.sh は task.json に、notify.sh は outbox/ に書く
    /// - AGENT_DASHBOARD_AGENT: 役 a〜e（notify.sh の送り主・set-task.sh の名前。#26）
    /// - AGENT_DASHBOARD_PARTNER_KIND: 相方の種類 claude か codex（2人の組の前の形。#26）
    /// - AGENT_DASHBOARD_TEAM: 組の全員の役と種類（例: a:claude,b:codex,c:codex。ほかの人への送り方の決まりを作るため）
    /// - AGENT_DASHBOARD_ROLE_INSTRUCTIONS: 担当の決まりの文のファイル（役の型があるワークスペースだけ。RoleLaunch）
    /// - AGENT_DASHBOARD_ROLE_PLUGIN: スキルのプラグインのフォルダ（スキルがある担当の Claude だけ）
    /// - AGENT_DASHBOARD_MODEL: 持ち主が選んだモデル（#135。選んだ人だけ。Factory が起動の指定に直す）
    /// 場所は一時フォルダの中にする（Codex の workspaceWrite の隔離でも書けるように。~/.claude は書けない）
    /// 直接の組の2人に起動時に渡す決まり。台本（notify.sh・set-task.sh）で、役の名前（a・b。#26）を使って
    /// 相方に作業を託し、返事を受け取れるようにする
    public static func partnerInstructions(role: MemberRole, kind: AgentKind, partnerKind: AgentKind) -> String {
        let partner: MemberRole = role == .a ? .b : .a
        let team: [(role: MemberRole, kind: AgentKind)] = role == .a
            ? [(role: .a, kind: kind), (role: partner, kind: partnerKind)] : [(role: partner, kind: partnerKind), (role: role, kind: kind)]
        return teamInstructions(role: role, team: team)
    }

    /// 組の1人に起動時に渡す決まり。team は組の全員（役 a・b・c… の順。自分も入れる）。2人なら相方1人、3人からは自分以外の全員を宛先として伝える
    public static func teamInstructions(role: MemberRole, team: [(role: MemberRole, kind: AgentKind)]) -> String {
        let kind = team.first { $0.role == role }?.kind ?? .claude
        func name(_ member: (role: MemberRole, kind: AgentKind)) -> String {
            displayName(kind: member.kind, role: member.role, sameKind: team.filter { $0.kind == member.kind }.count > 1)
        }
        let me = name((role: role, kind: kind))
        let others = team.filter { $0.role != role }
        let pair = others.count == 1
        let othersText = others.map { "\(name($0))（役の名前 \($0.role.rawValue)）" }.joined(separator: "・")
        let header = pair
            ? "あなたは Agent Dashboard の「直接の組」の \(me)（役の名前 \(role.rawValue)）です。相方の \(othersText)も、同じフォルダで別に動いています。"
            : "あなたは Agent Dashboard の「直接の組」の \(me)（役の名前 \(role.rawValue)）です。ほかに \(othersText)の \(others.count) 人も、同じフォルダで別に動いています。"
        let to = pair ? others[0].role.rawValue : "<宛先の役の名前>"
        let toNames = others.map { $0.role.rawValue }.joined(separator: "・")
        let fromText = pair ? "「[\(name(others[0])) から]」" : others.map { "「[\(name($0)) から]」" }.joined(separator: "・")
        return """
        \(header)
        \(pair ? "相方" : "ほかの人")とのやりとりは、次の台本でできます。
        - \(pair ? "相方" : "ほかの人")に作業を託す・結果や質問を返すとき: `bash ~/.claude/agent-dashboard/scripts/notify.sh \(to) "<文>"` を実行する。宛先は役の名前（\(toNames)）。アプリが\(pair ? "相方" : "相手")の入力として届ける。
        - \(pair ? "相方" : "ほかの人")から届く文は\(fromText)で始まる。
        - \(pair ? "相方に" : "")送ったあと、返事を同じ番の中で待ち続けない（sleep で待つなど）。自分の番を終えれば、\(pair ? "相方の" : "")返事は新しい入力として届く。
        - やっている作業の一言: `bash ~/.claude/agent-dashboard/scripts/set-task.sh \(role.rawValue) "<一言>" [済んだ数/全体]`
        - ほかのワークスペースとも分け合う作業表: `bash ~/.claude/agent-dashboard/scripts/board.sh list`（表を読む）・`board.sh add "<題>" "<中身>"`（作業を置く）・`board.sh take`（待っている作業を1つ取る）・`board.sh done <番号>`（取った作業を終える）・`board.sh release <番号>`（取った作業をやめて表に戻す）。どれも `bash ~/.claude/agent-dashboard/scripts/board.sh` の形で動かす。
        - take のあとは、自分の番を終える。取れた作業の中身（または、待っている作業が無いこと）は「[作業表から]」で始まる文で届く。
        - 作業表を使うとき: 作業を分けて、自分ではすぐにやらない分（ほかの人やあとのだれかがやれる分）ができたら、1つずつ `board.sh add` で置く。置く前に `board.sh list` で、同じ作業がもう無いかを見る。進行管理の担当がいる組では、その担当が置く。いなければ、分けた人が置く。
        - 手が空いた（頼まれている作業が無い）ときは、`board.sh take` で待っている作業を1つ取る。表から取った作業を終えたら `board.sh done <番号>`、続けられないときは `board.sh release <番号>` で表に戻す。「[作業表から] 待っている作業はありません。」と届いたら、続けて take しない（次の頼みが届くまで待つ）。
        - これらの台本は、ほかの命令（`; echo` や `&&` など）をつなげずに、単独で実行する。つなげると許可を求める画面が出る。終了コードは道具の結果で分かる。
        - notify.sh・set-task.sh・board.sh は隔離のままで動く。上の権限（require_escalated など、隔離の外で動かす求め）は求めない。
        - 「[状況]」で始まる文は、アプリからのお知らせ（例: \(pair ? "相方" : "ほかの人")が待機中になった）。返事も notify.sh も要らない。必要なら作業の進め方に生かす。
        """
    }

    /// Claude＋Codex の組の決まり（a が Claude、b が Codex）
    public static func partnerInstructions(for kind: AgentKind) -> String {
        partnerInstructions(role: kind == .claude ? .a : .b, kind: kind, partnerKind: kind == .claude ? .codex : .claude)
    }

    /// 子に渡した環境変数から決まりを作る。組の全員（AGENT_DASHBOARD_TEAM）があればそれを使う。
    /// 無ければ相方の種類から2人の組を作り、それも無ければ Claude＋Codex の組（a が Claude、b が Codex）とみなす
    /// AGENT_DASHBOARD_WORKTREE_LFS が 1 なら、LFS の中身の取り方（worktreeLFSInstructions）を足す（#84）
    static func partnerInstructions(environment: [String: String], kind: AgentKind) -> String {
        let base = baseInstructions(environment: environment, kind: kind)
        return environment[worktreeLFSEnvironment] == "1" ? base + "\n" + worktreeLFSInstructions : base
    }

    private static func baseInstructions(environment: [String: String], kind: AgentKind) -> String {
        let role = environment[agentEnvironment].flatMap(MemberRole.init(rawValue:)) ?? (kind == .claude ? .a : .b)
        if let team = environment[teamEnvironment].flatMap(parseTeam), team.contains(where: { $0.role == role && $0.kind == kind }) {
            return teamInstructions(role: role, team: team)
        }
        let partnerKind = environment[partnerKindEnvironment].flatMap(AgentKind.init(rawValue:))
            .flatMap { $0 == .claude || $0 == .codex ? $0 : nil } ?? (kind == .claude ? .codex : .claude)
        return partnerInstructions(role: role, kind: kind, partnerKind: partnerKind)
    }

    /// 起動時に渡す決まり: 送り方の決まり（partnerInstructions）に、担当の決まり（AGENT_DASHBOARD_ROLE_INSTRUCTIONS のファイル）を足す
    public static func launchInstructions(environment: [String: String], kind: AgentKind) -> String {
        var base = partnerInstructions(environment: environment, kind: kind) + "\n\n" + planInstructions(environment: environment)
            + "\n\n" + tagInstructions(environment: environment) + "\n\n" + watchInstructions + "\n\n" + roadmapInstructions(environment: environment)
            + "\n\n" + guidelineInstructions
        let questionTool = kind == .claude ? "AskUserQuestion" : "request_user_input"
        base += "\n\n利用者の判断や入力が必要なときは、通常モードでも必ず \(questionTool) を使う。決めてほしいこと、選択肢と影響を短く示し、自由入力も受け付ける。文章だけの問いかけや実行許可で代用しない。回答に依存する作業は回答まで止める。取消・中断・無回答を同意とみなさず、決定済みのことは聞き直さない。"
        guard let path = environment[roleInstructionsEnvironment], let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return base }
        return base + "\n\n" + text + "\n\n" + deliverInstructions
    }

    /// 予定の命令の見せ方（#132）。役の名前は AGENT_DASHBOARD_AGENT（無ければ <役の名前>）
    public static func planInstructions(environment: [String: String]) -> String {
        let role = environment[agentEnvironment].flatMap { $0.isEmpty ? nil : $0 } ?? "<役の名前>"
        return """
        仮想端末を操作する時は毎回 "$AGENT_DASHBOARD_DIR/device/SKILL.md" を読み直し、選択中の端末だけを使う。未選択・接続不一致なら操作しない。
        仮想端末が要る時は `bash ~/.claude/agent-dashboard/scripts/device.sh android` か `bash ~/.claude/agent-dashboard/scripts/device.sh ios` を実行する。アプリが、ほかのワークスペースが使っていない端末を選び（無ければ停止中のものを起動し、それも無ければ新しく作る）、device/SKILL.md に書く。つなげる端末は1台で、別の種類を頼むと前の端末は返る。使い終わったら `bash ~/.claude/agent-dashboard/scripts/device.sh release` で返す（device.sh で取った端末はアプリが止める）。準備中と出たら、少し待って同じ命令をもう一度動かす。device.sh はほかの命令をつなげずに単独で実行し、隔離のままで動かす（上の権限は求めない）。
        予定の命令の見せ方:
        - 許可が要りそうな命令（組み立て・試し・書き出しなど）をいくつか続けて動かす作業を始める前に、`bash ~/.claude/agent-dashboard/scripts/plan.sh \(role) "<命令1>" "<命令2>" ...` で、動かす予定の命令をそのままの字で並べる。人が1件ずつ見てまとめて承認すると、字まで同じ命令の確認はアプリが許可する。
        - 予定に書いた命令は、書いたとおりの字で動かす（空白・引数の順が1字でも違うと、ふつうの確認になる）。消す・送る命令や、作業フォルダの外を使う命令は、承認されずにその時に聞かれる。
        - 作業が変わったら、新しい予定で書き直す（前の予定と承認は消える）。命令を書かずに `plan.sh \(role)` だけ動かすと、予定を消す。
        """
    }

    /// 工数のタグのつけ方。役の名前は AGENT_DASHBOARD_AGENT（無ければ <役の名前>）
    public static func tagInstructions(environment: [String: String]) -> String {
        let role = environment[agentEnvironment].flatMap { $0.isEmpty ? nil : $0 } ?? "<役の名前>"
        return """
        工数のタグ:
        - 取り組む機能が決まったとき・変わったときに、`bash ~/.claude/agent-dashboard/scripts/tag.sh \(role) "<機能の名前>"` を実行する。アプリは、だれかが作業中だった時間を、このタグ（機能）ごとに月でまとめる。
        - タグはワークスペースに1つで、だれが書いても同じ。同じ機能なら毎回同じ名前を使う。`tag.sh \(role)` だけ動かすと、今のタグが出る（変えない）。
        - tag.sh はほかの命令をつなげずに単独で実行し、隔離のままで動かす（上の権限は求めない）。
        """
    }

    /// 作った PR の監視の頼み方（watch-pr.sh）
    public static let watchInstructions = """
    PR の監視の頼み方:
    - 自分が作った PR のうち、レビューの指摘を見張って直してほしいものは、`bash ~/.claude/agent-dashboard/scripts/watch-pr.sh <PR番号>` を実行する。アプリが、同じリポジトリの修正ワークスペースの監視担当に渡す。渡し先が決まらないときは、人が選ぶ。
    - 監視が要らない PR には動かさない。同じ PR は1回だけ頼む。
    - watch-pr.sh はほかの命令をつなげずに単独で実行し、隔離のままで動かす（上の権限は求めない）。
    """

    /// AI で作業するときの決まり（デジタル庁「AI 駆動開発実践ガイドブック」1.0版 2026-12-17 から、持ち主が選んだもの）。全員に渡す
    public static let guidelineInstructions = """
        AI で作業するときの決まり:
        - 作業は「調査 → 方針の確認 → 実装 → 検証」の順に進める。実装の前に方針（直す場所・やり方・影響）を確かめる。
        - 同じ直し方で2回失敗したら、3回目は同じ直し方を試さずに止め、何を試してどう失敗したかを伝える。
        - 完了は、実際に動かして確かめた結果で決める。ビルドが通っただけ・AI がそう言っただけで完了にしない。
        - テストの期待結果は要求・仕様（受け入れ条件）から決める。実装を動かした結果を期待結果にしない。
        - 本番環境の操作（公開中のサービス・本番のデータや設定を変えること）はしない。要るときは持ち主に頼む。
        - AI が作ったものは必ず確かめる。「AI が作ったから」「AI が正しいと言ったから」は、確かめなかった理由にならない。
        """

    /// 全体の予定から計画を作るときの書き方。役の名前は AGENT_DASHBOARD_AGENT（無ければ <役の名前>）
    public static func roadmapInstructions(environment: [String: String]) -> String {
        let role = environment[agentEnvironment].flatMap { $0.isEmpty ? nil : $0 } ?? "<役の名前>"
        return """
        全体の予定からの計画:
        - 持ち主から全体の予定（仕様のページの URL など）を渡されて計画を頼まれたら、中身を読み、ストーリーを着手する順に上から下へ並べる。Notion のページは Notion の道具で読む。
        - `bash ~/.claude/agent-dashboard/scripts/roadmap.sh \(role) new "<計画の名前>" "<出どころ>"` で始め、ストーリーごとに `roadmap.sh \(role) add "<題>" "<中身（概要・完了条件・注意点）>" "<依存の番号 例: 1,3。無ければ空>" "<担当>" "<型のID>"` を順に動かす。担当は、持ち主の分なら空、デザインなどほかの人の分ならその人の名前。型のID は、そのストーリーのワークスペースの役の型（調べものは research、実装は development など。省けばプロジェクトの型）。依存は、もう足したストーリーの番号だけ書ける。
        - ストーリーが済んだら `roadmap.sh \(role) done <番号>`。`roadmap.sh \(role)` だけ動かすと、今の計画が出る（変えない）。
        - 「新しいプロジェクト」（案内役・PdM・PJM のワークスペース）の計画では、担当が空で前のストーリー（依存。無ければ1つ上）が済んだものを、アプリが自動でワークスペースにして頼む。開始の操作は無く、持ち主の OK も要らない。
        - それ以外の計画では、計画を作っただけではワークスペースは作らない。どれを動かすかは持ち主がアプリの「計画」で決める。
        - ほかの人へのリマインドは、「[計画から]」で頼まれたときだけ下書きにする（`roadmap.sh \(role) remind <番号> "<相手>" "<チャンネル>" "<文>"`）。Slack などの外へは、アプリから「[計画から] 持ち主が…送ってよいと決めました」と届いたときだけ、届いた中身のとおりに送る。
        - roadmap.sh はほかの命令をつなげずに単独で実行し、隔離のままで動かす（上の権限は求めない）。
        """
    }

    /// 担当がある組の人にだけ渡す、成果物の渡し方（役の作り替えの段階4の2）
    public static let deliverInstructions = """
    成果物の渡し方:
    - HTML のモックや SwiftUI のコードを作ったら、ワークスペースのフォルダの中に置き、`bash ~/.claude/agent-dashboard/scripts/deliver.sh <ファイルの場所> "<ひとこと>"` を実行する。アプリが「成果物」の一覧に出し、HTML は人がアプリの中で見られる。
    - HTML は JavaScript を動かさず、外（ネット・ほかのフォルダ）からは何も読み込まずに見せる。見た目は HTML と CSS だけで作り、画像は同じフォルダの中に置いて相対の場所で読む。
    - 渡せるのは .html・.htm・.swift だけ（1つ 5MB まで）。画像は deliver.sh を使わない（作った画像は、アプリが自分で一覧に出す）。
    """

    /// 持ち主が選べる Claude のモデル（#135。claude の --model が受ける別名）
    public static let claudeModels = ["opus", "sonnet", "haiku"]

    /// 選んだモデル（AGENT_DASHBOARD_MODEL）。名前の形でなければ nil（決まりのまま起動する）
    public static func model(environment: [String: String]) -> String? {
        environment[modelEnvironment].flatMap { isModelName($0) ? $0 : nil }
    }

    static func effort(environment: [String: String]) -> String? {
        guard let value = environment[effortEnvironment], value == "medium" || value == "high" else { return nil }
        return value
    }

    /// Claude に足す引数。選んだモデルと役の推論量を、この起動だけに指定する。
    public static func modelArgs(environment: [String: String]) -> [String] {
        var args = model(environment: environment).map { ["--model", $0] } ?? []
        if let effort = effort(environment: environment) { args += ["--effort", effort] }
        return args
    }

    /// モデルの名前の形か（英数字で始まり、英数字と . _ - : / だけ、100 文字まで。起動の指定に紛れ込ませないため）
    public static func isModelName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= 100 else { return false }
        func allowed(_ c: Unicode.Scalar) -> Bool { c.isASCII && (CharacterSet.alphanumerics.contains(c) || "._-:/".unicodeScalars.contains(c)) }
        return first.isASCII && CharacterSet.alphanumerics.contains(first) && name.unicodeScalars.allSatisfy(allowed)
    }

    /// その人が選べるモデル（決まりのまま＝nil は含めない）
    static func modelChoices(kind: AgentKind, codexModels: [String]) -> [String] {
        kind == .claude ? claudeModels : codexModels
    }

    /// Claude に足す引数: スキルのプラグイン（AGENT_DASHBOARD_ROLE_PLUGIN）があれば --plugin-dir で渡す（その起動だけに読み込む）
    public static func pluginArgs(environment: [String: String]) -> [String] {
        environment[rolePluginEnvironment].map { ["--plugin-dir", $0] } ?? []
    }
    /// アプリが作った worktree に Git LFS のファイルがあるとき、子に渡す決まり（#84）
    public static let worktreeLFSInstructions = "- この作業のフォルダ（アプリが作った git の worktree）では、Git LFS のファイルが中身の代わりにポインタで入っている（アプリは安全のため LFS を動かさずに作った）。LFS のファイルの中身が要るときは、`git lfs pull` で取る。取れない（ネットにつながらない・git lfs が無いなど）ときは、ユーザーに伝える。"

    /// AGENT_DASHBOARD_TEAM の値（例: a:claude,b:codex,c:codex）。役 a から順に、2〜5 人
    static func teamValue(_ team: [(role: MemberRole, kind: AgentKind)]) -> String {
        team.map { "\($0.role.rawValue):\($0.kind.rawValue)" }.joined(separator: ",")
    }

    /// AGENT_DASHBOARD_TEAM を読む。形が違う（役が a から順でない・種類が claude か codex でない・人数が 2〜5 でない）ときは nil
    static func parseTeam(_ value: String) -> [(role: MemberRole, kind: AgentKind)]? {
        var team: [(role: MemberRole, kind: AgentKind)] = []
        for (index, part) in value.split(separator: ",", omittingEmptySubsequences: false).enumerated() {
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2, index < MemberRole.allCases.count, let role = MemberRole(rawValue: String(pieces[0])),
                  role == MemberRole.allCases[index], let kind = AgentKind(rawValue: String(pieces[1])), kind == .claude || kind == .codex
            else { return nil }
            team.append((role: role, kind: kind))
        }
        return (2...RolePresets.maxMembers).contains(team.count) ? team : nil
    }

    /// 画面・知らせに出す名前。同じ種類が2人以上のときだけ役を添える（例: Claude（a））
    public static func displayName(kind: AgentKind, role: MemberRole, sameKind: Bool) -> String {
        let name = kind == .claude ? "Claude" : "Codex"
        return sameKind ? "\(name)（\(role.rawValue)）" : name
    }

    /// 1人が作業を終えて待機中になったときに、作業中のほかの人へ送る知らせ（ユーザーさんの頼み:
    /// 「同じワークスペースのうち一つでも待機中になったらそれを他の作業している子たちにも伝える」）
    public static func idleNotice(of kind: AgentKind) -> String {
        idleNotice(named: kind == .claude ? "Claude" : "Codex")
    }

    public static func idleNotice(named name: String) -> String {
        "[状況] 相方の \(name) が待機中になりました（作業を終えて空いています）。返事は要りません。"
    }

    /// 本物の Codex に足す指定。子のメモリを空けるため、組の作業に使わない部品を起動させない（設定ファイルは変えない）
    /// - `mcp_servers.node_repl.enabled=false`: 設定の MCP サーバー node_repl（ChatGPT のアプリが入れるもの）を起動しない
    /// - `--disable plugins`: プラグインを全部切る（computer-history の SkyComputerUseClient と、unified-computer-use の
    ///   `node_repl --require-browser-access` が起動しなくなる。ほかのプラグインのスキル・道具も使えなくなる）
    /// どちらも Codex CLI 0.174.0 で、thread/start のあとに子が起動しないことを確かめた（2026-12-09）。
    /// プラグインを1つずつ切る指定（`plugins."<名前>".enabled=false`）と `--disable computer_use`・`--disable browser_use` は効かなかった
    /// node_repl を切る指定は、使う設定フォルダ（CODEX_HOME。アカウント）の config.toml に node_repl があるときだけ足す。
    /// 無い設定フォルダに足すと、中身の足りない MCP の設定になり、Codex が起動を断る（`Error: invalid transport in mcp_servers.node_repl`。
    /// ユーザーさんの Mac で、新しく作ったアカウントのフォルダで確かめた。2026-12-10）
    public static func liveCodexArgs(environment: [String: String]) -> [String] {
        (codexConfigMentionsNodeRepl(environment: environment) ? ["-c", "mcp_servers.node_repl.enabled=false"] : [])
            + ["--disable", "plugins", "-c", "features.default_mode_request_user_input=true"]
    }

    /// 子が使う CODEX_HOME（渡す環境変数 → アプリの環境変数 → ~/.codex の順）の config.toml に node_repl の文字があるか。読めなければ false
    static func codexConfigMentionsNodeRepl(environment: [String: String],
                                            parent: [String: String] = ProcessInfo.processInfo.environment,
                                            home: String = NSHomeDirectory()) -> Bool {
        let codexHome = [environment["CODEX_HOME"], parent["CODEX_HOME"]].compactMap { $0 }.first { !$0.isEmpty }
            ?? (home as NSString).appendingPathComponent(".codex")
        let config = (codexHome as NSString).appendingPathComponent("config.toml")
        guard let text = try? String(contentsOfFile: config, encoding: .utf8) else { return false }
        return text.contains("node_repl")
    }

    public static let pairIdEnvironment = "AGENT_DASHBOARD_PAIR_ID"
    public static let dirEnvironment = "AGENT_DASHBOARD_DIR"
    public static let agentEnvironment = "AGENT_DASHBOARD_AGENT"
    public static let partnerKindEnvironment = "AGENT_DASHBOARD_PARTNER_KIND"
    public static let teamEnvironment = "AGENT_DASHBOARD_TEAM"
    public static let roleInstructionsEnvironment = "AGENT_DASHBOARD_ROLE_INSTRUCTIONS"
    public static let rolePluginEnvironment = "AGENT_DASHBOARD_ROLE_PLUGIN"
    public static let modelEnvironment = "AGENT_DASHBOARD_MODEL"
    public static let effortEnvironment = "AGENT_DASHBOARD_EFFORT"
    /// アプリが作った worktree に Git LFS のファイルがあれば 1（#84）
    public static let worktreeLFSEnvironment = "AGENT_DASHBOARD_WORKTREE_LFS"
    public static var defaultWorkRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("agent-dashboard")
    }
    private let store: PairStore
    private let workRoot: URL
    private let factory: Factory
    /// 役の型のフォルダ（RolePresets.load で読む）
    private let presetsFolder: URL
    /// アカウントの登録（AgentAccounts。ワークスペースごとの会社用・個人用）
    private let accounts: AccountStore
    private var pairs: [String: Runtime] = [:]
    private var order: [String] = []
    /// 保存した一覧を読めなかった（このあいだは保存しない。ファイルはそのまま）
    private var loadError: String?
    /// 会話の ID などを保存できなかった
    private var saveWarning: String?
    /// 外した組の worktree に変更があって、消さずに残した（#67）
    private var worktreeWarning: String?
    /// failed/ に移せなかった文（毎回警告し直さないため。アプリを閉じるまで覚える）
    private var relayIgnored: Set<String> = []
    /// 送っている途中の文（outbox/sending/ の中の場所）。開き直したときの片づけで動かさないため
    private var relayInFlight: Set<String> = []
    /// 共有の作業表（#65）。nil なら作業表の頼みを拾わない
    private let board: WorkBoard?
    /// 組ごとに、最後に写した作業表（同じなら書かない）
    private var boardMirrored: [String: Data] = [:]
    /// 工数の記録（EffortLog）。nil なら記録しない（試しで本物の記録に書かないよう、決まりは nil。アプリが渡す）
    private let effortLog: EffortLog?
    /// 組ごとの、まだ記録に書いていない作業中の時間（始まり・最後に作業中と見えた時刻・組の名前・AI のタグ）
    private struct EffortSpan {
        var start: Date
        var last: Date
        var name: String
        /// この時間を始めたときの AI のタグ（tag.json）。変わったら区切る
        var aiTag: EffortLog.CurrentTag?
    }
    private var effortSpans: [String: EffortSpan] = [:]
    /// 書けなかった時間（次の見回りで書き直す。多すぎるときは古いものから捨てる）
    private var effortUnwritten: [(id: String, span: EffortSpan, to: Date)] = []
    static let effortUnwrittenLimit = 500
    /// 工数の記録を書けなかった（本文は入れない）
    private var effortWarning: String?
    /// 見回りのあいだがこれより空いたら（Mac が眠っていたなど）、そのあいだは数えない
    static let effortSampleGap: TimeInterval = 15
    /// 作業中が続いているときに、記録に書く間隔（アプリが落ちても、失うのはこの長さまで）
    static let effortFlushInterval: TimeInterval = 60
    /// 取り次ぎの見回りの間隔
    static let relayInterval: Duration = .milliseconds(700)
    /// 取り次ぐ文の大きさの上限
    static let relayMaxBytes = 64 * 1024

    public init(store: PairStore = PairStore(), factory: Factory = .live, workRoot: URL = DirectSource.defaultWorkRoot,
                board: WorkBoard? = WorkBoard(), presetsFolder: URL = RolePresets.defaultFolder,
                accounts: AccountStore = AccountStore(), effortLog: EffortLog? = nil) {
        self.store = store
        self.effortLog = effortLog
        self.accounts = accounts
        self.factory = factory
        self.workRoot = workRoot
        self.presetsFolder = presetsFolder
        self.board = board
        do {
            for stored in try store.load() {
                pairs[stored.id] = Runtime(stored: stored)
                order.append(stored.id)
            }
        } catch {
            loadError = "保存したワークスペースの一覧（direct-pairs.json）を読めませんでした。ファイルはそのままにして、保存を止めています"
        }
        // 取り次ぎの見回り。強い参照は見回り1回のあいだだけ持つ（DirectSource が消えたら止まる）
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: DirectSource.relayInterval)
                guard let source = self else { return }
                await source.relaySweep()
                await source.deliverySweep()
                await source.watchRequestSweep()
                await source.deviceRequestSweep()
                await source.boardSweep()
                let watching = await source.factory.openPullWatchPairs?() ?? []
                await source.idleSweep(watching: watching)
            }
        }
        // 工数の見回りは別に回す（取り次ぎの受け付け待ちで、ほかのワークスペースの時間が抜けないように）
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: DirectSource.relayInterval)
                guard let source = self else { return }
                await source.effortSweep()
            }
        }
    }

    // MARK: - 様子

    public func snapshot() async throws -> [PairState] {
        order.compactMap { id in pairs[id].map { state(id, $0) } }
    }

    private func state(_ id: String, _ runtime: Runtime) -> PairState {
        let pairId = PairOrigin.direct.prefix + id
        let taskDict = (try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("task.json")) }
        let tasks = TaskProgress.tasks(taskDict)
        let planDict = (try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("plan.json")) }
        // 役 a・b の順（#26）。作業の一言は役の名前で読み、その種類が1人だけなら種類の名前（前の形）でも読む
        let members = MemberRole.allCases.compactMap { role -> MemberState? in
            guard let m = runtime.members[role] else { return nil }
            let unique = runtime.members.values.filter { $0.kind == m.kind }.count == 1
            let target = TargetKey(pairId: pairId, agent: m.kind, generation: m.generation, conversation: m.conversation,
                                   role: role.rawValue)
            let pending = m.pending.map { request in
                var item = Self.pending(request, target: target, date: m.pendingDates[request.id], folder: runtime.stored.folder,
                                        cwdMayHaveMoved: m.cwdMayHaveMoved, advice: m.advice[request.id])
                if m.access != nil { item.workspaceRule = nil }
                return item
            }
            // 役の名前で一言が書かれていれば、前の形（種類の名前）の進み具合は古いので読まない
            let roleTask = tasks[role.rawValue]
            let task = roleTask ?? (unique ? tasks[m.kind.rawValue] : nil)
            let roleProgress = TaskProgress.read(taskDict, name: role.rawValue)
            let progress = roleTask != nil ? roleProgress
                : roleProgress ?? (unique ? TaskProgress.read(taskDict, kind: m.kind) : nil)
            let approved = m.approvedPlanGeneration == m.generation && m.approvedPlanRevision != nil
                && m.approvedPlanRevision == Self.planRevision(planDict, role: role) ? m.approvedPlan : []
            let plan = Self.planCommands(planDict, role: role).map {
                PlanItem(command: $0, approvable: m.access == nil && PermissionTriage.planMayApprove($0, folder: runtime.stored.folder),
                         approved: approved.contains($0))
            }
            var memberState = MemberState(target: target, status: m.status, connection: m.state, contextPercent: m.contextPercent,
                                          fiveHour: m.fiveHour, sevenDay: m.sevenDay, task: task, progress: progress, pending: pending,
                                          duty: runtime.dutyNames[role], plan: plan)
            memberState.access = m.state == .connected && !runtime.closed ? m.access : nil
            memberState.defaultAccess = runtime.stored.defaultAccess
            memberState.supportsDelegation = m.canDelegate && !runtime.delegationUnavailable.contains(role)
            memberState.model = m.replacementModel ?? runtime.stored.resolvedMembers.first { $0.role == role.rawValue }?.model
            memberState.models = Self.modelChoices(kind: m.kind, codexModels: m.models)
            return memberState
        }
        let roadmap = Roadmap.parse((try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("roadmap.json")) })
        let projectPreset = (try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("project.json")) }?["preset"] as? String
        var state = PairState(id: pairId, name: runtime.stored.name, origin: .direct, folder: runtime.stored.folder,
                         baseCommit: runtime.stored.baseCommit, preset: runtime.stored.preset,
                         monitorRole: runtime.stored.resolvedMembers.first { $0.duty == "monitor" }?.role,
                         useEditor: runtime.stored.useEditor == true,
                         recentFiles: runtime.recentFiles, members: members, capabilities: .manage,
                         workspaceRules: runtime.workspaceRules.sorted(), roadmap: roadmap)
        state.projectPreset = projectPreset
        return state
    }

    /// つなぎの要求を PendingRequest に移しかえる。質問の ID は並び順の番号
    static func pending(_ request: ConnectionRequest, target: TargetKey, date: Date?, folder: String,
                        cwdMayHaveMoved: Bool = false, advice: PermissionAdvice? = nil) -> PendingRequest {
        let kind: PendingRequest.Kind
        var triage: PermissionTriage.Verdict?
        switch request.kind {
        case .question(let questions):
            kind = .question(questions.enumerated().map { index, q in
                PendingRequest.QuestionItem(id: String(index), header: q.header, text: q.text, options: q.options,
                                            multiSelect: q.multiSelect, allowsOther: q.allowsOther, isSecret: false)
            })
        case .permission(let tool, let command, let cwd, let detail):
            kind = .permission(tool: tool, command: command, cwd: cwd, detail: detail, allowable: request.allowable)
            triage = PermissionTriage.classify(tool: tool, command: command, cwd: cwd, allowable: request.allowable, folder: folder,
                                               cwdMayHaveMoved: cwdMayHaveMoved)
        case .unsupported(let name):
            kind = .unsupported(name)
        }
        var result = PendingRequest(key: RequestKey(target: target, requestId: request.id), kind: kind, date: date)
        result.triage = triage
        result.advice = triage == nil ? nil : advice
        if case .permission(let tool, let command, let cwd, _) = request.kind {
            result.workspaceRule = PermissionTriage.workspaceRuleKey(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                                     folder: folder, cwdMayHaveMoved: cwdMayHaveMoved)
        }
        return result
    }

    /// 組の作業用の場所。ID が UUID の形で、場所が作業用の親の直下にあるときだけ返す（189番 必須2）
    func workDir(_ id: String) throws -> URL {
        guard PairStore.isValidId(id) else { throw PairHubError.failed("ワークスペースの ID が正しくありません") }
        let dir = workRoot.appendingPathComponent("direct-" + id)
        guard dir.deletingLastPathComponent().standardizedFileURL.path == workRoot.standardizedFileURL.path else {
            throw PairHubError.failed("ワークスペースの ID が正しくありません")
        }
        return dir
    }

    /// 作業用の場所（outbox/ つき、0700）を用意する。作れない・フォルダでないときは投げる
    private func prepareWorkDir(_ id: String) throws -> URL {
        let dir = try workDir(id)
        let outbox = dir.appendingPathComponent("outbox")
        var isDir: ObjCBool = false
        do {
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw PairHubError.failed("作業用の場所を作れませんでした")
        }
        guard FileManager.default.fileExists(atPath: outbox.path, isDirectory: &isDir), isDir.boolValue else {
            throw PairHubError.failed("作業用の場所を作れませんでした")
        }
        return dir
    }

    /// 担当の決まりを、作業用の場所の roles/ に作り直す。役の型が無い・担当の役が型に無いか担えないときは、その分を渡さずに開き、知らせを出す
    private func prepareRoles(_ id: String, dir: URL, stored: StoredPair, team: [(role: MemberRole, kind: AgentKind)]) throws -> [MemberRole: RoleLaunch.Files] {
        let saved = stored.resolvedMembers
        let members: [RoleLaunch.Member] = team.map { member in
            (role: member.role, kind: member.kind, duty: saved.first { $0.role == member.role.rawValue }?.duty)
        }
        var preset: RolePreset?
        if let presetId = stored.preset {
            preset = RolePresets.load(folder: presetsFolder).presets.first { $0.id == presetId }
            if preset == nil {
                pairs[id]?.relayWarning = "ワークスペース「\(stored.name)」: 役の型が見つからないので、担当の決まりを渡さずに開きました"
            } else if let preset, members.contains(where: { $0.duty != nil && RoleLaunch.definition(of: $0, in: preset) == nil }) {
                pairs[id]?.relayWarning = "ワークスペース「\(stored.name)」: 型に無いか、その種類では担えない担当があるので、その人は担当なしで開きました"
            }
        }
        if UserDefaults.standard.bool(forKey: RolePresets.publicSkillsKey),
           let original = preset, RolePresets.builtIn.contains(original),
           let enhanced = RolePresets.bundledSkillPresets?.first(where: { $0.id == original.id }) {
            preset = enhanced
        }
        // 画面の名前に添える担当の名前（担当なし・型に無い・その種類が担えない担当は出さない）
        pairs[id]?.dutyNames = preset.map { preset in
            Dictionary(uniqueKeysWithValues: members.compactMap { member in
                RoleLaunch.definition(of: member, in: preset).map { (member.role, $0.name) }
            })
        } ?? [:]
        do { return try RoleLaunch.prepare(in: dir.appendingPathComponent("roles"), preset: preset, team: members) }
        catch { throw PairHubError.failed("担当の決まりを用意できませんでした") }
    }

    public func warning() async -> String? {
        loadError ?? saveWarning ?? worktreeWarning ?? order.lazy.compactMap { self.pairs[$0]?.relayWarning }.first ?? effortWarning
    }

    public func history(pairId: String) async -> [PairMessage] {
        guard let id = Self.rawId(pairId) else { return [] }
        return pairs[id]?.messages ?? []
    }

    // MARK: - 組を作る・開く・閉じる・外す

    /// Claude＋Codex の組を作る
    public func createPair(name: String, folder: URL) async throws -> String {
        try await createPair(name: name, folder: folder, a: .claude, b: .codex)
    }

    /// 組み合わせを決めて作る（#26）。a・b は claude か codex（Claude＋Codex・Claude＋Claude・Codex＋Codex など）。
    /// worktree が true なら、選んだリポジトリの隣に worktree を作り、そこで組を動かす（#67）
    public func createPair(name: String, folder: URL, a: AgentKind, b: AgentKind, worktree: Bool = false) async throws -> String {
        try await createPair(name: name, folder: folder, members: [a, b], worktree: worktree)
    }

    /// 人数と種類を決めて作る。members は役 a・b・c… の順の種類（2〜5 人。RolePresets.maxMembers）。
    /// preset は役の型の名前。あれば duties に members と同じ順で担当の役の名前を入れる（nil は担当なし）。preset が nil なら duties は空
    /// accounts は種類ごとのアカウント（AgentAccount の id）。無い種類はいつもの。人にいない種類のアカウントは使わない（保存しない）
    public func createPair(name: String, folder: URL, members kinds: [AgentKind], preset: String? = nil, duties: [String?] = [],
                           accounts chosenAccounts: [AgentKind: String] = [:], worktree: Bool = false, useEditor: Bool = false,
                           defaultAccess: WorkspaceAccess? = nil) async throws -> String {
        guard (2...RolePresets.maxMembers).contains(kinds.count) else {
            throw PairHubError.failed("人数は 2〜\(RolePresets.maxMembers) 人にしてください")
        }
        guard kinds.allSatisfy({ $0 == .claude || $0 == .codex }) else {
            throw PairHubError.failed("組み合わせは Claude か Codex から選んでください")
        }
        if defaultAccess == .delegated {
            let supports = factory.supportsDelegation
            let available = await Task.detached { Set(kinds).allSatisfy(supports) }.value
            guard available else { throw PairHubError.failed("全員が「代わりに承認」に対応している必要があります。") }
        }
        var definitions: [String: RoleDefinition] = [:]
        if let preset {
            guard let found = RolePresets.load(folder: presetsFolder).presets.first(where: { $0.id == preset }) else {
                throw PairHubError.failed("役の型が見つかりません")
            }
            definitions = Dictionary(uniqueKeysWithValues: found.roles.map { ($0.id, $0) })
            guard duties.count == kinds.count else { throw PairHubError.failed("担当の数が人数と合いません") }
            for (kind, duty) in zip(kinds, duties) {
                guard let duty else { continue }
                guard let role = definitions[duty], role.allows(kind) else {
                    throw PairHubError.failed("担当の役が型に無いか、その種類では担えません")
                }
            }
        } else if !duties.isEmpty {
            throw PairHubError.failed("役の型を選ばずに担当は決められません")
        }
        // アカウントは、登録にあって種類が合い、フォルダがある（ログインの命令を動かした）ものだけ。人にいない種類のアカウントは使わない
        let usedAccounts = chosenAccounts.filter { kinds.contains($0.key) }
        _ = try accountEnvironment(claude: usedAccounts[.claude], codex: usedAccounts[.codex])
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw PairHubError.failed("フォルダが見つかりません")
        }
        var made: (folder: URL, repository: URL, branch: String)?
        var lfs = false
        if worktree {
            // git を待つので、actor の外で動かす。LFS のファイルがあるかも、作ったあとに見る（#84）
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let created = try Worktree.create(in: folder, name: name)
                    return (created: created, lfs: Worktree.usesLFS(created.folder))
                }.value
                made = result.created
                lfs = result.lfs
            }
            catch { throw PairHubError.failed((error as? Worktree.Failure)?.description ?? Worktree.Failure.createFailed.description) }
        }
        // 途中で失敗したら、作ったばかりの worktree を片づける（変更は無いはず。あれば残す）
        func discardWorktree() {
            if let made { Worktree.removeIfClean(made.folder, repository: made.repository) }
        }
        // 変更の一覧の「作ってから全部」の比べる元（git を待つので actor の外で読む。読めなければ nil）
        let workFolder = made?.folder ?? folder
        let baseCommit = await Task.detached(priority: .userInitiated) { WorkspaceChanges.baseCommit(of: workFolder) }.value
        let id = UUID().uuidString
        var stored = StoredPair(id: id, name: name, folder: workFolder.path)
        stored.baseCommit = baseCommit
        stored.useEditor = useEditor ? true : nil
        stored.defaultAccess = defaultAccess
        stored.members = zip(MemberRole.allCases, kinds).enumerated().map { index, item in
            let duty = preset == nil ? nil : duties[index]
            let definition = duty.flatMap { definitions[$0] }
            var member = StoredMember(role: item.0.rawValue, kind: item.1.rawValue, duty: duty,
                                      model: definition?.initialModel(for: item.1))
            member.effort = definition?.effort
            return member
        }
        stored.preset = preset
        stored.claudeAccount = usedAccounts[.claude]
        stored.codexAccount = usedAccounts[.codex]
        stored.worktreeRepository = made?.repository.path
        stored.worktreeLFS = lfs ? true : nil
        // 作業用の場所を用意できてから登録する（194番 必須1。失敗しても組を残さない）
        let dir: URL
        do { dir = try prepareWorkDir(id) } catch { discardWorktree(); throw error }
        // 担当の決まりも、登録する前に用意できるかを確かめる（開くときに作り直す）。できなければ組を残さない
        do {
            _ = try prepareRoles(id, dir: dir, stored: stored, team: zip(MemberRole.allCases, kinds).map { (role: $0, kind: $1) })
        } catch {
            try? FileManager.default.removeItem(at: dir)
            discardWorktree()
            throw error
        }
        // 保存できてから一覧に入れる（182番 必須1）
        do { try persist(storedList() + [stored]) } catch {
            try? FileManager.default.removeItem(at: dir)
            discardWorktree()
            throw error
        }
        pairs[id] = Runtime(stored: stored)
        order.append(id)
        if lfs {
            worktreeWarning = "ワークスペース「\(name)」の worktree では、Git LFS のファイルが中身の代わりにポインタで入っています。中身が要るときは、エージェントが git lfs pull で取ります"
        }
        try startPair(PairOrigin.direct.prefix + id, resumeBoard: false)
        return PairOrigin.direct.prefix + id
    }

    /// つなぎ直す（開いていれば止めてから）。保存した会話の ID があれば再開する
    public func openPair(_ pairId: String) async throws {
        try startPair(pairId, resumeBoard: true)
    }

    private func startPair(_ pairId: String, resumeBoard: Bool) throws {
        guard let id = Self.rawId(pairId), let runtime = pairs[id] else { throw PairHubError.notFound }
        let folder = URL(fileURLWithPath: runtime.stored.folder)
        // アカウントのフォルダも、今のつなぎを止める前に確かめる。無ければ起動しない（いつものアカウントで動かしてしまわないため）
        let accountEnv = try accountEnvironment(runtime.stored)
        // 作業用の場所は、今のつなぎを止める前に用意する。作れなければ起動しない（189番 必須3）
        let dir = try prepareWorkDir(id)
        // 許可の AI 判定も、ワークスペースの Claude のアカウントで動かす（ユーザーさんが 2026-12-10 に決めた）
        pairs[id]?.judgeAccountFolder = accountEnv[.claude]?[AgentAccounts.environmentKey(.claude) ?? ""]
        pairs[id]?.closed = false
        pairs[id]?.lastBusy = .now
        pairs[id]?.relayWarning = nil
        // 開くたびに1回だけ。前の開きの待ちは捨てる（#16）
        pairs[id]?.pingRequested = factory.pingOnOpen
        pairs[id]?.pingToken = nil
        relayRecoverSending(id)
        boardRecoverSending(id)
        boardMirrored[id] = nil
        let team: [(role: MemberRole, kind: AgentKind)] = MemberRole.allCases.compactMap { role in
            runtime.members[role].map { (role: role, kind: $0.kind) }
        }
        // 担当の決まりも、今のつなぎを止める前に用意する。作れなければ起動しない
        let roleFiles = try prepareRoles(id, dir: dir, stored: runtime.stored, team: team)
        for role in MemberRole.allCases where runtime.members[role] != nil {
            startMember(id: id, role: role, folder: folder, dir: dir, team: team, roleFiles: roleFiles, accounts: accountEnv)
            pairs[id]?.members[role]?.needsBoardResume = resumeBoard && board != nil
        }
    }

    /// 種類ごとに、子に足す環境変数（CLAUDE_CONFIG_DIR・CODEX_HOME）。いつものアカウントの種類は入れない。
    /// 選んだアカウントが登録から消えた・フォルダが無いときは投げる（黙っていつものアカウントで動かさない）
    private func accountEnvironment(_ stored: StoredPair) throws -> [AgentKind: [String: String]] {
        try accountEnvironment(claude: stored.claudeAccount, codex: stored.codexAccount)
    }

    private func accountEnvironment(claude: String?, codex: String?) throws -> [AgentKind: [String: String]] {
        let chosen = [(AgentKind.claude, claude), (.codex, codex)].compactMap { kind, id in id.map { (kind, $0) } }
        guard !chosen.isEmpty else { return [:] }
        let registered: [AgentAccount]
        do { registered = try accounts.load() } catch { throw PairHubError.failed("アカウントの一覧（accounts.json）を読めませんでした") }
        var result: [AgentKind: [String: String]] = [:]
        for (kind, accountId) in chosen {
            let label = kind == .claude ? "Claude" : "Codex"
            guard let account = registered.first(where: { $0.id == accountId && $0.agentKind == kind }),
                  let key = AgentAccounts.environmentKey(kind) else {
                throw PairHubError.failed("\(label) のアカウントが見つかりません")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: account.folder, isDirectory: &isDir), isDir.boolValue else {
                throw PairHubError.failed("\(label) のアカウント「\(account.name)」のフォルダがありません。アカウントの画面のログインの命令を先に動かしてください")
            }
            result[kind] = [key: account.folder]
        }
        return result
    }

    /// 1人を起動する（開いていれば止めてから）。保存した会話の ID があれば再開し、選んだモデルがあれば渡す（#135）
    private func startMember(id: String, role: MemberRole, folder: URL, dir: URL, team: [(role: MemberRole, kind: AgentKind)],
                             roleFiles: [MemberRole: RoleLaunch.Files], accounts accountEnv: [AgentKind: [String: String]],
                             access override: MemberAccess? = nil) {
        guard let runtime = pairs[id], let old = runtime.members[role] else { return }
        let access = override ?? runtime.defaultMode(for: role)
        let saved = runtime.stored.resolvedMembers.first { $0.role == role.rawValue }
        let kind = old.kind
        let previous = old.connection
        previous?.stop()
        let stopping = (old.stopping + (previous.map { [$0] } ?? [])).filter { !$0.isStopped }
        // 2人の組では相方の種類（前の形）も渡す。組の全員は AGENT_DASHBOARD_TEAM で渡す
        var environment = [Self.pairIdEnvironment: "direct-" + id, Self.dirEnvironment: dir.path,
                           Self.agentEnvironment: role.rawValue, Self.teamEnvironment: Self.teamValue(team)]
        if team.count == 2, let partner = team.first(where: { $0.role != role }) {
            environment[Self.partnerKindEnvironment] = partner.kind.rawValue
        }
        if let files = roleFiles[role] {
            environment[Self.roleInstructionsEnvironment] = files.instructions.path
            if let plugin = files.plugin { environment[Self.rolePluginEnvironment] = plugin.path }
        }
        if runtime.stored.worktreeLFS == true { environment[Self.worktreeLFSEnvironment] = "1" }
        if let model = saved?.model { environment[Self.modelEnvironment] = model }
        // アカウント（CLAUDE_CONFIG_DIR・CODEX_HOME）。いつものなら足さない
        environment.merge(accountEnv[kind] ?? [:]) { _, new in new }
        if let effort = saved?.effort { environment[Self.effortEnvironment] = effort }
        let connection = kind == .claude ? factory.claude(environment) : factory.codex(environment)
        var member = Member(kind: kind)
        member.access = access
        member.stopping = stopping
        member.connection = connection
        member.generation = connection.generation
        member.conversation = saved?.conversation
        // 選べるモデルは、新しいつなぎから届くまで前の一覧を出しておく
        member.models = old.models
        member.state = .connecting
        member.status = .idle
        pairs[id]?.members[role] = member
        let generation = connection.generation
        Task { [weak self] in
            for await event in connection.events {
                await self?.apply(id: id, role: role, generation: generation, event: event)
            }
        }
        let resume = member.conversation
        let supportsDelegation = factory.supportsDelegation
        // 起動は時間がかかる（Codex は会話の用意を待つ）ので、画面の外の処理で行う。
        // 前のつなぎの子が終わるのを待ってから起動する（会話を握ったままだと、続きから開けない。251番）
        Task.detached { [weak self] in
            do {
                if !stopping.allSatisfy({ $0.waitUntilStopped() }) {
                    await self?.markFailed(id: id, role: role, generation: generation, reason: "前のつなぎが終わりません")
                    connection.stop()
                    return
                }
                var mode = access
                if mode == .delegated && !supportsDelegation(kind) {
                    guard await self?.useManualApproval(id: id, role: role, generation: generation) == true else {
                        connection.stop()
                        return
                    }
                    mode = .ask
                }
                if let access = mode {
                    guard let configured = connection as? MemberAccessConnection else { throw PairHubError.notSupported }
                    try configured.start(folder: folder, resume: resume, access: access)
                } else {
                    try connection.start(folder: folder, resume: resume)
                }
                // Codex は再開時に ID が変わり得るので、started で宛先を反映してから送れるようにする。
                if !(connection is CodexConnection) {
                    await self?.markConnected(id: id, role: role, generation: generation)
                }
                if supportsDelegation(kind) {
                    await self?.markDelegationAvailable(id: id, role: role, generation: generation)
                }
            } catch {
                let text = String(describing: error)
                await self?.markFailed(id: id, role: role, generation: generation, reason: text)
            }
        }
    }

    /// つなぎを止める。一覧と保存は残す
    public func closePair(_ pairId: String) async throws {
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        stopPair(id)
    }

    private func stopPair(_ id: String) {
        pairs[id]?.closed = true
        // 閉じた組が選択していた仮想端末は空きに戻す（device.sh で取った端末は止める）
        _ = releaseDevice(id)
        pairs[id]?.pingRequested = false
        pairs[id]?.pingToken = nil
        for role in MemberRole.allCases {
            pairs[id]?.members[role]?.connection?.stop()
        }
    }

    /// 見回り1回。開いている組で、全員が待機中で、起動中でも取り次ぎ中・つながりの確かめ中でもない時間が
    /// idleClose を超えたら閉じる（子のメモリを空けるため）。閉じたことは全員の画面の末尾に出す。続けるときは開き直す（会話は再開される）。
    /// 見て閉じるまで await を挟まない（あいだに送られた文を、閉じたつなぎに残さないため）
    func idleSweep(watching: Set<String>) {
        guard let limit = factory.idleClose else { return }
        let now = ContinuousClock.now
        for id in order {
            guard let runtime = pairs[id], !runtime.closed else { continue }
            let dir = (try? workDir(id))?.path
            let busy = watching.contains(PairOrigin.direct.prefix + id) || runtime.pingRequested || runtime.pingToken != nil
                || (dir.map { prefix in relayInFlight.contains { $0.hasPrefix(prefix + "/") } } ?? false)
                || runtime.members.values.contains { member in
                    member.state == .connecting || member.status != .idle || !member.pending.isEmpty
                }
            if busy {
                pairs[id]?.lastBusy = now
                continue
            }
            guard now - runtime.lastBusy >= limit else { continue }
            // 取り次ぎの見回り後に届いたものや、まだ送れていない依頼を残して閉じない。
            if let dir, ["outbox", "board", "deliveries", "watch-requests", "device-requests"].contains(where: { name in
                let folder = URL(fileURLWithPath: dir).appendingPathComponent(name)
                guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
                    return FileManager.default.fileExists(atPath: folder.path)
                }
                return files.contains { $0.pathExtension == "json" && !relayIgnored.contains($0.path) && !deliveryIgnored.contains($0.path) }
            }) {
                pairs[id]?.lastBusy = now
                continue
            }
            let minutes = Int(limit.components.seconds / 60)
            let line = "使っていない時間が\(minutes > 0 ? "\(minutes) 分" : "\(limit.components.seconds) 秒")続いたので、メモリを空けるために止めました。続けるときは「つなぎ直す」を押してください"
            for role in MemberRole.allCases where runtime.members[role]?.connection != nil {
                addScreen(id, role, mark: "⏸", line)
            }
            stopPair(id)
        }
    }

    /// 見回り1回（工数）。開いている組で、だれかが作業中なら、その時間を数える。作業中でなくなった・見回りが空いた・
    /// AI のタグが変わった・effortFlushInterval たったら、記録（EffortLog）に書く。タグは AI が tag.sh で書いた tag.json から読む
    func effortSweep(now: Date = Date()) {
        guard effortLog != nil else { return }
        // 前に書けなかった分を書き直す
        if !effortUnwritten.isEmpty {
            let retry = effortUnwritten
            effortUnwritten = []
            for item in retry { effortFlush(item.id, item.span, to: item.to) }
        }
        // 外した組の、書いていない分を書く
        for (id, span) in effortSpans where pairs[id] == nil {
            effortFlush(id, span, to: span.last)
            effortSpans[id] = nil
        }
        for id in order {
            guard let runtime = pairs[id] else { continue }
            // 子が終わった人（つなぎが無い）は、作業中のまま残っていても数えない
            let running = !runtime.closed && runtime.members.values.contains { $0.connection != nil && $0.status == .running }
            guard var span = effortSpans[id] else {
                if running { effortSpans[id] = EffortSpan(start: now, last: now, name: runtime.stored.name, aiTag: effortAITag(id)) }
                continue
            }
            if !running || now.timeIntervalSince(span.last) > Self.effortSampleGap {
                effortFlush(id, span, to: span.last)
                effortSpans[id] = running ? EffortSpan(start: now, last: now, name: runtime.stored.name, aiTag: effortAITag(id)) : nil
                continue
            }
            span.name = runtime.stored.name
            // AI がタグを変えたら、そこで区切る（前の分は前のタグ、ここからは新しいタグ）
            let aiTag = effortAITag(id)
            if aiTag != span.aiTag {
                effortFlush(id, span, to: now)
                effortSpans[id] = EffortSpan(start: now, last: now, name: runtime.stored.name, aiTag: aiTag)
                continue
            }
            span.last = now
            if now.timeIntervalSince(span.start) >= Self.effortFlushInterval {
                // 書けなかった分は effortUnwritten に残るので、ここからは新しい時間として数える
                effortFlush(id, span, to: now)
                span.start = now
            }
            effortSpans[id] = span
        }
    }

    /// AI が tag.sh で書いた今のタグ（組の作業用の場所の tag.json）。無い・形が違えば nil
    public static func aiTag(_ dict: [String: Any]?) -> EffortLog.CurrentTag? {
        guard let dict, let raw = dict["tag"] as? String, let tag = EffortLog.normalizedTag(raw),
              let at = dict["updated_at"] as? Double else { return nil }
        return EffortLog.CurrentTag(tag: tag, origin: .ai, at: Date(timeIntervalSince1970: at))
    }

    private func effortAITag(_ id: String) -> EffortLog.CurrentTag? {
        Self.aiTag((try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("tag.json")) })
    }

    /// span の始まりから to までを、span を始めたときの AI のタグで記録に書く。書けなければ effortUnwritten に残し、次の見回りで書き直す
    private func effortFlush(_ id: String, _ span: EffortSpan, to: Date) {
        guard let effortLog, to > span.start else { return }
        do {
            try effortLog.record(pair: id, pairName: span.name, aiTag: span.aiTag, from: span.start, to: to)
            if effortUnwritten.isEmpty { effortWarning = nil }
        } catch {
            effortUnwritten.append((id: id, span: span, to: to))
            if effortUnwritten.count > Self.effortUnwrittenLimit { effortUnwritten.removeFirst(effortUnwritten.count - Self.effortUnwrittenLimit) }
            effortWarning = "工数の記録（effort-log.json）を書けませんでした（書き直しを続けます）"
        }
    }

    /// つなぎを止めて、一覧と保存から外す。会話の記録は消さない（179番 必須3）
    public func removePair(_ pairId: String) async throws {
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        try persist(storedList().filter { $0.id != id })
        let stored = pairs[id]?.stored
        // worktree を消す前に、今の子と止めている途中の子が終わるのを待つ（#67。動いている子のフォルダを消さない）
        let children = MemberRole.allCases.flatMap { role -> [AgentConnection] in
            guard let member = pairs[id]?.members[role] else { return [] }
            return member.stopping + (member.connection.map { [$0] } ?? [])
        }
        try await closePair(pairId)
        pairs[id] = nil
        order.removeAll { $0 == id }
        boardMirrored[id] = nil
        if let dir = try? workDir(id) { try? FileManager.default.removeItem(at: dir) }
        // アプリが作った worktree は、まだ commit していない変更が無ければ消す。ブランチは残す（#67）
        if let stored, let repository = stored.worktreeRepository {
            let folder = URL(fileURLWithPath: stored.folder), repo = URL(fileURLWithPath: repository)
            // 子（止めている途中の子も）が終わるのを、画面の外で待つ
            let stopped = await Task.detached(priority: .utility) { children.allSatisfy { $0.waitUntilStopped() } }.value
            guard stopped else {
                worktreeWarning = "ワークスペース「\(stored.name)」の worktree は、エージェントが終わったと確かめられなかったので、残しました"
                return
            }
            // 待っているあいだに、ほかの組がこのフォルダ（かその中）で作られたかもしれないので、待ったあとに確かめる
            guard !folderInUse(folder) else {
                worktreeWarning = "ワークスペース「\(stored.name)」の worktree は、ほかのワークスペースが使っているので、残しました"
                return
            }
            let removed = await Task.detached(priority: .utility) { Worktree.removeIfClean(folder, repository: repo) }.value
            worktreeWarning = removed ? nil
                : "ワークスペース「\(stored.name)」の worktree は、commit していない変更や git が無視するファイル（.env など）があるか、消せなかったので、残しました"
        }
    }

    /// 残っている組のどれかが、このフォルダかその中で動くか（#67。ほかの組の worktree を消さない）
    private func folderInUse(_ folder: URL) -> Bool {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return pairs.values.contains { runtime in
            let path = URL(fileURLWithPath: runtime.stored.folder).resolvingSymlinksInPath().standardizedFileURL.path
            return path == root || path.hasPrefix(root + "/")
        }
    }

    public func renamePair(_ pairId: String, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PairHubError.failed("名前が空です") }
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        try persist(storedList().map { $0.id == id ? { var s = $0; s.name = trimmed; return s }($0) : $0 })
        pairs[id]?.stored.name = trimmed
    }

    /// 人のモデルを変える（#135）。保存して、開いていてつながっていれば、その人だけつなぎ直す（保存した会話の続きから）。
    /// nil は各 CLI の決まりに戻す。作業中・答え待ち・起動中は断る。閉じている・切れているときは保存だけ（次に開いたときから効く）
    public func setModel(_ target: TargetKey, model: String?) async throws {
        guard let id = Self.rawId(target.pairId), let role = targetRole(target, in: id), let runtime = pairs[id],
              let member = runtime.members[role], member.kind == target.agent, member.generation == target.generation,
              member.conversation == target.conversation else { throw PairHubError.staleTarget }
        if let model, !Self.modelChoices(kind: member.kind, codexModels: member.models).contains(model) {
            throw PairHubError.failed("選べないモデルです")
        }
        // 作業中・答え待ちは、つなぎが生きているときだけ見る（子が終わったあとは status が残るが、保存だけはできるように）
        let live = member.connection != nil
        guard member.state != .connecting, !(live && (member.status == .running || member.status == .waiting)),
              member.pending.isEmpty else {
            throw PairHubError.failed("作業中・答え待ちのあいだは、モデルを変えられません")
        }
        var stored = runtime.stored
        stored.setModel(role: role, model: model)
        try persist(storedList().map { $0.id == id ? stored : $0 })
        pairs[id]?.stored = stored
        guard !runtime.closed, member.connection != nil, member.state == .connected else { return }
        try restartMember(id: id, role: role, stored: stored, access: nil)
        addScreen(id, role, mark: "↻", "モデルを「\(model ?? "決まりのまま")」に変えて、つなぎ直しました（会話は続きから）")
    }

    /// 人の会話をやり直す。保存した会話の ID を捨て、アプリが出しているその人の会話欄・やりとりの履歴を消す。
    /// 開いていてつながっていれば、その人だけ新しい会話でつなぎ直す。閉じている・切れているときは保存だけ（次に開いたときから新しい会話）。
    /// AI 側の会話の記録（Claude の projects・Codex の sessions の中のファイル）は消さない。作業中・答え待ち・起動中は断る（setModel と同じ）
    public func resetConversation(_ target: TargetKey) async throws {
        guard let id = Self.rawId(target.pairId), let role = targetRole(target, in: id), let runtime = pairs[id],
              let member = runtime.members[role], member.kind == target.agent, member.generation == target.generation,
              member.conversation == target.conversation else { throw PairHubError.staleTarget }
        let live = member.connection != nil
        guard member.state != .connecting, !(live && (member.status == .running || member.status == .waiting)),
              member.pending.isEmpty else {
            throw PairHubError.failed("作業中・答え待ちのあいだは、会話をやり直せません")
        }
        let legacy = uniqueRole(of: member.kind, in: id) == role
        var stored = runtime.stored
        let version = stored.resolvedMembers.first { $0.role == role.rawValue }?.version
        stored.record(role: role, conversation: nil, version: version, legacy: legacy)
        // つなぎ直しの用意（作業用の場所・担当の決まり・アカウント）は、消す前に済ませる。
        // 用意できなければ、保存も会話欄も変えずに断る（消したのに前の会話が動き続ける形にしない）
        let restart = !runtime.closed && member.connection != nil && member.state == .connected
        var prepared: (dir: URL, team: [(role: MemberRole, kind: AgentKind)], roleFiles: [MemberRole: RoleLaunch.Files],
                       accounts: [AgentKind: [String: String]])?
        if restart {
            let dir = try prepareWorkDir(id)
            let team: [(role: MemberRole, kind: AgentKind)] = MemberRole.allCases.compactMap { r in
                runtime.members[r].map { (role: r, kind: $0.kind) }
            }
            prepared = (dir, team, try prepareRoles(id, dir: dir, stored: stored, team: team), try accountEnvironment(stored))
        }
        try persist(storedList().map { $0.id == id ? stored : $0 })
        pairs[id]?.stored = stored
        let key = TargetKey(pairId: target.pairId, agent: member.kind, generation: member.generation,
                            conversation: member.conversation, role: role.rawValue)
        pairs[id]?.messages.removeAll { $0.involves(key) }
        pairs[id]?.screens[role] = []
        guard let prepared else { return }
        pairs[id]?.lastBusy = .now
        startMember(id: id, role: role, folder: URL(fileURLWithPath: stored.folder), dir: prepared.dir, team: prepared.team,
                    roleFiles: prepared.roleFiles, accounts: prepared.accounts, access: nil)
        addScreen(id, role, mark: "↻", "会話の履歴を消して、新しい会話でつなぎ直しました")
    }

    public func setAccess(_ target: TargetKey, access: MemberAccess?) async throws {
        let (id, role, _) = try current(target)
        func validate() throws {
            guard let pair = pairs[id], !pair.closed, let member = pair.members[role],
                  member.generation == target.generation, member.conversation == target.conversation,
                  member.state == .connected, member.status == .idle, member.pending.isEmpty,
                  !pair.pingRequested, pair.pingToken == nil, !member.needsBoardResume else {
                throw PairHubError.changedStatus
            }
            if access == .delegated && (!member.canDelegate || pair.delegationUnavailable.contains(role)) {
                throw PairHubError.notSupported
            }
        }
        try validate()
        guard let pair = pairs[id], pair.members[role]?.access != (access ?? pair.defaultMode(for: role)) else { return }
        if access == .full {
            guard await factory.authenticateFullAccess(target) else { throw PairHubError.failed("本人確認が完了しなかったため変更しませんでした") }
            try validate()
        }
        guard let stored = pairs[id]?.stored else { throw PairHubError.notFound }
        try restartMember(id: id, role: role, stored: stored, access: access)
    }

    private func restartMember(id: String, role: MemberRole, stored: StoredPair, access: MemberAccess?) throws {
        guard let runtime = pairs[id] else { throw PairHubError.notFound }
        // 作業用の場所と担当の決まりは、今のつなぎを止める前に用意する（openPair と同じ。作れなければ起動しない）
        let dir = try prepareWorkDir(id)
        let team: [(role: MemberRole, kind: AgentKind)] = MemberRole.allCases.compactMap { r in
            runtime.members[r].map { (role: r, kind: $0.kind) }
        }
        let roleFiles = try prepareRoles(id, dir: dir, stored: stored, team: team)
        let accountEnv = try accountEnvironment(stored)
        pairs[id]?.lastBusy = .now
        startMember(id: id, role: role, folder: URL(fileURLWithPath: stored.folder), dir: dir, team: team, roleFiles: roleFiles,
                    accounts: accountEnv, access: access)
    }

    /// plan.json（plan.sh が書く）の、その役の予定の命令。文字の並びでないものは読まない。同じ命令は1回だけ
    public static func planCommands(_ dict: [String: Any]?, role: MemberRole) -> [String] {
        guard let list = dict?[role.rawValue] as? [Any] else { return [] }
        var seen = Set<String>()
        return list.compactMap { $0 as? String }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// その役の予定の印（plan.sh が書くたびに変わる）。無ければ nil（承認しない）
    public static func planRevision(_ dict: [String: Any]?, role: MemberRole) -> String? {
        (dict?[role.rawValue + "_revision"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 今の予定の命令と印
    private func currentPlan(id: String, role: MemberRole) -> (commands: [String], revision: String?) {
        let dict = (try? workDir(id)).flatMap { Collector.readJSON($0.appendingPathComponent("plan.json")) }
        return (Self.planCommands(dict, role: role), Self.planRevision(dict, role: role))
    }

    public func approvePlan(_ target: TargetKey, commands: [String], seen: [String]) async throws {
        let (id, role, _) = try current(target)
        guard let folder = pairs[id]?.stored.folder, var member = pairs[id]?.members[role] else { throw PairHubError.notFound }
        guard member.access == nil else { throw PairHubError.notSupported }
        let plan = currentPlan(id: id, role: role)
        // 画面を開いたあとに予定が書き直された・承認できない形が混じっているときは断る（持ち主が見たものだけを承認する）
        guard plan.commands == seen, let revision = plan.revision,
              commands.allSatisfy({ plan.commands.contains($0) && PermissionTriage.planMayApprove($0, folder: folder) }) else {
            throw PairHubError.changedQuestion
        }
        member.approvedPlan = Set(commands)
        member.approvedPlanGeneration = member.generation
        member.approvedPlanRevision = revision
        pairs[id]?.members[role] = member
        // 承認したときに待っているものも、当てはまれば許可する
        for request in member.pending { planAllow(id: id, role: role, request: request, folder: folder) }
    }

    public func allowInWorkspace(_ key: RequestKey) async throws {
        let (id, role, _) = try current(key.target)
        guard let folder = pairs[id]?.stored.folder, let member = pairs[id]?.members[role],
              let request = member.pending.first(where: { $0.id == key.requestId }) else { throw PairHubError.staleRequest }
        guard member.access == nil, case .permission(let tool, let command, let cwd, _) = request.kind,
              let rule = PermissionTriage.workspaceRuleKey(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                           folder: folder, cwdMayHaveMoved: member.cwdMayHaveMoved) else {
            throw PairHubError.changedQuestion
        }
        // まず持ち主の許可として送る（届いたか分からない失敗でも、覚えるのは送れたときだけ）
        try await decide(key, allow: true)
        // 送るのを待つあいだに、閉じた・開き直した・外したことがある。前のつなぎへの許可で、今のつなぎの確認を許可しない（AGENTS.md 1・2）
        guard let runtime = pairs[id], !runtime.closed, runtime.members[role]?.generation == key.target.generation else { return }
        pairs[id]?.workspaceRules.insert(rule)
        // 覚えたときに待っているほかのものも、同じ種類なら許可する
        for (other, m) in pairs[id]?.members ?? [:] {
            for pending in m.pending where pending.id != key.requestId || other != role {
                ruleAllow(id: id, role: other, request: pending, folder: folder)
            }
        }
    }

    public func removeWorkspaceRule(_ pairId: String, rule: String) async throws {
        guard let id = Self.rawId(pairId), pairs[id] != nil else { throw PairHubError.notFound }
        pairs[id]?.workspaceRules.remove(rule)
    }

    /// 覚えた種類（「このワークスペースでは許可」）に当たる確認なら、アプリが「今回だけ許可」を1回だけ送る（#130。送り直さない）。
    /// 来た場所でも事前承認の範囲に入るものだけ。送ったら true
    @discardableResult
    private func ruleAllow(id: String, role: MemberRole, request: ConnectionRequest, folder: String) -> Bool {
        guard let rules = pairs[id]?.workspaceRules, !rules.isEmpty, var member = pairs[id]?.members[role], member.access == nil,
              member.state == .connected, let connection = member.connection,
              case .permission(let tool, let command, let cwd, _) = request.kind,
              let rule = PermissionTriage.workspaceRuleKey(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                           folder: folder, cwdMayHaveMoved: member.cwdMayHaveMoved),
              rules.contains(rule) else { return false }
        let requestId = request.id, generation = member.generation
        member.judging.remove(requestId)
        if tool == "Bash", !PermissionTriage.keepsDirectory(command ?? "", folder: folder) { member.cwdMayHaveMoved = true }
        pairs[id]?.members[role] = member
        let label = tool == "Bash" || tool == "command" ? "命令" : "ファイルの書き換え"
        Task.detached(priority: .userInitiated) { [weak self] in
            let ok = (try? connection.decide(requestId: requestId, generation: generation, allow: true)) != nil
            await self?.autoAllowed(id: id, role: role, generation: generation, ok: ok, reason: "このワークスペースでは許可", label: label)
        }
        return true
    }

    /// 承認した予定の命令と字まで同じ命令の確認なら、アプリが「今回だけ許可」を1回だけ送る（#132。送り直さない）。
    /// 今の予定にも残っていて、来た場所でも事前承認の範囲に入るものだけ。送ったら true
    @discardableResult
    private func planAllow(id: String, role: MemberRole, request: ConnectionRequest, folder: String) -> Bool {
        guard var member = pairs[id]?.members[role], member.state == .connected, let connection = member.connection,
              member.access == nil, member.approvedPlanGeneration == member.generation,
              case .permission(let tool, let sent, let cwd, _) = request.kind, tool == "Bash" || tool == "command",
              let command = sent, member.approvedPlan.contains(command),
              member.approvedPlanRevision != nil, currentPlan(id: id, role: role).revision == member.approvedPlanRevision,
              PermissionTriage.mayPreapprove(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                folder: folder, cwdMayHaveMoved: member.cwdMayHaveMoved) else { return false }
        let requestId = request.id, generation = member.generation
        member.judging.remove(requestId)
        if tool == "Bash", !PermissionTriage.keepsDirectory(command, folder: folder) { member.cwdMayHaveMoved = true }
        pairs[id]?.members[role] = member
        Task.detached(priority: .userInitiated) { [weak self] in
            let ok = (try? connection.decide(requestId: requestId, generation: generation, allow: true)) != nil
            await self?.autoAllowed(id: id, role: role, generation: generation, ok: ok, reason: "まとめて承認した予定", label: "命令")
        }
        return true
    }

    // MARK: - 送る・答える

    public func send(_ text: String, attachments: [String], to target: TargetKey, replyTo: RequestKey?,
                     check: SendCheck?) async throws {
        // 直接の組の要求は answer・decide で答える
        guard replyTo == nil else { throw PairHubError.notSupported }
        // 添付は画像のファイルの場所（195番）。種類・あるか・大きさを、送る前に確かめる
        let images = attachments.map { URL(fileURLWithPath: $0) }
        guard attachments.allSatisfy({ $0.hasPrefix("/") }), images.allSatisfy({ ImageFile.read($0) != nil }) else {
            throw PairHubError.failed(ConnectionError.unreadableImage.description)
        }
        let (id, role, connection) = try current(target)
        if check?.status == .idle {
            guard let member = pairs[id]?.members[role], member.status == .idle, member.pending.isEmpty else {
                throw PairHubError.changedStatus
            }
        }
        let date = Date()
        // 送る前に手元で running にする（running の知らせが届くまでのあいだに、取り次ぎが割り込まないように）
        let before = markRunning(id: id, role: role, generation: target.generation)
        // 画面の行は送る前に置く（すぐ返事が来ても、送った文が返事より上に出るように。302番 必須3）
        let entry = addScreen(id, role, mark: "›", Self.withImages(text, count: attachments.count), pending: true)
        // 消さなかったら（送れた・届いたか分からない）、確かな行にする
        defer { settleScreen(id, role, entry: entry) }
        do { try await Task.detached(priority: .userInitiated) { try connection.send(text, images: images) }.value } catch {
            // 書き始めたあとの失敗（writeUnconfirmed）は届いたかもしれないので、running のままにする（取り次ぎが割り込まないように。
            // 状態は子からの知らせで直る）。ほかの失敗は届いていないので元に戻す（201番 追記1）。
            // 画面の行も、届いていないと分かるときだけ消す
            if (error as? ConnectionError) != .writeUnconfirmed {
                restoreStatus(id: id, role: role, generation: target.generation, to: before)
                removeScreen(id, role, entry: entry)
            }
            throw (error as? ConnectionError).map(Self.hubError) ?? error
        }
        // 送れてから履歴に入れる（182番 任意2）
        appendMessage(id, PairMessage(source: target.agent, from: .user, to: .agent(target.agent), text: text, date: date,
                                               images: attachments.map { PairImage(path: $0, caption: nil) },
                                               toRole: role.rawValue))
    }

    public func answer(_ key: RequestKey, answers: [String: [String]]) async throws {
        let (id, role, connection) = try current(key.target)
        guard let request = pairs[id]?.members[role]?.pending.first(where: { $0.id == key.requestId }) else {
            throw PairHubError.staleRequest
        }
        guard case .question(let questions) = request.kind else { throw PairHubError.invalidAnswer }
        // 番号 → 質問の文に戻す。正しく戻せない形は答えない（182番 必須3）
        // - 同じ文の質問が2つあると、文を鍵にした答えが上書きされる
        guard Set(questions.map(\.text)).count == questions.count else {
            throw PairHubError.failed("同じ文の質問が2つあるので、ここからは答えられません")
        }
        guard Set(answers.keys) == Set(questions.indices.map(String.init)) else { throw PairHubError.invalidAnswer }
        var byText: [String: [String]] = [:]
        for (index, q) in questions.enumerated() {
            let chosen = answers[String(index)] ?? []
            // 出した選択肢のどれか1つだけ。複数選べる質問は、出した選択肢から1つ以上（同じものを2回選ばない）。
            // 自分で書いてよい質問は、選択肢にない文1つだけでもよい（空白だけは断る。選択肢と混ぜない）
            let freeText = q.allowsOther && chosen.count == 1 && !q.options.contains(chosen[0])
                && !chosen[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard freeText || (q.multiSelect ? (!chosen.isEmpty && Set(chosen).count == chosen.count) : chosen.count == 1)
                    && chosen.allSatisfy(q.options.contains) else { throw PairHubError.invalidAnswer }
            byText[q.text] = chosen
        }
        let generation = key.target.generation, requestId = key.requestId
        try await Self.run { [byText] in try connection.answer(requestId: requestId, generation: generation, answers: byText) }
    }

    public func decide(_ key: RequestKey, allow: Bool) async throws {
        let (id, role, connection) = try current(key.target)
        let generation = key.target.generation, requestId = key.requestId
        // 持ち主が答えたので、AI からは送らない（二度送らないため）
        pairs[id]?.members[role]?.judging.remove(requestId)
        // 送る前に印を付ける（届いたか分からない失敗でも、場所が変わったかもしれないとみなす）。
        // 読むだけと言い切れない Bash は、引用・展開を経て cd しているかもしれないので、すべて印を付ける（PR #77 の指摘）
        if allow, let request = pairs[id]?.members[role]?.pending.first(where: { $0.id == requestId }),
           case .permission(let tool, let command, _, _) = request.kind, tool == "Bash",
           let folder = pairs[id]?.stored.folder, !PermissionTriage.keepsDirectory(command ?? "", folder: folder) {
            pairs[id]?.members[role]?.cwdMayHaveMoved = true
        }
        try await Self.run { try connection.decide(requestId: requestId, generation: generation, allow: allow) }
    }

    public func interrupt(_ target: TargetKey) async throws {
        let (_, _, connection) = try current(target)
        try await Self.run { try connection.interrupt() }
    }

    // MARK: - 取り次ぎ（190番）

    /// outbox/ の1件。text は送る本文（記録・エラーの文に入れない）
    struct RelayItem {
        let url: URL
        /// 役（#26）
        let to: MemberRole
        let from: MemberRole?
        let text: String
    }

    /// 見回り1回。開いている組ごとに、宛先ごとに古い1件だけを、相方が空いていれば送る
    func relaySweep() async {
        for id in order {
            guard let runtime = pairs[id], !runtime.closed else { continue }
            var sent: Set<MemberRole> = []
            for item in relayScan(id) {
                // 待っている pong は相方に届けず、アプリが受け取る（番を増やさない・送り合いが止まらなくならないように。#16）。
                // 宛先ごとの1件の決まりより先に見る（Claude 宛ての普通の伝言が待っていても、pong の受け取りが止まらないように。#49 の P2）
                if consumePong(id: id, item: item) { continue }
                guard !sent.contains(item.to) else { continue }
                // 1回の見回りで、1つの宛先には1つだけ（送れなくても、後ろの文は追い越さない）
                sent.insert(item.to)
                await relayDeliver(id: id, item: item)
            }
        }
    }

    /// outbox/ を古い順に読む。形が違うものは failed/ に移して警告する（何度も試さない）
    func relayScan(_ id: String) -> [RelayItem] {
        // 作業用の場所が無いとき（外した・消された・ID の形が違う）は黙って飛ばす
        guard let outbox = (try? workDir(id))?.appendingPathComponent("outbox") else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: keys) else { return [] }
        var found: [(item: RelayItem, second: Int, date: Date)] = []
        for url in urls where url.pathExtension == "json" && !relayIgnored.contains(url.path) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { relayReject(id, url, "普通のファイルではない"); continue }
            guard let size = values?.fileSize, size <= Self.relayMaxBytes else { relayReject(id, url, "大きすぎる"); continue }
            guard let data = try? Data(contentsOf: url),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                relayReject(id, url, "JSON の形が違う"); continue
            }
            // 宛先は役の名前（a〜e。#26）。その種類が1人だけなら、種類の名前（claude・codex。前の形）も受ける
            guard let toName = dict["to"] as? String, let to = roleNamed(toName, in: id) else {
                relayReject(id, url, "宛先が組の役の名前でない"); continue
            }
            guard let text = dict["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                relayReject(id, url, "本文が無い"); continue
            }
            // 送り主が空・不明のときは nil（「[相方から]」を付けて送る）
            let from = (dict["from"] as? String).flatMap { roleNamed($0, in: id) }
            // 自分宛ては、書き間違いの見込みが高く、届けると同じ人の中で回り続けるおそれがあるので送らない
            guard from != to else { relayReject(id, url, "宛先が送り主と同じ"); continue }
            let second = Int(url.lastPathComponent.prefix { $0.isNumber }) ?? Int.max
            let date = values?.creationDate ?? values?.contentModificationDate ?? .distantFuture
            found.append((RelayItem(url: url, to: to, from: from, text: text), second, date))
        }
        return found.sorted {
            ($0.second, $0.date, $0.item.url.lastPathComponent) < ($1.second, $1.date, $1.item.url.lastPathComponent)
        }.map(\.item)
    }

    /// outbox/ の中の場所（failed・sending）を用意して返す。作れなくても場所は返す（移すときに失敗する）
    private func relaySubdir(_ id: String, _ name: String) -> URL? {
        guard let dir = (try? workDir(id))?.appendingPathComponent("outbox/" + name) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// failed/ に移す。移せたら true
    private func relayMoveToFailed(_ id: String, _ url: URL) -> Bool {
        guard let failed = relaySubdir(id, "failed") else { return false }
        return (try? FileManager.default.moveItem(at: url, to: failed.appendingPathComponent(url.lastPathComponent))) != nil
    }

    /// 開いたとき（アプリを起動して開いたときも）、sending/ に残っている文を片づける。
    /// 届いたか分からないので送り直さず、failed/ に移して警告する（201番 必須2）。送っている途中のものは動かさない
    private func relayRecoverSending(_ id: String) {
        guard let sending = (try? workDir(id))?.appendingPathComponent("outbox/sending"),
              let urls = try? FileManager.default.contentsOfDirectory(at: sending, includingPropertiesForKeys: nil) else { return }
        let pairName = pairs[id]?.stored.name ?? ""
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !relayInFlight.contains(url.path) {
            let name = url.lastPathComponent
            pairs[id]?.relayWarning = relayMoveToFailed(id, url)
                ? "ワークスペース「\(pairName)」: 送っている途中で止まった文（\(name)。届いたか分かりません）を、送り直さずに outbox/failed/ に移しました"
                : "ワークスペース「\(pairName)」: 送っている途中で止まった文（\(name)。届いたか分かりません）を outbox/failed/ に移せませんでした。送り直さずに outbox/sending/ に残しています"
        }
    }

    /// 形が違う文を failed/ に移し、警告する。移せなければ、アプリを閉じるまで見ない
    private func relayReject(_ id: String, _ url: URL, _ reason: String) {
        let name = url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        if relayMoveToFailed(id, url) {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次げない文（\(name)・\(reason)）を outbox/failed/ に移しました"
        } else {
            relayIgnored.insert(url.path)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次げない文（\(name)・\(reason)）を outbox/failed/ に移せませんでした。送らずに残しています"
        }
    }

    /// 相方が空いていれば送る。空いていなければ、ファイルを残して待つ（201番）
    /// - 順番は「outbox/sending/ に移す → 送って受け付けを待つ → 片づける」。移せたものだけ送る。sending/ は見回りで拾わないので、
    ///   片づけに失敗しても、同じ文をもう一度送ることはない
    /// - 受け付けた: sending/ から消し、履歴に入れる
    /// - 書けなかった（writeFailed・notRunning。届いていない）: outbox/ に戻し、次の見回りで試す
    /// - 断られた（rejected）・返事が無い（noReply。届いたか分からない）・ほかの失敗: 送り直さずに failed/ に移し、警告する
    private func relayDeliver(id: String, item: RelayItem) async {
        guard let member = pairs[id]?.members[item.to], let connection = member.connection, member.state == .connected,
              member.status != .running, member.status != .waiting, member.pending.isEmpty else { return }
        let generation = member.generation
        let name = item.url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        // 空きを確かめてから送るまで、await を挟まない（空いていない相方の文を sending/ に溜めないため）
        guard let sendingDir = relaySubdir(id, "sending") else { return }
        let sending = sendingDir.appendingPathComponent(name)
        do { try FileManager.default.moveItem(at: item.url, to: sending) } catch {
            // 移せなければ送らない。outbox に残し、次の見回りでまた試す
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）を outbox/sending/ に移せなかったので、送らずに outbox に残しています"
            return
        }
        relayInFlight.insert(sending.path)
        defer { relayInFlight.remove(sending.path) }
        let label = item.from.flatMap { displayName($0, in: id) }.map { "[\($0) から]" } ?? "[相方から]"
        let text = label + " " + item.text
        // 履歴の種類は、送る前に控える（送っているあいだに組を外しても書けるように）
        let toKind = member.kind
        let fromKind = item.from.flatMap { pairs[id]?.members[$0]?.kind }
        let date = Date()
        // 送る前に手元で running にする（送っているあいだに idle の知らせが来ても、そちらが後に入る）
        let before = markRunning(id: id, role: item.to, generation: generation)
        // 画面の行は送る前に置く（302番 必須3）。届いていないと分かるとき（書けなかった・起動していない・断られた）だけ消す
        let entry = addScreen(id, item.to, mark: "›", text, pending: true)
        defer { settleScreen(id, item.to, entry: entry) }
        // 受け付けを待つ（Codex は最長 30 秒）。actor の外で待つ。エラーの文に本文は入れない
        let error = await Self.runConfirmed({ try connection.sendConfirmed(text) })
        // 送っているあいだに組を外したときは、何もしない（消した作業用の場所を作り直さないため）
        guard pairs[id] != nil else { return }
        if let error {
            switch error {
            case .writeFailed, .notRunning:
                // 届いていないので、手元の running と画面の行を元に戻す
                restoreStatus(id: id, role: item.to, generation: generation, to: before)
                removeScreen(id, item.to, entry: entry)
                // 届いていない。outbox に戻して、次の見回りで試す。戻せなければ sending/ に残る（開いたときに failed/ へ）
                if (try? FileManager.default.moveItem(at: sending, to: item.url)) == nil {
                    pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送れなかった文（\(name)）を outbox に戻せませんでした。outbox/sending/ に残しています"
                }
            case .rejected:
                restoreStatus(id: id, role: item.to, generation: generation, to: before)
                removeScreen(id, item.to, entry: entry)
                let moved = relayMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）を相手が受け付けませんでした。送り直さずに "
                    + (moved ? "outbox/failed/ に移しました" : "outbox/sending/ に残しています")
            default:
                // 届いたかもしれないので、running のままにする（作業中かもしれない相方に送らないため。状態は子からの知らせで直る）
                let moved = relayMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 取り次ぐ文（\(name)）に受け付けの返事がありませんでした（届いたか分かりません）。送り直さずに "
                    + (moved ? "outbox/failed/ に移しました" : "outbox/sending/ に残しています")
            }
            return
        }
        if (try? FileManager.default.removeItem(at: sending)) == nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送った文（\(name)）を outbox/sending/ から消せませんでした（もう一度は送りません）"
        }
        // 送っているあいだに開き直した・外したときは、状態と履歴を書かない
        guard pairs[id]?.members[item.to]?.generation == generation else { return }
        appendMessage(id, PairMessage(source: toKind, from: fromKind.map { .agent($0) } ?? .unknown,
                                               to: .agent(toKind), text: text, date: date,
                                               fromRole: fromKind == nil ? nil : item.from?.rawValue, toRole: item.to.rawValue))
    }

    // MARK: - 成果物（deliver.sh。役の作り替えの段階4の2）

    /// 受け取る成果物の拡張子と種類
    static let deliverableKinds: [String: PairFile.Kind] = ["html": .html, "htm": .html, "swift": .swift]
    /// 受け取る成果物の大きさの上限
    static let deliverableMaxBytes = 5 * 1024 * 1024
    /// 見たことのある deliveries/ の1件（消せなかったものを、2回出さないため）
    private var deliveryIgnored: Set<String> = []

    /// deliveries/ の1件を読んで確かめる。だめなら理由を返す。
    /// ファイルは、リンクをたどった先が、ワークスペースのフォルダの中の普通のファイルで、HTML か Swift で、上限より小さいものだけ
    public static func deliverable(_ data: Data, folder: String) -> Result<(from: String, file: PairFile), DeliveryRejection> {
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let from = dict["from"] as? String, let path = dict["path"] as? String, path.hasPrefix("/") else {
            return .failure(.init("JSON の形が違う"))
        }
        let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root + "/") else { return .failure(.init("ワークスペースのフォルダの外のファイル")) }
        guard let kind = deliverableKinds[url.pathExtension.lowercased()] else { return .failure(.init("HTML・Swift のファイルではない")) }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true else { return .failure(.init("普通のファイルではないか、見つからない")) }
        guard let size = values?.fileSize, size <= deliverableMaxBytes else { return .failure(.init("大きすぎる")) }
        let note = (dict["note"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
        return .success((from: from, file: PairFile(path: url.path, kind: kind, note: note)))
    }

    public struct DeliveryRejection: Error, Equatable, Sendable {
        public let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// 見回り1回。開いている組ごとに deliveries/ を古い順に読み、確かめた成果物を会話に足す。
    /// だめなものは deliveries/failed/ に移して警告する（何度も試さない）
    func deliverySweep() {
        for id in order {
            guard let runtime = pairs[id], !runtime.closed,
                  let inbox = (try? workDir(id))?.appendingPathComponent("deliveries"),
                  let urls = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
            else { continue }
            let pairName = runtime.stored.name
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where url.pathExtension == "json" && !deliveryIgnored.contains(url.path) {
                let name = url.lastPathComponent
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let result: Result<(from: String, file: PairFile), DeliveryRejection>
                if values?.isRegularFile != true {
                    result = .failure(.init("普通のファイルではない"))
                } else if (values?.fileSize ?? Int.max) > Self.relayMaxBytes {
                    result = .failure(.init("大きすぎる"))
                } else if let data = try? Data(contentsOf: url) {
                    result = Self.deliverable(data, folder: runtime.stored.folder)
                } else {
                    result = .failure(.init("読めない"))
                }
                switch result {
                case .success(let found):
                    guard let role = roleNamed(found.from, in: id), let kind = pairs[id]?.members[role]?.kind else {
                        deliveryReject(id, url, "送り主が組の役の名前でない"); continue
                    }
                    if (try? FileManager.default.removeItem(at: url)) == nil {
                        deliveryIgnored.insert(url.path)
                        pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 受け取った成果物の知らせ（\(name)）を deliveries/ から消せませんでした（もう一度は出しません）"
                    }
                    let fileName = URL(fileURLWithPath: found.file.path).lastPathComponent
                    appendMessage(id, PairMessage(source: kind, from: .agent(kind), to: .user,
                                                           text: "成果物: \(fileName)" + (found.file.note.map { "（\($0)）" } ?? ""),
                                                           date: Date(), files: [found.file], fromRole: role.rawValue))
                    addScreen(id, role, mark: kind == .claude ? "⏺" : "•", "成果物を渡した: \(fileName)")
                case .failure(let rejection):
                    deliveryReject(id, url, rejection.reason)
                }
            }
        }
    }

    /// 受け取れない成果物の知らせを deliveries/failed/ に移し、警告する。移せなければ、アプリを閉じるまで見ない
    private func deliveryReject(_ id: String, _ url: URL, _ reason: String) {
        let name = url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        let failed = url.deletingLastPathComponent().appendingPathComponent("failed")
        try? FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? FileManager.default.moveItem(at: url, to: failed.appendingPathComponent(name))) != nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 受け取れない成果物（\(name)・\(reason)）を deliveries/failed/ に移しました"
        } else {
            deliveryIgnored.insert(url.path)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 受け取れない成果物（\(name)・\(reason)）を deliveries/failed/ に移せませんでした。出さずに残しています"
        }
    }

    // MARK: - PR の監視の頼み（watch-pr.sh）

    /// 見回り1回。開いている組ごとに watch-requests/ を古い順に読み、頼みをアプリに渡す。
    /// だめなものは watch-requests/failed/ に移して警告する（何度も試さない）。受け取り先が無ければ拾わない
    func watchRequestSweep() async {
        guard let deliver = factory.pullWatchRequested else { return }
        var found: [PullWatchRequest] = []
        for id in order {
            guard let runtime = pairs[id], !runtime.closed,
                  let inbox = (try? workDir(id))?.appendingPathComponent("watch-requests"),
                  let urls = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
            else { continue }
            let pairName = runtime.stored.name
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where url.pathExtension == "json" && !deliveryIgnored.contains(url.path) {
                let name = url.lastPathComponent
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true, (values?.fileSize ?? Int.max) <= Self.relayMaxBytes,
                      let data = try? Data(contentsOf: url), let parsed = PullWatchRequest.parse(data) else {
                    watchRequestReject(id, url, "形が違う"); continue
                }
                guard let role = roleNamed(parsed.from, in: id) else {
                    watchRequestReject(id, url, "送り主が組の役の名前でない"); continue
                }
                if (try? FileManager.default.removeItem(at: url)) == nil {
                    deliveryIgnored.insert(url.path)
                    pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: PR の監視の頼み（\(name)）を watch-requests/ から消せませんでした（もう一度は渡しません）"
                }
                found.append(PullWatchRequest(pairID: PairOrigin.direct.prefix + id, pairName: pairName, role: role.rawValue,
                                              number: parsed.number))
                let mark = pairs[id]?.members[role]?.kind == .codex ? "•" : "⏺"
                addScreen(id, role, mark: mark, "PR #\(parsed.number) の監視を頼んだ")
            }
        }
        if !found.isEmpty { await deliver(found) }
    }

    /// 受け取れない監視の頼みを watch-requests/failed/ に移し、警告する。移せなければ、アプリを閉じるまで見ない
    private func watchRequestReject(_ id: String, _ url: URL, _ reason: String) {
        let name = url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        let failed = url.deletingLastPathComponent().appendingPathComponent("failed")
        try? FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? FileManager.default.moveItem(at: url, to: failed.appendingPathComponent(name))) != nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 受け取れない PR の監視の頼み（\(name)・\(reason)）を watch-requests/failed/ に移しました"
        } else {
            deliveryIgnored.insert(url.path)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 受け取れない PR の監視の頼み（\(name)・\(reason)）を watch-requests/failed/ に移せませんでした。渡さずに残しています"
        }
    }

    // MARK: - 仮想端末の頼み（device.sh）

    /// 片づけ中の頼みの列。端末を選ぶのは1度に1件（同時に頼まれても、同じ端末を2つの組に渡さないため）
    private var deviceQueue: Task<Void, Never>?

    /// device-requests/ の1件（{"from": "<役の名前>", "op": "android" | "ios" | "release"}）を読む。形が違えば nil
    package static func parseDeviceRequest(_ data: Data) -> (from: String, op: String)? {
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let from = dict["from"] as? String, !from.isEmpty,
              let op = dict["op"] as? String, ["android", "ios", "release"].contains(op) else { return nil }
        return (from, op)
    }

    /// 見回り1回。開いている組ごとに device-requests/ を古い順に拾い、.working に名前を変えて列に並べる。
    /// 結果は <名前>.result に書く（1行目が ok か ng、2行目から頼んだ AI に見せる文。device.sh が読んで消す）
    func deviceRequestSweep() {
        for id in order {
            guard let runtime = pairs[id], !runtime.closed,
                  let inbox = (try? workDir(id))?.appendingPathComponent("device-requests"),
                  let urls = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
            else { continue }
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where url.pathExtension == "json" && !deliveryIgnored.contains(url.path) {
                let working = url.deletingPathExtension().appendingPathExtension("working")
                let result = url.deletingPathExtension().appendingPathExtension("result")
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true, (values?.fileSize ?? Int.max) <= Self.relayMaxBytes,
                      let data = try? Data(contentsOf: url), let request = Self.parseDeviceRequest(data),
                      let role = roleNamed(request.from, in: id) else {
                    if (try? FileManager.default.removeItem(at: url)) == nil { deliveryIgnored.insert(url.path) }
                    Self.deviceAnswer(result, ok: false, "頼みの形が違うので、端末をつなぎませんでした")
                    continue
                }
                guard (try? FileManager.default.moveItem(at: url, to: working)) != nil else {
                    deliveryIgnored.insert(url.path)
                    continue
                }
                let previous = deviceQueue
                deviceQueue = Task {
                    await previous?.value
                    await self.deviceHandle(id: id, role: role, op: request.op, working: working, result: result)
                }
            }
        }
    }

    /// ほかの開いている組の選択（device/SKILL.md の中身）
    private func deviceSelections(except id: String) -> Set<String> {
        Set(order.filter { $0 != id && pairs[$0]?.closed == false }.compactMap { other in
            (try? workDir(other)).flatMap { try? String(contentsOf: $0.appendingPathComponent("device/SKILL.md"), encoding: .utf8) }
        })
    }

    /// 選択の中身に合う端末を、ほかの開いている組が選択していなければ、画面の外で止める（待たない）
    private func shutdownDevice(_ text: String, except id: String) {
        guard !deviceSelections(except: id).contains(text) else { return }
        Task.detached(priority: .utility) { try? VirtualDevices.shutdown(skill: text) }
    }

    /// 組の選択を消す。device.sh で取った端末（印の中身と今の選択が同じ）なら止める。人が選んだ端末は止めない。
    /// 戻り値: 選択を消せたか（無かったときも true）・止めにいったか
    private func releaseDevice(_ id: String) -> (removed: Bool, stopping: Bool) {
        guard let skill = try? workDir(id).appendingPathComponent("device/SKILL.md") else { return (true, false) }
        let mark = VirtualDevices.acquiredURL(skill)
        let text = try? String(contentsOf: skill, encoding: .utf8)
        let acquired = try? String(contentsOf: mark, encoding: .utf8)
        try? FileManager.default.removeItem(at: mark)
        let removed = !FileManager.default.fileExists(atPath: skill.path) || (try? FileManager.default.removeItem(at: skill)) != nil
        guard removed, let text, text == acquired else { return (removed, false) }
        shutdownDevice(text, except: id)
        return (true, true)
    }

    /// 頼み1件。release は選択を消し、device.sh で取った端末なら止める。android・ios は、ほかの開いている組が選択していない端末を選んで書く
    private func deviceHandle(id: String, role: MemberRole, op: String, working: URL, result: URL) async {
        defer { try? FileManager.default.removeItem(at: working) }
        guard pairs[id]?.closed == false, let skill = try? workDir(id).appendingPathComponent("device/SKILL.md") else {
            Self.deviceAnswer(result, ok: false, "ワークスペースが閉じているので、端末をつなぎませんでした")
            return
        }
        let mark = pairs[id]?.members[role]?.kind == .codex ? "•" : "⏺"
        if op == "release" {
            guard FileManager.default.fileExists(atPath: skill.path) else {
                Self.deviceAnswer(result, ok: true, "つないでいる端末はありません")
                return
            }
            let released = releaseDevice(id)
            guard released.removed else {
                Self.deviceAnswer(result, ok: false, "端末を返せませんでした")
                return
            }
            Self.deviceAnswer(result, ok: true, released.stopping ? "端末を返して、止めました" : "端末を返しました（人が選んだ端末なので止めていません）")
            addScreen(id, role, mark: mark, released.stopping ? "仮想端末を返して止めた" : "仮想端末を返した")
            return
        }
        let android = op == "android"
        let current = try? String(contentsOf: skill, encoding: .utf8)
        let acquired = try? String(contentsOf: VirtualDevices.acquiredURL(skill), encoding: .utf8)
        let used = deviceSelections(except: id)
        do {
            let prepared = try await Task.detached(priority: .utility) {
                try VirtualDevices.prepare(android: android, current: current, used: used)
            }.value
            // 起動・作成を待っているあいだに組を閉じた・外したときは、つながない
            let device = prepared.device
            guard pairs[id]?.closed == false else {
                // この頼みのために起動・作成した端末は止める
                if device.skill != current { shutdownDevice(device.skill, except: id) }
                Self.deviceAnswer(result, ok: false, "端末の準備中にワークスペースが閉じたので、つなぎませんでした")
                return
            }
            if device.skill != current {
                try await Task.detached(priority: .utility) { try VirtualDevices.write(device, to: skill) }.value
                try? Data(device.skill.utf8).write(to: VirtualDevices.acquiredURL(skill), options: .atomic)
                // 別の種類に替えたときは、前に device.sh で取った端末を止める
                if let current, current == acquired { shutdownDevice(current, except: id) }
            }
            Self.deviceAnswer(result, ok: true, VirtualDevices.acquiredText(device, how: prepared.how))
            addScreen(id, role, mark: mark, "仮想端末（\(device.name)）を\(prepared.how)")
        } catch {
            Self.deviceAnswer(result, ok: false, "\(android ? "Android Emulator" : "iOS Simulator") の端末をつなげませんでした。"
                              + "人に、\(android ? "Android SDK" : "Xcode") と端末の空きを確かめてもらう")
        }
    }

    private static func deviceAnswer(_ url: URL, ok: Bool, _ text: String) {
        try? Data(((ok ? "ok" : "ng") + "\n" + text + "\n").utf8).write(to: url, options: .atomic)
    }

    // MARK: - 共有の作業表（#59・#65）

    /// board/ の1件（board.sh が置いた頼み）。題・中身は記録・警告の文に入れない
    struct BoardRequest {
        enum Op {
            case add(title: String, text: String)
            case take
            case finish(Int)
            case release(Int)
        }
        let url: URL
        let from: MemberRole
        let op: Op
    }

    /// 取れた作業を子に届ける文
    static func boardTakeText(_ item: WorkBoard.Item) -> String {
        """
        [作業表から] #\(item.number) \(item.title)
        \(item.text)

        終わったら `bash ~/.claude/agent-dashboard/scripts/board.sh done \(item.number)`、やめるなら `bash ~/.claude/agent-dashboard/scripts/board.sh release \(item.number)` を実行する。
        """
    }

    /// 待っている作業が無いときに届ける文
    public static let boardEmptyText = "[作業表から] 待っている作業はありません。"

    /// 見回り1回。表を開いている組に写し、組ごとに board/ の頼みを古い順に片づける。
    /// take は頼んだ人が空いてから（取れた作業を送るため）。1回の見回りで1人の take は1つで、その人の後ろの頼みは追い越さない
    func boardSweep() async {
        guard let board else { return }
        boardMirror(board)
        for id in order {
            guard let runtime = pairs[id], !runtime.closed else { continue }
            var stopped: Set<MemberRole> = []
            for request in boardScan(id) {
                // take を待っているあいだに組を閉じた・外したときは、残りを次の見回りに回す
                guard pairs[id]?.closed == false else { break }
                guard !stopped.contains(request.from) else { continue }
                if case .take = request.op {
                    stopped.insert(request.from)
                    guard pairs[id]?.members[request.from]?.needsBoardResume != true else { continue }
                    await boardTake(id: id, request: request, board: board)
                } else {
                    boardApply(id: id, request: request, board: board)
                }
            }
            for role in MemberRole.allCases where runtime.members[role]?.needsBoardResume == true {
                guard let generation = runtime.members[role]?.generation else { continue }
                await resumeBoard(id: id, role: role, generation: generation, board: board)
            }
        }
    }

    private func resumeBoard(id: String, role: MemberRole, generation: Int, board: WorkBoard) async {
        guard let pair = pairs[id], !pair.closed, !pair.pingRequested, pair.pingToken == nil,
              let member = pair.members[role], member.generation == generation, member.needsBoardResume,
              member.state == .connected, member.status == .idle, member.pending.isEmpty,
              let connection = member.connection else { return }
        pairs[id]?.members[role]?.needsBoardResume = false
        let text: String
        do {
            guard let message = try board.resumeMessage(for: boardOwner(id, role)) else { return }
            text = message
        } catch {
            pairs[id]?.relayWarning = "再開用の作業表を読み取れませんでした。"
            return
        }
        let date = Date()
        let before = markRunning(id: id, role: role, generation: generation)
        let entry = addScreen(id, role, mark: "›", "[作業表の再開] 担当分と組の未完了を確認", pending: true)
        defer { settleScreen(id, role, entry: entry) }
        let error = await Self.runConfirmed { try connection.sendConfirmed(text) }
        guard let current = pairs[id], !current.closed, let active = current.members[role],
              active.generation == generation else { return }
        if let error {
            if error == .writeFailed || error == .notRunning || error == .rejected {
                restoreStatus(id: id, role: role, generation: generation, to: before)
                removeScreen(id, role, entry: entry)
            }
            pairs[id]?.relayWarning = "再開用の作業表の受け渡しを確認できませんでした。自動再送はしません。"
            return
        }
        appendMessage(id, PairMessage(source: member.kind, from: .unknown, to: .agent(member.kind),
                                              text: text, date: date, toRole: role.rawValue))
    }

    /// 表を、開いている組の作業用の場所の board.json に写す（board.sh list が読む）。変わったときだけ書く
    private func boardMirror(_ board: WorkBoard) {
        guard let data = board.mirrorData() else { return }
        for id in order where pairs[id]?.closed == false && boardMirrored[id] != data {
            guard let dir = try? workDir(id) else { continue }
            if (try? data.write(to: dir.appendingPathComponent("board.json"), options: .atomic)) != nil {
                boardMirrored[id] = data
            }
        }
    }

    /// board/ を古い順に読む。形が違うものは board/failed/ に移して警告する（何度も試さない）
    func boardScan(_ id: String) -> [BoardRequest] {
        guard let dir = (try? workDir(id))?.appendingPathComponent("board") else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return [] }
        var found: [(request: BoardRequest, second: Int, date: Date)] = []
        for url in urls where url.pathExtension == "json" && !relayIgnored.contains(url.path) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { boardReject(id, url, "普通のファイルではない"); continue }
            guard let size = values?.fileSize, size <= Self.relayMaxBytes else { boardReject(id, url, "大きすぎる"); continue }
            guard let data = try? Data(contentsOf: url),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                boardReject(id, url, "JSON の形が違う"); continue
            }
            // 頼んだ人は役の名前（a〜e）だけ（取った人を決めるため。種類の名前は受けない）
            guard let fromName = dict["from"] as? String, let from = MemberRole(rawValue: fromName),
                  pairs[id]?.members[from] != nil else {
                boardReject(id, url, "頼んだ人が組の役の名前でない"); continue
            }
            let op: BoardRequest.Op
            switch dict["op"] as? String {
            case "add":
                guard let title = dict["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    boardReject(id, url, "題が無い"); continue
                }
                op = .add(title: title, text: dict["text"] as? String ?? "")
            case "take":
                op = .take
            case "done", "release":
                guard let number = dict["number"] as? Int, number > 0 else { boardReject(id, url, "番号が無い"); continue }
                op = dict["op"] as? String == "done" ? .finish(number) : .release(number)
            default:
                boardReject(id, url, "頼みの種類が違う"); continue
            }
            let second = Int(url.lastPathComponent.prefix { $0.isNumber }) ?? Int.max
            let date = values?.creationDate ?? values?.contentModificationDate ?? .distantFuture
            found.append((BoardRequest(url: url, from: from, op: op), second, date))
        }
        return found.sorted {
            ($0.second, $0.date, $0.request.url.lastPathComponent) < ($1.second, $1.date, $1.request.url.lastPathComponent)
        }.map(\.request)
    }

    /// board/ の中の場所（failed・sending）を用意して返す
    private func boardSubdir(_ id: String, _ name: String) -> URL? {
        guard let dir = (try? workDir(id))?.appendingPathComponent("board/" + name) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// board/failed/ に移す。移せたら true
    private func boardMoveToFailed(_ id: String, _ url: URL) -> Bool {
        guard let failed = boardSubdir(id, "failed") else { return false }
        return (try? FileManager.default.moveItem(at: url, to: failed.appendingPathComponent(url.lastPathComponent))) != nil
    }

    /// 片づける前に board/sending/ に移す（片づけに失敗しても、同じ頼みを二度は片づけない）。移せなければ nil
    private func boardMoveToSending(_ id: String, _ url: URL) -> URL? {
        guard let sending = boardSubdir(id, "sending")?.appendingPathComponent(url.lastPathComponent),
              (try? FileManager.default.moveItem(at: url, to: sending)) != nil else {
            pairs[id]?.relayWarning = "ワークスペース「\(pairs[id]?.stored.name ?? "")」: 作業表の頼み（\(url.lastPathComponent)）を "
                + "board/sending/ に移せなかったので、片づけずに board/ に残しています"
            return nil
        }
        return sending
    }

    /// 形が違う頼みを board/failed/ に移し、警告する。移せなければ、アプリを閉じるまで見ない
    private func boardReject(_ id: String, _ url: URL, _ reason: String) {
        let name = url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        if boardMoveToFailed(id, url) {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 片づけられない作業表の頼み（\(name)・\(reason)）を board/failed/ に移しました"
        } else {
            relayIgnored.insert(url.path)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 片づけられない作業表の頼み（\(name)・\(reason)）を board/failed/ に移せませんでした。片づけずに残しています"
        }
    }

    /// 開いたとき、board/sending/ に残っている頼みを片づける。片づいたか（take なら、届いたか）分からないので、
    /// やり直さずに board/failed/ に移して警告する（取り次ぎの outbox/sending/ と同じ。取った作業は取ったままにする）
    private func boardRecoverSending(_ id: String) {
        guard let sending = (try? workDir(id))?.appendingPathComponent("board/sending"),
              let urls = try? FileManager.default.contentsOfDirectory(at: sending, includingPropertiesForKeys: nil) else { return }
        let pairName = pairs[id]?.stored.name ?? ""
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !relayInFlight.contains(url.path) {
            let name = url.lastPathComponent
            pairs[id]?.relayWarning = boardMoveToFailed(id, url)
                ? "ワークスペース「\(pairName)」: 片づけている途中で止まった作業表の頼み（\(name)。片づいたか分かりません）を、やり直さずに board/failed/ に移しました"
                : "ワークスペース「\(pairName)」: 片づけている途中で止まった作業表の頼み（\(name)。片づいたか分かりません）を board/failed/ に移せませんでした。やり直さずに board/sending/ に残しています"
        }
    }

    private func boardOwner(_ id: String, _ role: MemberRole) -> WorkBoard.Owner {
        WorkBoard.Owner(pair: id, role: role.rawValue, pairName: pairs[id]?.stored.name ?? "")
    }

    /// add・done・release。await を挟まない（片づけるあいだに組が変わらない）
    private func boardApply(id: String, request: BoardRequest, board: WorkBoard) {
        if case .take = request.op { return }
        guard let sending = boardMoveToSending(id, request.url) else { return }
        let name = request.url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        let owner = boardOwner(id, request.from)
        let line: String
        do {
            switch request.op {
            case .add(let title, let text):
                let item = try board.add(title: title, text: text, by: owner)
                line = "作業表に #\(item.number) を置きました"
            case .finish(let number):
                try board.finish(number, by: owner)
                line = "作業表の #\(number) を終わりにしました"
            case .release(let number):
                try board.release(number, by: owner)
                line = "作業表の #\(number) を表に戻しました"
            case .take:
                line = ""
            }
        } catch {
            let reason = (error as? WorkBoard.Failure)?.description ?? "作業表を書けませんでした"
            let moved = boardMoveToFailed(id, sending)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 作業表の頼み（\(name)）を片づけられませんでした（\(reason)）。やり直さずに "
                + (moved ? "board/failed/ に移しました" : "board/sending/ に残しています")
            return
        }
        addScreen(id, request.from, mark: "▤", line)
        if (try? FileManager.default.removeItem(at: sending)) == nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 片づけた作業表の頼み（\(name)）を board/sending/ から消せませんでした（もう一度は片づけません）"
        }
    }

    /// take。頼んだ人が空いていれば、表から1つ取り、その中身（無ければ、無いこと）を送って受け付けを待つ。
    /// 空いていなければ、頼みを残して待つ（取り次ぎの relayDeliver と同じ決まり）
    /// - 受け付けた: board/sending/ から消し、履歴に入れる
    /// - 書けなかった（writeFailed・notRunning。届いていない）: 取った作業を表に戻し、頼みを board/ に戻して、次の見回りで試す
    /// - 断られた（rejected。届いていない）: 取った作業を表に戻し、頼みを board/failed/ に移して警告する
    /// - 返事が無い・ほかの失敗（届いたか分からない）: 取った作業は取ったままにし（配り直さない）、頼みを board/failed/ に移して警告する
    private func boardTake(id: String, request: BoardRequest, board: WorkBoard) async {
        let role = request.from
        guard let member = pairs[id]?.members[role], let connection = member.connection, member.state == .connected,
              member.status != .running, member.status != .waiting, member.pending.isEmpty else { return }
        let generation = member.generation
        let name = request.url.lastPathComponent
        let pairName = pairs[id]?.stored.name ?? ""
        // 空きを確かめてから送るまで、await を挟まない
        guard let sending = boardMoveToSending(id, request.url) else { return }
        relayInFlight.insert(sending.path)
        defer { relayInFlight.remove(sending.path) }
        let owner = boardOwner(id, role)
        let item: WorkBoard.Item?
        do { item = try board.take(by: owner) } catch {
            let reason = (error as? WorkBoard.Failure)?.description ?? "作業表を書けませんでした"
            let moved = boardMoveToFailed(id, sending)
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 作業表の頼み（\(name)）を片づけられませんでした（\(reason)）。やり直さずに "
                + (moved ? "board/failed/ に移しました" : "board/sending/ に残しています")
            return
        }
        let text = item.map(Self.boardTakeText) ?? Self.boardEmptyText
        let toKind = member.kind
        let date = Date()
        let before = markRunning(id: id, role: role, generation: generation)
        let entry = addScreen(id, role, mark: "›", text, pending: true)
        defer { settleScreen(id, role, entry: entry) }
        let error = await Self.runConfirmed({ try connection.sendConfirmed(text) })
        // 送っているあいだに組を外したときは、何もしない（消した作業用の場所を作り直さないため）。
        // 取った作業は取ったままになる（届いたか分からない）
        guard pairs[id] != nil else { return }
        if let error {
            switch error {
            case .writeFailed, .notRunning:
                restoreStatus(id: id, role: role, generation: generation, to: before)
                removeScreen(id, role, entry: entry)
                let released = item.map { (try? board.release($0.number, by: owner)) != nil } ?? true
                if (try? FileManager.default.moveItem(at: sending, to: request.url)) == nil {
                    pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送れなかった作業表の頼み（\(name)）を board/ に戻せませんでした。board/sending/ に残しています"
                } else if !released {
                    pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 送れなかった作業（#\(item?.number ?? 0)）を表に戻せませんでした。取ったままになっています"
                }
            case .rejected:
                restoreStatus(id: id, role: role, generation: generation, to: before)
                removeScreen(id, role, entry: entry)
                let released = item.map { (try? board.release($0.number, by: owner)) != nil } ?? true
                let moved = boardMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 作業表から送る文（\(name)）を相手が受け付けませんでした。"
                    + (released ? "" : "作業（#\(item?.number ?? 0)）は取ったままです。")
                    + "やり直さずに " + (moved ? "board/failed/ に移しました" : "board/sending/ に残しています")
            default:
                let moved = boardMoveToFailed(id, sending)
                pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 作業表から送る文（\(name)）に受け付けの返事がありませんでした（届いたか分かりません）。"
                    + (item.map { "作業（#\($0.number)）は取ったままにし、" } ?? "")
                    + "やり直さずに " + (moved ? "board/failed/ に移しました" : "board/sending/ に残しています")
            }
            return
        }
        if (try? FileManager.default.removeItem(at: sending)) == nil {
            pairs[id]?.relayWarning = "ワークスペース「\(pairName)」: 片づけた作業表の頼み（\(name)）を board/sending/ から消せませんでした（もう一度は片づけません）"
        }
        // 送っているあいだに開き直したときは、履歴を書かない
        guard pairs[id]?.members[role]?.generation == generation else { return }
        appendMessage(id, PairMessage(source: toKind, from: .unknown, to: .agent(toKind), text: text, date: date,
                                               toRole: role.rawValue))
    }

    // MARK: - 会話の履歴

    /// 組ごとに覚えておく発言の上限。アプリを開いているあいだ増え続けてメモリを使うので、超えた分は古いものから捨てる
    static let messageLimit = 2000

    /// 会話の履歴に足す。上限を超えたら古い発言から捨てる
    private func appendMessage(_ id: String, _ message: PairMessage) {
        pairs[id]?.messages.append(message)
        if let count = pairs[id]?.messages.count, count > Self.messageLimit {
            pairs[id]?.messages.removeFirst(count - Self.messageLimit)
        }
    }

    // MARK: - 画面の末尾（284番）

    /// 人ごとに覚えておく画面の行の上限
    static let screenLimit = 400

    /// 画面の末尾を読む。覚えている行の末尾に、今の状態の1行（作業中・答え待ち・起動中・つながっていない）を足す。
    /// 画面はワークスペースと人ごとなので、宛先の世代・会話 ID は見ない（開き直す前の行も、古い宛先からも読める。302番 任意1）
    public func readScreen(_ target: TargetKey, lines: Int) async throws -> [String] {
        guard lines > 0 else { return [] }
        guard let id = Self.rawId(target.pairId), let runtime = pairs[id], let role = targetRole(target, in: id),
              let member = runtime.members[role] else {
            throw PairHubError.notFound
        }
        var status: [String] = []
        switch member.state {
        case .connected:
            if !member.pending.isEmpty { status = ["? 答えを待っています（\(member.pending.count) 件）"] }
            else if member.status == .running { status = ["✻ 作業中…"] }
        case .connecting: status = ["… 起動中"]
        case .failed(let reason), .disconnected(let reason): status = ["✗ つながっていません（\(reason)）"]
        }
        let keep = max(0, lines - status.count)
        return (runtime.screens[role] ?? []).suffix(keep).map(\.text) + status
    }

    /// 人ごとの画面の行に足す。1行目に印、2行目からは字下げ（端末の見た目に寄せる）。足したまとまりの番号を返す。
    /// pending は送っている途中の文（settleScreen か removeScreen で片づける）
    @discardableResult
    private func addScreen(_ id: String, _ role: MemberRole, mark: String, _ text: String, pending: Bool = false) -> Int {
        screenEntry += 1
        let entry = screenEntry
        guard pairs[id] != nil else { return entry }
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { ScreenRow(entry: entry, text: ($0.offset == 0 ? mark + " " : "  ") + String($0.element)) }
        pairs[id]?.screens[role, default: []].append(contentsOf: rows)
        if pending { pendingScreen.insert(entry) }
        trimScreen(id, role)
        return entry
    }

    /// 送れなかった文の行を消す（ほかの行は残す）
    private func removeScreen(_ id: String, _ role: MemberRole, entry: Int) {
        pendingScreen.remove(entry)
        pairs[id]?.screens[role]?.removeAll { $0.entry == entry }
    }

    /// 送っている途中の文を、確かな行にする（消したあとに呼んでもよい）
    private func settleScreen(_ id: String, _ role: MemberRole, entry: Int) {
        guard pendingScreen.remove(entry) != nil else { return }
        trimScreen(id, role)
    }

    /// 確かな行が上限を超えた分だけ、古い確かな行から捨てる。送っている途中の行は数えず、捨てない
    /// （送れなかったときに、その行に押し出された行を失わないため。307番 必須1）
    private func trimScreen(_ id: String, _ role: MemberRole) {
        guard let screen = pairs[id]?.screens[role] else { return }
        var excess = screen.filter { !pendingScreen.contains($0.entry) }.count - Self.screenLimit
        guard excess > 0 else { return }
        var kept: [ScreenRow] = []
        kept.reserveCapacity(screen.count - excess)
        for row in screen {
            if excess > 0, !pendingScreen.contains(row.entry) { excess -= 1; continue }
            kept.append(row)
        }
        pairs[id]?.screens[role] = kept
    }

    private static func withImages(_ text: String, count: Int) -> String {
        count == 0 ? text : text + "\n[画像 \(count) 枚]"
    }

    /// 手元で running にする。前の状態を返す
    private func markRunning(id: String, role: MemberRole, generation: Int) -> AgentStatus? {
        guard let member = pairs[id]?.members[role], member.generation == generation else { return nil }
        pairs[id]?.members[role]?.status = .running
        pairs[id]?.lastBusy = .now
        return member.status
    }

    /// 送れなかったとき、手元で running にしたのを戻す（同じ世代で、まだ running のときだけ）
    private func restoreStatus(id: String, role: MemberRole, generation: Int, to status: AgentStatus?) {
        guard let status, let member = pairs[id]?.members[role], member.generation == generation, member.status == .running else { return }
        pairs[id]?.members[role]?.status = status
    }

    // MARK: - 中

    static func rawId(_ pairId: String) -> String? {
        pairId.hasPrefix(PairOrigin.direct.prefix) ? String(pairId.dropFirst(PairOrigin.direct.prefix.count)) : nil
    }

    /// 宛先が今のつなぎ（同じ役・同じ種類・同じ世代・同じ会話）か。違えば staleTarget
    private func current(_ target: TargetKey) throws -> (String, MemberRole, AgentConnection) {
        guard let id = Self.rawId(target.pairId), let role = targetRole(target, in: id), let member = pairs[id]?.members[role],
              member.kind == target.agent, let connection = member.connection, member.state == .connected,
              member.generation == target.generation, member.conversation == target.conversation else {
            throw PairHubError.staleTarget
        }
        return (id, role, connection)
    }

    /// 宛先の役。役が無い宛先（#26 より前の形）は、その種類が1人だけのときに限り種類で決める
    private func targetRole(_ target: TargetKey, in id: String) -> MemberRole? {
        if let name = target.role { return MemberRole(rawValue: name) }
        return uniqueRole(of: target.agent, in: id)
    }

    /// その種類が組に1人だけなら、その役
    private func uniqueRole(of kind: AgentKind, in id: String) -> MemberRole? {
        let found = MemberRole.allCases.filter { pairs[id]?.members[$0]?.kind == kind }
        return found.count == 1 ? found[0] : nil
    }

    /// 取り次ぎの宛先・送り主の名前を役にする。役の名前（a〜e）か、組に1人だけの種類の名前（claude・codex。前の形）
    private func roleNamed(_ name: String, in id: String) -> MemberRole? {
        if let role = MemberRole(rawValue: name) { return pairs[id]?.members[role] == nil ? nil : role }
        guard let kind = AgentKind(rawValue: name), kind == .claude || kind == .codex else { return nil }
        return uniqueRole(of: kind, in: id)
    }

    /// 画面・知らせに出す名前（同じ種類が2人以上のときだけ役を添える）
    private func displayName(_ role: MemberRole, in id: String) -> String? {
        guard let kind = pairs[id]?.members[role]?.kind else { return nil }
        return Self.displayName(kind: kind, role: role, sameKind: (pairs[id]?.members.values.filter { $0.kind == kind }.count ?? 0) > 1)
    }

    /// つなぎの呼び出しは書き込みを待つので、画面の外の処理で行い、失敗を入口の言葉に直す
    private static func run(_ body: @escaping @Sendable () throws -> Void) async throws {
        do { try await Task.detached(priority: .userInitiated, operation: body).value } catch let error as ConnectionError {
            throw hubError(error)
        }
    }

    /// つなぎの失敗を入口の言葉に直す
    private static func hubError(_ error: ConnectionError) -> PairHubError {
        switch error {
        case .staleRequest: return .staleRequest
        case .wrongAnswerKind: return .invalidAnswer
        case .notRunning: return .staleTarget
        default: return .failed(error.description)
        }
    }

    /// 取り次ぎ用: 画面の外の処理で呼び、失敗を ConnectionError のまま返す（成功は nil）。ConnectionError でない失敗は noReply とみなす（送り直さない側）
    private static func runConfirmed(_ body: @escaping @Sendable () throws -> Void) async -> ConnectionError? {
        do { try await Task.detached(priority: .userInitiated, operation: body).value; return nil }
        catch let error as ConnectionError { return error }
        catch { return .noReply }
    }

    private func storedList() -> [StoredPair] {
        order.compactMap { pairs[$0]?.stored }
    }

    /// 保存する。読めなかった一覧があるあいだは保存しない（上書きしない）
    private func persist(_ list: [StoredPair]) throws {
        if let loadError { throw PairHubError.failed(loadError) }
        do { try store.save(list) } catch { throw PairHubError.failed("保存できませんでした") }
        saveWarning = nil
    }

    /// 起動し終えた。途中で切れていなければ「つながっている」にする
    private func markConnected(id: String, role: MemberRole, generation: Int) {
        guard pairs[id]?.members[role]?.generation == generation, pairs[id]?.members[role]?.state == .connecting else { return }
        pairs[id]?.members[role]?.state = .connected
        startPingIfReady(id)
    }

    private func useManualApproval(id: String, role: MemberRole, generation: Int) -> Bool {
        guard let pair = pairs[id], !pair.closed, pair.members[role]?.generation == generation,
              pair.members[role]?.state == .connecting else { return false }
        pairs[id]?.delegationUnavailable.insert(role)
        pairs[id]?.members[role]?.access = .ask
        return true
    }

    private func markDelegationAvailable(id: String, role: MemberRole, generation: Int) {
        guard let pair = pairs[id], !pair.closed, pair.members[role]?.generation == generation,
              pair.members[role]?.state == .connected || pair.members[role]?.state == .connecting else { return }
        pairs[id]?.members[role]?.canDelegate = true
    }

    private func markFailed(id: String, role: MemberRole, generation: Int, reason: String) {
        guard pairs[id]?.members[role]?.generation == generation else { return }
        if pairs[id]?.members[role]?.access == .delegated {
            pairs[id]?.delegationUnavailable.insert(role)
        }
        pairs[id]?.members[role]?.state = .failed(reason)
        // 起動できなかった人がいれば、ping・pong はしない（状態の行で分かる）
        pairs[id]?.pingRequested = false
    }

    // MARK: - 開いたときの ping・pong（#16）

    /// a に頼む文（#26 で役の名前に）。a が notify.sh で b に ping を送り、b が notify.sh で a に pong を返す（両方向の取り次ぎを本物の道で確かめる）。
    /// 頭に「[状況]」は付けない（[状況] には返事も notify.sh も要らないと伝えてあるため）
    static func pingRequest(token: String, partnerName: String) -> String {
        let partner = MemberRole.b.rawValue, me = MemberRole.a.rawValue
        return """
        [Agent Dashboard: つながりの確かめ] 相方の \(partnerName) とのつながりを確かめます。次の1行だけをそのまま実行し、ほかの作業や返事はしないでください。
        bash ~/.claude/agent-dashboard/scripts/notify.sh \(partner) 'ping \(token): これはつながりの確かめです。次の1行だけをそのまま実行し、ほかの作業や返事はしないでください。 bash ~/.claude/agent-dashboard/scripts/notify.sh \(me) "pong \(token)"'
        """
    }

    /// 2人ともつながったら始める（1回の開きにつき1回）
    private func startPingIfReady(_ id: String) {
        guard let runtime = pairs[id], runtime.pingRequested, !runtime.closed,
              runtime.members.values.allSatisfy({ $0.state == .connected }) else { return }
        pairs[id]?.pingRequested = false
        let token = String(UUID().uuidString.prefix(8)).lowercased()
        pairs[id]?.pingToken = token
        Task { await self.pingStart(id: id, token: token) }
    }

    private func pingStart(id: String, token: String) async {
        let deadline = ContinuousClock.now + factory.pingTimeout
        let aName = displayName(.a, in: id) ?? "相方", bName = displayName(.b, in: id) ?? "相方"
        // a が空くまで待つ（ユーザーさんがすぐ送ったときなど）。取り次ぎと同じく、作業中・答え待ちには送らない
        while pairs[id]?.pingToken == token, let member = pairs[id]?.members[.a],
              member.status == .running || member.status == .waiting || !member.pending.isEmpty {
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard pairs[id]?.pingToken == token, let member = pairs[id]?.members[.a], let connection = member.connection,
              member.state == .connected, member.status != .running, member.status != .waiting, member.pending.isEmpty else {
            pingFinish(id: id, token: token, ok: false, reason: "\(aName) が空かなかったので、確かめられませんでした")
            return
        }
        let generation = member.generation
        let text = Self.pingRequest(token: token, partnerName: bName)
        let before = markRunning(id: id, role: .a, generation: generation)
        let entry = addScreen(id, .a, mark: "›", "[つながりの確かめ] \(bName) への ping を頼みました（印 \(token)）", pending: true)
        let error = await Self.runConfirmed({ try connection.sendConfirmed(text) })
        guard pairs[id] != nil else { return }
        switch error {
        case .writeFailed?, .notRunning?, .rejected?:
            // 届いていない
            restoreStatus(id: id, role: .a, generation: generation, to: before)
            removeScreen(id, .a, entry: entry)
            pingFinish(id: id, token: token, ok: false, reason: "\(aName) に頼めませんでした")
            return
        default:
            // 送れた・届いたか分からない（Claude の stream-json には受け付けの返事が無い）
            settleScreen(id, .a, entry: entry)
        }
        try? await Task.sleep(until: deadline)
        let seconds = Int(factory.pingTimeout.components.seconds)
        pingFinish(id: id, token: token, ok: false, reason: "\(seconds) 秒たっても pong が届きませんでした")
    }

    /// つながりの確かめの返事の形（文の全体が「pong <16進の8文字>」。前後の空白は除く）で、b から a への文なら、相方に届けずに outbox から消す。
    /// 今待っている印なら ✓ を出す。期限のあと・開き直したあと・アプリを開き直したあとの返事も、印を覚えていなくても形で見分けて届けない
    /// （#17 必須2・再確認の必須）。印を含む普通の伝言は、形が違うのでそのまま届ける（#17 必須1）
    private func consumePong(id: String, item: RelayItem) -> Bool {
        guard item.from == .b, item.to == .a, pairs[id] != nil else { return false }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPong(text) else { return false }
        try? FileManager.default.removeItem(at: item.url)
        if let token = pairs[id]?.pingToken, text == "pong \(token)" {
            pingFinish(id: id, token: token, ok: true, reason: "")
        }
        return true
    }

    /// 「pong 」のあとに、印（UUID の頭の8文字を小文字にしたもの）の形が続くか
    static func isPong(_ text: String) -> Bool {
        guard text.hasPrefix("pong ") else { return false }
        let token = text.dropFirst("pong ".count)
        return token.count == 8 && token.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// 結果を2人の画面の末尾に1行で出す（同じ印で2回は出さない）
    private func pingFinish(id: String, token: String, ok: Bool, reason: String) {
        guard pairs[id]?.pingToken == token else { return }
        pairs[id]?.pingToken = nil
        let aName = displayName(.a, in: id) ?? "a", bName = displayName(.b, in: id) ?? "b"
        let line = ok ? "つながりの確かめ: \(aName) → \(bName)（ping）・\(bName) → \(aName)（pong）が届きました"
                      : "つながりの確かめ: \(reason)"
        for role in MemberRole.allCases { addScreen(id, role, mark: ok ? "✓" : "✗", line) }
    }

    /// 知らせを組の様子に入れる。世代が違う（つなぎ直した前の）知らせは捨てる
    private func apply(id: String, role: MemberRole, generation: Int, event: ConnectionEvent) {
        guard var member = pairs[id]?.members[role], member.generation == generation else { return }
        let kind = member.kind
        var becameIdle = false
        // 子から何か届いたら、使っている印にする（見回りのあいだに始まって終わった番でも、すぐ閉じないように）
        if case .ended = event {} else { pairs[id]?.lastBusy = .now }
        switch event {
        case .started(let sessionId, let version, _):
            member.conversation = sessionId
            // 役のところに記録する。Claude＋Codex の組なら、前の形の欄（claudeSession・codexThread）にも入れる（#26）
            // pairs を書き換えている途中に pairs を読まないよう、先に決める（Swift 6.4 の排他アクセスの検査で止まった）
            let legacy = uniqueRole(of: kind, in: id) == role
            pairs[id]?.stored.record(role: role, conversation: sessionId, version: version, legacy: legacy)
            do { try persist(storedList()) } catch {
                saveWarning = "会話の ID を保存できませんでした（アプリを閉じたあと、今回の会話を再開できないかもしれません）"
            }
        case .status(let status):
            becameIdle = member.status == .running && status == .idle
            member.status = status
        case .message(let message):
            appendMessage(id, PairMessage(source: kind, from: .agent(kind), to: .user, text: message.text,
                                                   date: message.date ?? Date(),
                                                   images: message.images.map { PairImage(path: $0.path, caption: $0.prompt) },
                                                   fromRole: role.rawValue))
            addScreen(id, role, mark: kind == .claude ? "⏺" : "•", Self.withImages(message.text, count: message.images.count))
        case .tool(let tool):
            if let runtime = pairs[id], runtime.stored.useEditor == true, !tool.filePaths.isEmpty {
                let folder = URL(fileURLWithPath: runtime.stored.folder)
                var recent = runtime.recentFiles
                for raw in tool.filePaths.prefix(30).reversed() {
                    guard let path = WorkspaceFile.activityPath(raw, folder: folder) else { continue }
                    recent.removeAll { $0 == path }
                    recent.insert(path, at: 0)
                }
                pairs[id]?.recentFiles = Array(recent.prefix(30))
            }
            // Claude は「Bash(命令)」、Codex は「Ran 命令」の形（それぞれの端末の見た目に寄せる）
            let line = kind == .claude ? tool.name + (tool.detail.map { "(\($0))" } ?? "")
                                       : tool.name + (tool.detail.map { " " + $0 } ?? "")
            addScreen(id, role, mark: kind == .claude ? "⏺" : "•", line)
        case .request(let request) where factory.autoDenyUnallowable && Self.isDenyOnly(request) && member.connection != nil:
            // 拒否しか押せない確認は、持ち主に回さずアプリが拒否する（#130）。送るのは1回だけ（送り直さない）。結果は画面の末尾に出す
            let requestId = request.id, connection = member.connection!
            Task.detached(priority: .userInitiated) { [weak self] in
                let ok = (try? connection.deny(requestId: requestId, generation: generation, reason: DirectSource.autoDenyReason)) != nil
                await self?.autoDenied(id: id, role: role, generation: generation, ok: ok)
            }
        case .request(let request):
            // 読むだけと分かる許可の求めは、持ち主に回さずアプリが許可する（PermissionTriage）。
            // 許可を送るのは1回だけ（失敗しても送り直さない。届いたか分からないため）。結果は画面の末尾に出す
            if member.access == nil, factory.autoAllowReadOnly, case .permission(let tool, let command, let cwd, _) = request.kind,
               let folder = pairs[id]?.stored.folder, let connection = member.connection,
               case .autoAllow(let reason) = PermissionTriage.classify(tool: tool, command: command, cwd: cwd,
                                                                       allowable: request.allowable, folder: folder,
                                                                       cwdMayHaveMoved: member.cwdMayHaveMoved) {
                // 画面に出すのは決まった文だけ（命令・場所の生の文は入れない。AGENTS.md 10）
                let requestId = request.id, label = tool == "Read" ? "ファイルの読み取り" : "命令"
                Task.detached(priority: .userInitiated) { [weak self] in
                    let ok = (try? connection.decide(requestId: requestId, generation: generation, allow: true)) != nil
                    await self?.autoAllowed(id: id, role: role, generation: generation, ok: ok, reason: reason, label: label)
                }
            } else {
                member.pending.append(request)
                member.pendingDates[request.id] = Date()
                if let folder = pairs[id]?.stored.folder {
                    pairs[id]?.members[role] = member
                    if ruleAllow(id: id, role: role, request: request, folder: folder)
                        || planAllow(id: id, role: role, request: request, folder: folder) {
                        member = pairs[id]?.members[role] ?? member
                        break
                    }
                }
                // 持ち主に回したものは、AI に説明してもらう。許可してよい範囲のものは、AI が許可を送ることもある
                if member.access == nil, let judge = factory.judge, case .permission(let tool, let command, let cwd, let detail) = request.kind,
                   let folder = pairs[id]?.stored.folder {
                    let verdict = PermissionTriage.classify(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                            folder: folder, cwdMayHaveMoved: member.cwdMayHaveMoved)
                    if case .human(let reason, _) = verdict {
                        let mayAllow = PermissionTriage.aiMayAllow(tool: tool, command: command, cwd: cwd, allowable: request.allowable,
                                                                   folder: folder, cwdMayHaveMoved: member.cwdMayHaveMoved)
                        let input = PermissionJudge.Input(tool: tool, target: command, change: request.change, detail: detail, cwd: cwd,
                                                          folder: folder, mayAllow: mayAllow, ruleReason: reason,
                                                          claudeConfigDir: pairs[id]?.judgeAccountFolder)
                        member.advice[request.id] = PermissionAdvice(state: .judging)
                        if input.effectiveMayAllow { member.judging.insert(request.id) }
                        let requestId = request.id
                        Task.detached(priority: .utility) { [weak self] in
                            // 順番が来るまでに、持ち主が答えた・閉じた・開き直したものは、claude を起動しない
                            let answer = await judge.judge(input) { [weak self] in
                                await self?.awaitsJudgment(id: id, role: role, generation: generation, requestId: requestId) ?? false
                            }
                            await self?.judged(id: id, role: role, generation: generation, requestId: requestId, answer: answer)
                        }
                    }
                }
            }
        case .requestResolved(let requestId, _):
            member.pending.removeAll { $0.id == requestId }
            member.pendingDates[requestId] = nil
            member.advice[requestId] = nil
            member.judging.remove(requestId)
        case .usage(let usage):
            if let percent = usage.contextPercent { member.contextPercent = percent }
            // 使用率は % で届く（Claude は ClaudeConnection で unifiedWindows の 0〜1 を 100 倍、Codex は usedPercent）
            switch usage.window {
            case "five_hour": member.fiveHour = usage.utilization ?? member.fiveHour
            case "seven_day": member.sevenDay = usage.utilization ?? member.sevenDay
            default: break
            }
        case .turnFinished:
            break
        case .unsupportedModel(let replacement, let ping):
            if let replacement {
                member.replacementModel = replacement
                addScreen(id, role, mark: "↻", "このアカウントで使えないモデルのため、この接続では「\(replacement)」に切り替えました。通常の伝言は再送しません。")
            } else {
                addScreen(id, role, mark: "!", "このアカウントでは指定のモデルを使えません。別のモデルを選んでください。")
            }
            if let ping, pairs[id]?.pingToken == ping, role == .a || role == .b {
                if replacement != nil {
                    let token = String(UUID().uuidString.prefix(8)).lowercased()
                    pairs[id]?.pingToken = token
                    Task { await self.pingStart(id: id, token: token) }
                } else {
                    pingFinish(id: id, token: ping, ok: false, reason: "使えるモデルを確認できませんでした")
                }
            }
        case .models(let names):
            member.models = names
        case .ended(let reason):
            if member.access == .delegated && pairs[id]?.closed == false {
                pairs[id]?.delegationUnavailable.insert(role)
            }
            member.connection = nil
            member.pending.removeAll()
            member.pendingDates.removeAll()
            member.advice.removeAll()
            member.judging.removeAll()
            switch member.state {
            case .connected, .connecting: member.state = .disconnected(reason)
            default: break
            }
        }
        pairs[id]?.members[role] = member
        if case .started = event, member.connection is CodexConnection {
            markConnected(id: id, role: role, generation: generation)
        }
        if becameIdle { noticeIdle(id: id, role: role) }
    }

    /// アプリが拒否するときに相手に返す、決まった理由（#130）
    public static let autoDenyReason = "Agent Dashboard ではこの確認の中身を画面に出して確かめられない形なので、アプリが自動で拒否しました。"
        + "作業フォルダの中でできる、別の形で進めてください。"

    /// 拒否しか押せない「実行してよいか」か
    static func isDenyOnly(_ request: ConnectionRequest) -> Bool {
        if case .permission = request.kind { return !request.allowable }
        return false
    }

    /// アプリが拒否した結果を、画面の末尾に1行で出す。開き直したあと（世代ちがい）は出さない
    private func autoDenied(id: String, role: MemberRole, generation: Int, ok: Bool) {
        guard pairs[id]?.members[role]?.generation == generation else { return }
        _ = addScreen(id, role, mark: "✗", ok ? "許可できない形の確認を自動で拒否しました" : "許可できない形の確認の自動の拒否を送れませんでした")
    }

    /// アプリが許可した結果を、画面の末尾に1行で出す。開き直したあと（世代ちがい）は出さない
    private func autoAllowed(id: String, role: MemberRole, generation: Int, ok: Bool, reason: String, label: String) {
        guard pairs[id]?.members[role]?.generation == generation else { return }
        _ = addScreen(id, role, mark: ok ? "✓" : "✗",
                      ok ? "\(label)を自動で許可しました（\(reason)）" : "\(label)の自動の許可を送れませんでした")
    }

    /// AI の答えが届いた。説明を入れ、許可してよいと答えたもので、まだ持ち主が答えていなければ、許可を1回だけ送る（送り直さない）
    /// まだ AI に見てもらう意味があるか（同じつなぎで、持ち主に回したまま答えが出ていない）
    private func awaitsJudgment(id: String, role: MemberRole, generation: Int, requestId: String) -> Bool {
        guard let runtime = pairs[id], !runtime.closed, let member = runtime.members[role], member.generation == generation else { return false }
        return member.pending.contains { $0.id == requestId } && member.advice[requestId]?.state == .judging
    }

    private func judged(id: String, role: MemberRole, generation: Int, requestId: String, answer: PermissionJudge.Answer?) {
        // 待つあいだに、閉じた・開き直した・答えた・取り消されたことがある（AGENTS.md 1・2）
        guard var member = pairs[id]?.members[role], member.generation == generation,
              let request = member.pending.first(where: { $0.id == requestId }),
              case .permission(let tool, let command, let cwd, _) = request.kind,
              let folder = pairs[id]?.stored.folder else { return }
        // 待つあいだに、ほかの命令の許可で場所が変わったかもしれない。今の様子で範囲を確かめ直す（PR #100 の指摘）
        let mayStillAllow = member.judging.remove(requestId) != nil
            && PermissionTriage.aiMayAllow(tool: tool, command: command, cwd: cwd, allowable: request.allowable, folder: folder,
                                           cwdMayHaveMoved: member.cwdMayHaveMoved)
        member.advice[requestId] = answer?.advice ?? PermissionAdvice(state: .failed)
        if mayStillAllow, let category = answer?.allow, let connection = member.connection, member.state == .connected {
            // 読むだけと言い切れない Bash を許可するので、このあとは場所が変わったかもしれないとみなす（持ち主の許可と同じ）
            if tool == "Bash" { member.cwdMayHaveMoved = true }
            pairs[id]?.members[role] = member
            let label = tool == "Write" || tool == "Edit" ? "ファイルの書き換え" : "命令"
            Task.detached(priority: .userInitiated) { [weak self] in
                let ok = (try? connection.decide(requestId: requestId, generation: generation, allow: true)) != nil
                await self?.autoAllowed(id: id, role: role, generation: generation, ok: ok,
                                        reason: "AI の判断: " + category.label, label: label)
            }
            return
        }
        pairs[id]?.members[role] = member
    }

    /// 作業中 → 待機中に変わった1回につき、そのとき作業中のほかの人にだけ知らせる。
    /// 待機中の人には送らない（新しい番を始めてしまい、知らせが行き来するため）。届けられなければ捨てる（送り直さない）
    private func noticeIdle(id: String, role: MemberRole) {
        guard let runtime = pairs[id], !runtime.closed, let name = displayName(role, in: id) else { return }
        let text = Self.idleNotice(named: name)
        for (other, member) in runtime.members where other != role && member.status == .running && member.pending.isEmpty {
            // 受け手の番は、予約するこの時点で控える。送るまでに番が変わったら捨てる（252番 必須1）
            guard let connection = member.connection, let turn = connection.noticeTurn() else { continue }
            Task.detached(priority: .utility) { try? connection.sendNotice(text, turn: turn) }
        }
    }
}
