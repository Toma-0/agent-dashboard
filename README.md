# Agent Dashboard (macOS)

Claude Code と Codex を2人1組で動かし、様子を一覧で見て、送る・答える・許可／拒否をするための、自分用のアプリ。配布はしない。API キーは使わず、それぞれの CLI に自分のアカウントでログインした状態で使う。

## 2つの使い方

- **cmux の組**: cmux のワークスペースに Claude と Codex がいるとき、その画面を読み、cmux 経由で送る（今までの使い方）
- **直接の組**: アプリが Claude（`claude -p --input-format stream-json …`）と Codex（`codex app-server --listen stdio://`）を子として動かす。cmux が無くても使える
  - 本物の Codex には `-c mcp_servers.node_repl.enabled=false --disable plugins` を足す（子のメモリを空けるため。設定の MCP サーバー node_repl とプラグインを起動しない。プラグインのスキル・道具は使えない。`DirectSource.liveCodexArgs`）

## 別の Mac に入れる手順

AI に任せるなら、その Mac の Claude Code などに「`SETUP-FOR-AI.md` を読んで初期設定して」と渡す（確かめ・`scripts/setup.sh`・案内まで進めて報告する）。

自分で進めるなら、組み立て済みの zip（2）をその Mac で開く（3）だけでよい。アプリの「準備」の画面（初めて開いたとき・必須のものがそろうまでは、起動のたびに出る。下の「準備」でいつでも開ける）が、1 の表の claude・codex（ログインしているかも）・jq・python3・台本・gh・cmux を確かめ、足りないものの入れ方とコマンドを出す。台本（`notify.sh`・`set-task.sh`・`board.sh`）は、zip の中のアプリに入っているので、画面の「台本を置く」で `~/.claude/cmux/scripts/` に置ける（`scripts/setup.sh` と同じ決まり: 同じ中身なら何もしない・違えば日時付きの控えを作ってから置く・リンクなら触らない）。

### 1. その Mac に要るもの

| もの | 確かめ方 | 備考 |
| --- | --- | --- |
| macOS 14 以上・Apple シリコン | `sw_vers -productVersion`・`uname -m` が `arm64` | 組み立ては arm64 だけ。Intel の Mac では動かない（未確認） |
| Claude Code（ログイン済み） | `claude --version` | 探す場所: `~/.local/bin/claude`・`/opt/homebrew/bin/claude`・`/usr/local/bin/claude`・PATH |
| Codex CLI（ログイン済み） | `codex --version` | 探す場所: `/opt/homebrew/bin/codex`・`/usr/local/bin/codex`・`~/.local/bin/codex`・PATH |
| jq | `jq --version` | 取り次ぎ（`notify.sh`）が使う |
| `~/.claude/cmux/scripts/`（`notify.sh`・`set-task.sh`） | `scripts/setup.sh` が `scripts/agent-scripts/` から置く | 直接の組の取り次ぎ・作業内容の一言に使う。cmux の組で使う `get-surface.sh`・`instance-dir.sh` は入っていない（元の Mac から写す） |
| cmux（任意） | `/Applications/cmux.app` | cmux の組を使うときだけ |

確かめた版: Claude Code 2.1.339、Codex CLI 0.174.0（2026-12 時点、元の Mac）。版が変わると、つなぎ方が変わることがある。

### 2. アプリを組み立てる（元の Mac でも、その Mac でもよい）

```sh
scripts/build-app.sh          # → Agent Dashboard.app（その場かぎりの署名。Apple の公証はしていない）
ditto -c -k --keepParent "Agent Dashboard.app" AgentDashboard.zip   # 送るとき
```

### 3. その Mac で開く

- zip を `/Applications` などに展開する
- 公証していないので、最初は止められる。Finder で右クリック →「開く」。それでも開けないときは:
  ```sh
  xattr -dr com.apple.quarantine "/Applications/Agent Dashboard.app"
  ```
  （この手順は、別の Mac ではまだ試していない）

### アップデート

リポジトリの写しがある Mac で、`git pull` → アプリを閉じる → `scripts/setup.sh --replace-app` → アプリを開き直す。同じ手順は、アプリの「準備」の画面の「アップデートするとき」にも出す。

## 保存するもの（リポジトリの外）

- 直接の組の一覧: `~/Library/Application Support/AgentDashboard/direct-pairs.json`（ID・名前・フォルダ・役 a・b ごとの種類と会話の ID・動いた版。秘密は入れない。役の情報が無い前の形は、a が Claude・b が Codex として読む）
- 直接の組の作業用の場所: `$TMPDIR/agent-dashboard/direct-<UUID>/`（取り次ぎの `outbox/`・作業内容の `task.json`）。再起動で消えてよいもの
- 会話そのものは、Claude・Codex それぞれの記録に残る（アプリは消さない）

