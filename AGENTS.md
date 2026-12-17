# AGENTS.md

Agent Dashboard（macOS）のリポジトリで作業する AI・レビューする AI 向けの決まり。使い方は `README.md`、別の Mac への入れ方は `SETUP-FOR-AI.md`。

## 置き場所

- `Sources/DashboardCore/`: データと操作（直接のワークスペース・取り次ぎ・issue の読み取りなど）。画面を持たない
- `Sources/AgentDashboardMac/`: 画面（SwiftUI）
- `Sources/dashboard-dump/`: 試し用の命令（`--*-probe`）
- `scripts/`: 組み立て（`build-app.sh`）・初期設定（`setup.sh`）・代わりの子（`mock-claude.py`・`mock-codex.py`・`mock-gh.py`）・子が使う台本（`agent-scripts/`）

## 試しの流し方

組み立てと、本物を使わない試し（利用枠を使わない）:

```sh
swift build
git diff --check
.build/debug/dashboard-dump --hub-mock-probe "$PWD/scripts/mock-claude.py" "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --claude-mock-probe "$PWD/scripts/mock-claude.py"
.build/debug/dashboard-dump --codex-mock-probe "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --feedback-mock-probe "$PWD/scripts/mock-gh.py"
.build/debug/dashboard-dump --issues-parse-probe
.build/debug/dashboard-dump --triage-probe
.build/debug/dashboard-dump --judge-probe "$PWD/scripts/mock-claude.py" "$PWD/scripts/mock-codex.py"
.build/debug/dashboard-dump --issues-mock-probe "$PWD/scripts/mock-gh.py"
.build/debug/dashboard-dump --onboarding-probe
.build/debug/dashboard-dump --app-update-probe
.build/debug/dashboard-dump --changes-parse-probe --changes-probe
.build/debug/dashboard-dump --commit-graph-probe
.build/debug/dashboard-dump --progress-feel-probe
.build/debug/dashboard-dump --effort-probe "$PWD/scripts/agent-scripts/tag.sh"
.build/debug/dashboard-dump --roadmap-probe "$PWD/scripts/agent-scripts/roadmap.sh"
.build/debug/dashboard-dump --projects-probe
.build/debug/dashboard-dump --news-probe "$PWD/scripts/mock-claude.py"
.build/debug/dashboard-dump --mention-tasks-probe "$PWD/scripts/mock-claude.py"
.build/debug/dashboard-dump --accounts-mock-probe "$PWD/scripts/mock-claude.py" "$PWD/scripts/mock-codex.py"
```

- 本物の Claude・Codex を動かす試し（`--claude-probe`・`--codex-probe`・`--relay-real-probe`・`--image-real-probe`・`--partner-real-probe`）は利用枠を使うので、ユーザーさんに聞いてから動かす。
- 文書だけの変更なら `swift build` と `git diff --check` でよい。

## Code Review Rules

このリポジトリのレビューで、くり返し出た指摘の形。変更がこれに当たらないかを見る。

1. **古いものを今のものとして扱わない。**
   - 直接のワークスペースは、開き直すたびにつなぎの世代が変わる。会話の ID（Claude の session_id・Codex の threadId）は、保存した会話で再開するので、開き直しても同じことがある（正しい動き）。
   - 送る・答える・止める前に、今のつなぎの世代と合っているか、送る先の会話の ID も今のものと同じかを確かめているか。前のつなぎから遅れて届いた知らせを、今の状態に入れていないか。
2. **`await` のあとで確かめ直す。** actor の中で `await` を挟むと、そのあいだに組が閉じた・外された・開き直されたことがある。`await` のあとに状態を書く前に、組がまだあるか・世代が同じかを確かめているか。
3. **届いたか分からない送信を送り直さない。** 書き始めたあとの失敗・受け付けの返事が無いときは、届いたかもしれない。同じ文を二度送る形になっていないか（取り次ぎは `outbox/sending/` から `outbox/failed/` に移し、送り直さない）。届いていないと分かるとき（書く前に止まった・断られた）だけ、元に戻す。
4. **子の終わりを待つ。** つなぎ直すときは、前の子が終わってから起動する（会話を握ったままだと続きから開けない）。止めた子の終わりを待たずに次を起動していないか。
5. **MainActor を止めない。** 子・gh・ファイルを待つ処理を画面の処理で直接呼んでいないか（`Task.detached` などで画面の外で待つ）。
6. **本物の形に頼る変更は、ふりの試しも直す。** Claude・Codex・gh の出力の形に頼る変更は、`scripts/mock-*.py` と `dashboard-dump` の試しを、同じ形に合わせて足しているか。
7. **試しの比べ方。** 試しが、期待する値を直接比べているか（「落ちなかった」だけで合格にしていないか）。件数・順番・文の形を確かめているか。
8. **個人の値を入れない。** 家のパス・メール・マシン名・トークン・会社名などを、コード・試し・文書・コミットに入れていないか。
9. **課金の道を足さない。** API キーなど、ログイン済みの CLI の利用枠の外で料金がかかる道を足していないか。
10. **画面の文。** 画面に出す文は、送る本文・gh の出力・エラーの生の文を含まない、決まった文になっているか。
    - 例外: 持ち主が外へ送ることを OK する画面（計画のリマインドの下書きなど）は、OK の前に送る文をそのまま見せてよい（持ち主が 2026-12-17 に決めた）。見せる文は `Text(verbatim:)` で出す。
    - 例外: ニュースの画面（`NewsSheet`）は、記事の題・冒頭・AI の日本語の要約をそのまま見せてよい（持ち主が 2026-12-17 に決めた）。`Text(verbatim:)` で出し、リンクは https だけ開く。
    - 例外: 自分宛てのタスクの画面（`MentionTasksSheet`）は、AI が Slack・Notion のメンションからまとめた題・中身・メンションした人の名前をそのまま見せてよい（持ち主が 2026-12-17 に決めた）。`Text(verbatim:)` で出し、リンクは https だけ開く。

専用のセキュリティのレビューは、通常の `@codex review` とは別の呼び出し。見方は `SECURITY.md` に書く。
