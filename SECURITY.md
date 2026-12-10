# SECURITY.md

## 前提

- Agent Dashboard は、持ち主1人が自分の Mac で使うアプリ。配布はしない。
- API キーは使わない。Claude Code・Codex CLI・gh には、持ち主が自分のアカウントでログインした状態で使う。アプリは認証の情報を読まない・保存しない。

## 問題の知らせ方

- 秘密や個人の情報に関わる問題は、公開の issue に中身を書かず、持ち主に直接知らせる。
- それ以外は、アプリの「問題報告」か、このリポジトリの issue で知らせる。

## Security review guidelines

変更を、次の5つの見方で見る。

### 1. 秘密と個人の値

- トークン・キー・家のパス・メール・マシン名・会社名などを、コード・試し・文書・コミット・画面の文・記録に入れていないか。
- gh・Claude・Codex の出力やエラーの生の文を、画面の文や記録に入れていないか（トークンなどが混ざるおそれがある）。
- 取り次ぐ文の本文を、警告や記録に入れていないか。
- 認証の情報（`~/.claude/.credentials*`・`~/.codex/auth.json`・キーチェーンなど）を読む処理を足していないか。

### 2. 許可

- 本物の Claude に許可なしで動かせるのは、`notify.sh`・`set-task.sh` の2つの台本だけ（`DirectSource.Factory.live`）。広げる変更が無いか。
- 直接のワークスペースのファイル操作の許可は、引数を確かめたものだけにしているか。確かめずに許す道を足していないか。
- 「実行してよいか」の求めに、持ち主の答えなしで許可を返す道は、`PermissionTriage`（読むだけと分かるものだけ）の1つだけ。ほかの道を足していないか。
  - アプリが許可してよいのは、もともと許可できる形（`allowable`）で、次のどれかに当たるものだけ。決まった規則で決め、モデルには聞かない。
    - 作業フォルダの中の、隠しファイルでないファイルを Read で読む
    - 決まった文字だけでできた（`;`・`|`・`>`・`$`・引用符などを含まない）読むだけの命令: `git log`・`git show`・`git worktree list` など、`gh api`（書き込みの旗なし・graphql 以外）・`gh issue view` など、作業フォルダの中を読む `ls`・`cat`・`head` など
    - 旗は命令ごとの決まった一覧だけ。場所を受け取る旗（`git blame --contents=` など）・中をたどる旗（`grep -r`・`ls -R`）・ファイルから読む旗（`grep -f`）は持ち主へ。`git status`・`git ls-files`・`git diff`・`git blame`（作業ツリーを見る）は `core.fsmonitor` で外の道具を動かせるので持ち主へ。`git remote -v`（URL に入れた合言葉も出る）・区切りの `--` が入った git は持ち主へ（`--` の後ろは `--stat` の形でも場所になる）。差分を作る git の命令（show・log・shortlog）は、外の道具を止める `--no-ext-diff` と `--no-textconv` が両方あるときだけ。log・show は、設定の `log.showSignature` で署名の道具（`gpg.program`）を動かせるので `--no-show-signature` もあるときだけ。書式（`--format=`・`--pretty=`）は組み込みの名前か `%` を使った形だけで、署名の書式（`%G…`）と設定の別名は持ち主へ。中身の差分（`-p`・`git show 版`）は出させず、名前・数だけの旗（`--stat` など）か、`git show 版:場所`（作業フォルダの中の普通のファイル）だけ。gh は持ち主のログインで動くので、作業フォルダの origin のリポジトリの issue と PR の情報（`gh api repos/持ち主/名前/issues/…`・`pulls/…`（`files` を除く）、`--repo`・URL なしの `gh issue view` など）だけ。アプリの環境に `GH_REPO`・`GH_HOST` があるときは gh を自動にしない。`?` の付いた道・origin 以外の remote が gh の既定（`gh-resolved`）のときも自動にしない
    - Claude の命令は実行場所が届かないので、持ち主が読むだけと言い切れない Bash（`cd` を含むかもしれない）を許可したあとは、そのつなぎでは自動で許可しない
  - 書く・消す・送る・つなぐ命令、作業フォルダの外・隠しファイルを読むもの、規則に当てはまらないものは、すべて持ち主に回す。アプリが拒否を決めることはない。
  - 規則を広げる変更は、`--triage-probe` の試しも足しているか。

### 3. 外から来る文

- 子が `outbox/` に置く文（宛先・送り主・本文）は、信頼しない入力として扱っているか。宛先と送り主の形、本文があるか、大きさ（64KB まで）を確かめ、形が違うものは `outbox/failed/` に移しているか。
- issue・gh の返事・子の出力を、確かめずに命令やファイルの場所として使っていないか。

### 4. 子のプロセスとファイルの場所

- 子に渡す環境は、親の環境から `CMUX_` で始まるものを除き、PATH を整え、直接のワークスペースの値（`AGENT_DASHBOARD_PAIR_ID`・`AGENT_DASHBOARD_DIR`・`AGENT_DASHBOARD_AGENT`（役の名前 a・b）・`AGENT_DASHBOARD_PARTNER_KIND`（相方の種類 claude・codex））を足したもの（`LineProcess.start`）。除いた値を渡し直す変更や、秘密を足して渡す変更が無いか。
- 子の作業用の場所は、システムの一時フォルダの下の `agent-dashboard/direct-<UUID>/`。ID が UUID の形で、場所が作業用の親の直下にあるときだけ使っているか（`DirectSource.workDir`）。
- 一時フォルダでの読み書きは、取り次ぎ（`outbox/`）と作業内容（`task.json`）の一時ファイルに限っているか。ワークスペースの一覧は `~/Library/Application Support/AgentDashboard/direct-pairs.json` に保存し、秘密を入れていないか。
- ほかの場所のファイルを消す・書き換える処理を足していないか。

### 5. GitHub

- gh で行うのは、このリポジトリの issue を読むことと、持ち主が書いた問題報告・要望を作ることだけ。ほかのリポジトリへの書き込みや、設定を変える操作を足していないか。
- 公開してよいかの確かめが済んでいない情報（commit のメールなど）を、外に出す変更が無いか。