## 直接の組の取り次ぎ

- 子が `bash ~/.claude/cmux/scripts/notify.sh <a|b> "<文>"` を動かすと、作業用の場所の `outbox/` に1件1ファイル（`{to, from, text}`）で置かれる
- アプリは 0.7 秒ごとに、開いている組の `outbox/` を見回り、相方が「つながっている・作業中でも入力待ちでもない・答え待ちの要求が無い」ときだけ送る。送れたらファイルを消し、履歴に AI → AI の行を入れる
  - 送る文の頭に `[Claude から]`・`[Codex から]`（送り主が分からないときは `[相方から]`）を付ける。同じ種類の2人の組では `[Claude（a） から]` のように役の名前を添える
  - 宛先ごとに古い順（ファイル名の秒 → 作った時刻）に、1回の見回りで1件ずつ
  - 閉じた組は見回らない。開き直すと、残っていたファイルを新しいつなぎに送る
- 拾うのは `*.json` だけ（`.tmp` は拾わない）。宛先が a・b でない・宛先が送り主と同じ（自分宛て）・形が違う・64KB を超えるものは `outbox/failed/` に移し、警告を出す（本文は出さない）
- 送るときは、先に `outbox/sending/` に移し、移せたものだけを送って、相手の受け付けを待つ（Codex は最長 30 秒。そのあいだ、ほかの取り次ぎも待つ）。`sending/` は見回りで拾わないので、同じ文を二度は送らない
  - 受け付けた: `sending/` から消す
  - 書く前に止まった（届いていない）: `outbox/` に戻し、次の見回りで送る
  - 断られた・受け付けの返事が無い（届いたか分からない）: 送り直さずに `outbox/failed/` に移し、警告を出す
  - 組を開いたとき（アプリを起動して開いたときも）に `sending/` に残っている文は、届いたか分からないので、送り直さずに `outbox/failed/` に移す
- 2人には起動時に、相方への送り方の決まり（`DirectSource.partnerInstructions`。cmux の組と同じ台本。宛先は役の名前 `a`・`b` で、同じ種類の2人でも分けられる。`notify.sh`・`set-task.sh` は種類の名前 `claude`・`codex` も受け付ける）を渡す。Claude は `--append-system-prompt`、Codex は `developerInstructions`
- 本物の Claude には `--allowedTools "Bash(bash ~/.claude/cmux/scripts/notify.sh:*)" "Bash(bash ~/.claude/cmux/scripts/set-task.sh:*)"` を渡し、この2つを許可なしで動かせるようにしている（`DirectSource.Factory.live`。`--relay-real-probe` にも同じ指定がある）

## 使っていない直接の組を止める

- 開いている直接の組で、2人とも「作業中でも入力待ちでもない・答え待ちの要求が無い・起動中でない」（取り次ぎの途中・つながりの確かめの途中も除く）時間が 30 分続くと、アプリが2人の子を止める（子のメモリを空けるため。`DirectSource.Factory.idleClose`）
- 止めたときは、2人の画面の末尾に `⏸ 使っていない時間が30 分続いたので…` の1行を出す。状態は「切断」になり、「つなぎ直す」で開き直すと、保存した会話の ID で続きから再開する
- 止めているあいだは、閉じた組と同じく `outbox/` と作業表の見回りをしない（残ったファイルは開き直したときに送る）

## 試し（開発用）

```sh
swift build
.build/debug/dashboard-dump --hub-mock-probe "$PWD/scripts/mock-claude.py" "$PWD/scripts/mock-codex.py"   # 本物を使わない
.build/debug/dashboard-dump --claude-mock-probe "$PWD/scripts/mock-claude.py"
.build/debug/dashboard-dump --codex-mock-probe "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --hub-dump        # 本物の cmux を読むだけ
.build/debug/dashboard-dump --onboarding-probe   # 準備の画面の、台本の確かめと配置（一時フォルダだけを使う）
```

`--claude-probe`・`--codex-probe`・`--relay-real-probe`（本物の子が `notify.sh` を動かせるか）・`--image-real-probe <空のフォルダ>`（Codex が生成した画像を、直接の組の履歴から Claude に渡して読めるか）・`--partner-real-probe <空のフォルダ>`（`Factory.live` の形で起動し、送り方を言わずに「相方に ping とだけ伝えて」と頼んで、相方宛ての1件ができるか。`PARTNER_PROBE_ONLY=claude|codex` で片方だけ）は本物を動かし、それぞれの利用枠を少し使う。

## 未確認のこと

- Finder から開いたとき、Claude・Codex が中で使う道具（git など）が見つかるか（PATH が短い）
- 別の Mac での公証なしの開き方
