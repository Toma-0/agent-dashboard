# Agent Dashboard

**Claude Code と Codex に仕事を分けて頼み、進み具合をひとつの画面で確認できる macOS アプリです。**

たとえば、読書ノートの保存処理を Claude に実装してもらい、Codex に失敗時の動きをレビューしてもらえます。別の作業を進めている間も、左の猫で誰が作業中か分かります。

[インストール](#インストール) · [最初のワークスペース](#最初のワークスペース) · [判断待ち](#判断待ち) · [更新と再開](#更新と再開) · [リリース一覧](https://github.com/Toma-0/agent-dashboard/releases)

![会話表示。左にワークスペースと残りの利用枠、中央にClaudeの回答とSwiftのコード、下に送信先と入力欄](docs/screenshots/conversation.png)

*画面は v0.2.0 です。会話、作業名、利用率にはデモ用のデータを使っています。*

## インストール

Apple シリコン搭載の Mac と macOS 15 以降が対象です。ソースからアプリを組み立てて使います。

| 用途 | 用意するもの |
| --- | --- |
| AI に依頼する | ログイン済みの Claude Code または Codex CLI。片方だけでも使えます |
| アプリを組み立てる | Git、Swift が使える Xcode または Command Line Tools |
| 担当間の連絡と作業表 | `jq`、Python 3 |
| GitHub の PR 監視や Issue 一覧 | 認証済みの GitHub CLI（`gh`）。利用する場合のみ |

ターミナルで次のコマンドを実行します。

```sh
git clone https://github.com/Toma-0/agent-dashboard.git
cd agent-dashboard
scripts/setup.sh
open "/Applications/Agent Dashboard.app"
```

`setup.sh` は必要なツールを確認し、連絡用のスクリプトとアプリを配置します。足りないものが表示されたら、案内に沿って準備し、再度実行してください。アプリはローカル署名で、Apple の公証は受けていません。

初回は **「準備」** でログイン状態を確認します。**「公開スキルを導入（任意）」** を有効にすると、5種類の役の型に対応する計22担当の手順を、該当する担当だけに渡せます。設定はこのアプリ内で有効です。

<details>
<summary>別の Mac に移す場合・AI にセットアップを頼む場合</summary>

別の Mac で組み立てる場合は、上と同じ手順を使えます。AI に手順の確認を頼む場合は [SETUP-FOR-AI.md](SETUP-FOR-AI.md) を参照してください。

手元で組み立てたアプリを別の Mac に渡す場合は、次の手順で ZIP を作れます。

```sh
scripts/build-app.sh
ditto -c -k --keepParent "Agent Dashboard.app" AgentDashboard.zip
```

受け取った Mac で、このリポジトリの直下に ZIP を置き、`scripts/setup.sh --app-zip AgentDashboard.zip` を実行します。アプリ内の「準備」から「台本を置く」を選ぶこともできます。

</details>

## 最初のワークスペース

1. 左上の **「新しいワークスペース」** から名前と作業フォルダを指定します。
2. **「役の型」** と担当を選びます。2〜5人で組めます。全員を同じ AI にすることもできます。
3. **「既定の承認方法」** を確認します。ファイルを編集する場合は **「コードエディタを使用する」** にチェックを入れ、「作成」を押します。
4. 「全体」の入力欄で宛先を1人選び、依頼を書きます。Enter で宛先と本文を確認し、送信します。改行は Shift+Enter です。

| 役の型 | 分担の例 |
| --- | --- |
| 開発 | 要件を整理し、実装とレビューを分担する |
| 調査 | 問いを整理し、調べた内容を検証して資料と照合する |
| レビュー | 変更箇所を分析し、指摘をまとめてレビューコメントを作る |
| 修正 | PR の新着を確認し、修正・再レビュー・GitHub 操作を分担する |
| マダミス制作 | シナリオや仕掛けを作り、矛盾がないか確かめる |

### Claude と Codex に作業の進め方を伝える（任意）

まずは [5用途の依頼文集](examples/prompts.md) から、選んだ役の型に合う文を使ってみてください。毎回伝えたい確認事項があれば、下の例から必要な節を個人設定に取り込めます。

| 設定例 | 標準の保存先 | 内容 |
| --- | --- | --- |
| [Codex の作業方針](examples/codex/AGENTS.md) | `~/.codex/AGENTS.md` | 担当間の引き継ぎと5用途の確認事項 |
| [Claude Code の作業方針](examples/claude/CLAUDE.md) | `~/.claude/CLAUDE.md` | 同じ5用途の確認事項と担当専用の手順の使い方 |
| [Codex の設定例](examples/codex/config.toml) | `~/.codex/config.toml` | 考える深さの既定値と指示文の読み取り上限 |

既存の設定を控えてから、重複する項目を確認して追記してください。各例は自動で導入されません。作業方針は Dashboard での依頼に限定していますが、個人用の `config.toml` は通常の Codex にも影響します。用途は「役の型」で選び、担当や連絡先は起動時の案内に任せます。

設定の読み込み方は [Codex の AGENTS.md](https://developers.openai.com/codex/guides/agents-md/)、[Codex の設定項目](https://developers.openai.com/codex/config-reference/)、[Claude Code の CLAUDE.md](https://code.claude.com/docs/en/memory) を参照してください。

### 会話を読む

**「全体」** では、全担当の発言と自分のメッセージが時刻順に並びます。担当間の伝言は「送り主 → 宛先」で表示されます。

ひとりの回答を追うときは上部の担当名を選びます。実行記録は「実行の詳細」から確認できます。

- **猫の色と動き**　紫は Claude、水色は Codex です。作業中は走り、待機中は座ります。
- **左下の残りの利用枠**　接続中の全ワークスペースから、AI と期間ごとに最も高い使用率を採用し、残りを表示します。Claude は5時間と7日、Codex は7日です。未取得は「—」です。

## 判断待ち

左の **「判断待ち」** には、複数のワークスペースから届いた依頼が集まります。

- **ユーザーの入力待ち**　「開く」から質問を読み、選択肢や自由入力で答えます。
- **実行許可待ち**　「実行内容」を展開して操作を確認し、行ごとに「許可」か「拒否」を選びます。ここでの許可は今回の1件だけです。

<img src="docs/screenshots/inbox.png" width="640" alt="判断待ちの一覧。質問の行には開くボタン、実行許可の行には許可・拒否・開くボタンが並ぶ">

作成後も担当ごとに承認方法を変更できます。「代わりに承認」は対応している AI が操作を判断し、必要な場合は人に確認します。**フルアクセス**では、作業フォルダ外の変更やネットワーク利用も可能になります。本人確認が必要で、接続し直すと解除されます。

## 変更の確認と引き継ぎ

| やりたいこと | 操作 |
| --- | --- |
| ソースを確認・編集する | 作成時に有効にした「コードエディタ」を右上から開きます。別ウィンドウで未コミットの変更や履歴を確認できます。編集中に外部から変更されると、上書きせずに知らせます |
| 別の担当に引き継ぐ | 「作業表」→「ダウンロード」で、未完了の項目を先頭に全件を Markdown 形式で保存します |
| PR の指摘を追う | 「修正」の組で「…」→「PR 監視」から登録します。5分ごとに確認し、新着を監視担当に渡します。GitHub への書き込みは人が判断します。PR を作った AI が `watch-pr.sh` で頼むと、同じリポジトリの修正の組が1つならアプリが登録し、無い・2つ以上なら画面の上で渡し先を選べます |
| 仮想端末を確認する | 「…」→「仮想端末」から Android Emulator や iOS Simulator を選び、起動や画面取得を行います。AI が `device.sh android` / `device.sh ios` で頼むと、ほかのワークスペースが選択していない端末をアプリが選びます（空きが無ければ停止中のものを起動し、それも無ければ新しく作ります）。`device.sh release` とワークスペースを閉じたときに空きに戻り、`device.sh` で取った端末は止めます（人が選んだ端末と、ほかのワークスペースも選択中の端末は止めません） |

## 更新と再開

左下の歯車 →「アップデート」で、下の手順をアプリが行います。手元の `agent-dashboard` ディレクトリで `git pull --ff-only` と組み立てをしてから、入れ替えてよいかを聞き、アプリを閉じて入れ替え、開き直します。新しい変更があると、歯車に印が付きます。ディレクトリの場所は `scripts/setup.sh` が記録します（記録が無いときは、初回に選びます）。組み立てには Xcode のコマンドラインツール（swift）が要ります。

手で行う場合は、アプリを終了し、手元の `agent-dashboard` ディレクトリで実行します。

```sh
git pull --ff-only
scripts/setup.sh --replace-app
open "/Applications/Agent Dashboard.app"
```

既存の組を **「つなぎ直す」** と、保存済みの会話 ID があれば、その会話を再開します。作業表からは担当自身の作業中の項目と、組の未完了一覧を渡します。アプリの起動前に交わした発言は、会話画面には表示されません。

全員が待機し、判断待ちや未送信の連絡などがない状態が5分続くと、メモリを空けるため接続を閉じます。監視対象の PR が開いている間は、その組を自動停止しません。

<details>
<summary>保存先と担当間の連絡</summary>

- ワークスペースの設定と会話 ID は `~/Library/Application Support/AgentDashboard/direct-pairs.json`、作業表は同じ場所の `work-board.json` に保存します。
- 会話の記録は各 CLI が管理します。ワークスペースを一覧から外しても、各 CLI の履歴は削除しません。
- 連絡用のスクリプトは `~/.claude/agent-dashboard/scripts/` に置きます。既存の内容と異なる場合は、置き換え前に日時付きの控えを作ります。
- アプリは Claude Code の起動時に、同梱の `notify.sh`、`set-task.sh`、`board.sh`、`deliver.sh`、`plan.sh`、`tag.sh`、`watch-pr.sh`、`roadmap.sh`、`device.sh` を実行許可の対象として指定します。
- 担当は `notify.sh` に宛先の役（`a`〜`e`）と本文を渡します。アプリは組ごとの一時領域にある `outbox/` を約0.7秒ごとに確認し、受け取れる担当へ古い順に送ります。
- 送信中の伝言は `outbox/sending/` に移します。届いたか分からない伝言は自動で再送せず、`outbox/failed/` に退避します。形式が不正なものや64 KiBを超えるものも退避対象です。
- アプリから起動する Codex ではプラグインを無効にし、設定に `node_repl` があるときはそれも無効にします。通常の Codex で使えるプラグインの機能が、アプリ内では使えない場合があります。

</details>

<details>
<summary>開発者向けの動作確認</summary>

次の検査には模擬の Claude・Codex を使います。

```sh
swift build
.build/debug/dashboard-dump --hub-mock-probe "$PWD/scripts/mock-claude.py" "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --claude-mock-probe "$PWD/scripts/mock-claude.py"
.build/debug/dashboard-dump --codex-mock-probe "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --onboarding-probe
```

`--claude-probe`、`--codex-probe`、`--relay-real-probe`、`--image-real-probe`、`--partner-real-probe` は実際の AI を起動し、利用枠を消費します。画像や連携の検査には空の作業フォルダを用意してください。

</details>

## ライセンス

[MIT](LICENSE)
