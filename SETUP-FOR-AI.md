# Agent Dashboard の初期設定（AI 向けの手順書）

この手順書の読み手は、Agent Dashboard を入れる Mac で動いている AI（Claude Code など）。ユーザーさんから「`SETUP-FOR-AI.md` を読んで初期設定して」と頼まれたら、このリポジトリの写しの一番上（このファイルがあるフォルダ）で、1 から順に進める。最後に「報告の形」のとおりにユーザーさんへ報告する。

## 守ること（どの手順でも）

- **ログインは AI がしない。** ユーザーさん本人に、ターミナルで `claude`（起動してログイン）・`codex login` をしてもらう。
- **認証情報は読まない・出さない。** `~/.claude/.credentials*`・`~/.codex/auth.json`・キーチェーンなどは開かない。ログインの確かめは、終了コードだけを見て、出力は捨てる（出力にアカウントの情報が出ることがある）。
- **本物の Claude・Codex を動かす試し**（利用枠を使う。例: `dashboard-dump --claude-probe`・`--codex-probe`・`--relay-real-probe`・`--image-real-probe`）は、**ユーザーさんに聞いてから**。この手順書の中では動かさない。
- **すでにある `~/.claude/agent-dashboard/scripts/` のファイルを、控えを取らずに上書きしない。** 置くのは `scripts/setup.sh` に任せる（違う中身なら、日時付きの控えを作ってから置く）。
- **この手順書の外の設定は変えない。** `~/.claude/CLAUDE.md`・`~/.codex/AGENTS.md`・`~/.claude/settings.json` などに書き足さない。2人への「相方への送り方」は、アプリが起動時に渡す。
- 足りないものを AI が勝手に入れない（`brew install` など）。何が足りないかをユーザーさんに伝え、入れてもらう。

## 1. Mac が対応しているか

```sh
sw_vers -productVersion   # 14 以上
uname -m                  # arm64
```

どちらかが合わなければ、そこで止めて報告する（Intel の Mac・macOS 13 以下では動かない）。

## 2. 道具があるか・ログイン済みか

```sh
command -v claude codex jq python3
```

- `claude`・`codex` は、アプリと同じ場所も探す。
  - claude: `~/.local/bin/claude`・`/opt/homebrew/bin/claude`・`/usr/local/bin/claude`
  - codex: `/opt/homebrew/bin/codex`・`/usr/local/bin/codex`・`~/.local/bin/codex`
- `python3` は、作業の一言の台本（`set-task.sh`）が使う。
  - `/usr/bin/python3` しか無いときは、先に `xcode-select -p` を見る。
  - `xcode-select -p` が失敗するなら、コマンドラインツールが無い。このときの `/usr/bin/python3` は、動かすと「入れる画面」を出すだけのことがある。動かさずに、ユーザーさんに `xcode-select --install` をしてもらう。
- 足りないものは、ユーザーさんに入れてもらう（守ることのとおり）。

ログインの確かめ（出力は捨て、終了コードだけを見る）:

```sh
claude auth status >/dev/null 2>&1; echo "claude: $?"
codex login status >/dev/null 2>&1; echo "codex: $?"
```

- `claude`・`codex` が PATH に無く、上の場所にだけあるときは、見つけた場所のもので動かす（例: `~/.local/bin/claude auth status`）。
- 0 ならログイン済み。
- 0 以外なら、ユーザーさんにターミナルで `claude`（起動してログイン）・`codex login` をしてもらい、済んだら同じ確かめをもう一度する。

## 3. `scripts/setup.sh` を動かす

```sh
scripts/setup.sh                          # swift があれば、ここでアプリを組み立てて置く
scripts/setup.sh --app-zip <zip の場所>   # 組み立て済みの zip を渡されたとき
```

すること:

- 要るもの（macOS 14 以上・arm64・claude・codex・jq・python3、組み立てるなら swift）を確かめる。足りなければ、何も変えずに止める。
- `scripts/agent-scripts/` の `notify.sh`・`set-task.sh` を `~/.claude/agent-dashboard/scripts/` に置く。
  - 同じ中身なら何もしない。
  - 違う中身なら、`<名前>.YYYYMMDD-HHMMSS.bak` の控えを作ってから置く。
  - 置き先がリンク（別の場所で管理している）なら、リンクもリンク先も書き換えない。
- アプリを `/Applications/Agent Dashboard.app` に置き、quarantine（ネットから来た印）を外す。
- 最後に「したこと・そのままにしたこと・足りないもの」の一覧を出す。この一覧を、報告にそのまま使う。

何度動かしても同じ結果になる。終了コードごとにすること:

| 終了コード | 意味 | すること |
| --- | --- | --- |
| 0 | すべて済んだ | 4 に進む |
| 1 | 足りないものがある（何も変えていない） | 一覧の「足りないもの」をユーザーさんに伝え、入れてもらってから流し直す |
| 2 | 引数の誤り（何も変えていない） | 使い方を見て、正しい引数で流し直す |
| 3 | アプリがすでにある（台本は置いた） | 置き換えてよいかユーザーさんに聞く。よければ `--replace-app` を付けて流し直す |
| 4 | アプリが動いている（台本は置いた） | ユーザーさんにアプリを閉じてもらってから、流し直す（AI が閉じない） |
| 5 | アプリの組み立て・展開・配置に失敗（台本は置いた。前の版のアプリは残している） | 出力をユーザーさんに伝える |
| 6 | 置き先の台本がリンクで、中身が違うので置かなかった（ほかは済んだ） | リンクとリンク先は触っていない。リンク先を新しい中身にするか、ユーザーさんに聞く（AI がリンク先を書き換えない） |

前の置き場所 `~/.claude/cmux/scripts/` について:

- 台本の置き場所は `~/.claude/agent-dashboard/scripts/` に変わった。前の `~/.claude/cmux/scripts/` は、アプリも `setup.sh` も読まず、消しもしない（ユーザーさんのほかの使い方を壊さないため）。要らなければユーザーさんが消す。

## 4. アプリを開いて、直接の組を1つ作る（ユーザーさんに案内する）

AI は画面を操作しない。次の手順をユーザーさんに伝える。画面の言葉は、作った時点のもの（変わることがある）。

1. `/Applications/Agent Dashboard.app` を開く。開けないときは、Finder で右クリック →「開く」。
2. 一覧の見出し「ワークスペース」の横の「＋」（直接の組を作る）を押す。
3. 「組の名前」を入れ、「フォルダを選ぶ」で、2人に作業させるフォルダを選ぶ。
4. 「作成」を押す。Claude と Codex がつながれば、組の行に2人が出る。

## 報告の形

最後にユーザーさんへ、次の4つを報告する。

- **できたこと**: setup.sh の「したこと」、ログインの確かめの結果（0 かどうかだけ）
- **そのままにしたこと**: setup.sh の「そのままにしたこと」。控えを作ったなら、その場所
- **ユーザーさんにしてもらうこと**: 足りないもの・ログイン・アプリの置き換えの判断・アプリを開いて組を作る案内
- **確かめていないこと**: 例えば、Finder から開いたときに、Claude・Codex が中で使う道具（git など）が見つかるか
