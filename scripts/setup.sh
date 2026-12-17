#!/bin/bash
# Agent Dashboard を、この Mac に入れる（SETUP-FOR-AI.md の3番）。何度動かしても同じ結果になる。
#
# 使い方: scripts/setup.sh [--app-zip <zip の場所>] [--replace-app]
#   --app-zip <zip>  アプリを組み立てずに、渡された zip（scripts/build-app.sh で作ったアプリを ditto で固めたもの）から置く
#   --replace-app    置き先にアプリがすでにあるとき、置き換える（ユーザーさんに聞いてから付ける）
# 置き先は /Applications。試しのときだけ、環境変数 AGENT_DASHBOARD_APPS_DIR で差し替えられる。
#
# すること:
#   1. 要るもの（macOS 15 以上・Apple シリコン・claude と codex のどちらか1つ・jq・python3、組み立てるなら swift）を確かめる。
#      足りなければ、何が足りないか・どう入れるかを出して、何も変えずに止める（勝手に入れない）
#   2. scripts/agent-scripts/ の notify.sh・set-task.sh・board.sh・deliver.sh・plan.sh・tag.sh・watch-pr.sh・roadmap.sh・device.sh を ~/.claude/agent-dashboard/scripts/ に置く。
#      同じ中身なら何もしない。違う中身があれば、日時付きの控え（<名前>.YYYYMMDD-HHMMSS.bak）を作ってから置く。
#      置き先がリンクなら、リンクもリンク先も書き換えない（中身が違えば、案内だけ出す。235番 必須2）
#   3. アプリを組み立てて（または zip から）、置き先と同じフォルダに新しい一式を用意し、quarantine（ネットから来た印）を外してから入れ替える。
#      入れ替えに失敗しても、前の版は残す（235番 必須1）
#   4. アプリを置けたら、このリポジトリの写しの場所を ~/.claude/agent-dashboard/kit-path に書く（アプリの「アップデート」が使う）
# ログインの確かめはしない（SETUP-FOR-AI.md の2番で、AI が確かめる）。認証情報は読まない。
#
# 終了コード: 0 すべて済んだ / 1 足りないものがある（何も変えていない） / 2 引数の誤り（何も変えていない）
#   3 アプリがすでにある（--replace-app が無いので置き換えていない。台本は置いた）
#   4 置き先のアプリが動いている（閉じてもらってから流し直す。台本は置いた）
#   5 アプリの組み立て・展開・配置に失敗した（台本は置いた。前の版のアプリは残す）
#   6 置き先の台本がリンクで、中身が違うので置かなかった（リンクとリンク先は触らない。ほかは済んだ）
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPS_DIR="${AGENT_DASHBOARD_APPS_DIR:-/Applications}"
APP_NAME="Agent Dashboard.app"
DEST_APP="$APPS_DIR/$APP_NAME"
SCRIPTS_SRC="$KIT_DIR/scripts/agent-scripts"
SCRIPTS_DEST="$HOME/.claude/agent-dashboard/scripts"
KIT_PATH_FILE="$HOME/.claude/agent-dashboard/kit-path"   # Sources/DashboardCore/AppUpdate.swift の kitPathFile と同じ
SCRIPTS="notify.sh set-task.sh board.sh deliver.sh plan.sh tag.sh watch-pr.sh roadmap.sh device.sh"

usage() { echo "使い方: scripts/setup.sh [--app-zip <zip の場所>] [--replace-app]" >&2; }

# ---- 引数（何かを変える前に、全部確かめる）
APP_ZIP=""
REPLACE_APP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-zip)
      if [[ $# -lt 2 || "$2" == --* ]]; then usage; exit 2; fi
      APP_ZIP="$2"; shift 2 ;;
    --replace-app) REPLACE_APP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "知らない引数: $1" >&2; usage; exit 2 ;;
  esac
done
if [[ -n "$APP_ZIP" && ! -r "$APP_ZIP" ]]; then
  echo "zip が無いか、読めません: $APP_ZIP" >&2; usage; exit 2
fi

# ---- 最後の一覧（途中で止まったときも出す）
DONE=""     # したこと
KEPT=""     # そのままにしたこと
MISSING=""  # 足りないもの・ユーザーさんにしてもらうこと
done_() { DONE="$DONE  - $1"$'\n'; }
kept() { KEPT="$KEPT  - $1"$'\n'; }
missing() { MISSING="$MISSING  - $1"$'\n'; }
WORK=""     # アプリを展開する一時の場所（最後に消す）
STAGE=""    # 置き先と同じフォルダに用意する新しい一式（入れ替えに使わなければ、最後に消す）
LINKS=0     # 中身が違うので置かなかったリンクの数
report() {
  local code=$?
  [[ -z "${WORK:-}" ]] || rm -rf "$WORK"
  [[ -z "${STAGE:-}" || ! -e "$STAGE" ]] || rm -rf "$STAGE"
  echo
  echo "== setup.sh の結果（終了コード ${code}）"
  echo "したこと:"; printf '%s' "${DONE:-  - なし}"; [[ -n "$DONE" ]] || echo
  echo "そのままにしたこと:"; printf '%s' "${KEPT:-  - なし}"; [[ -n "$KEPT" ]] || echo
  echo "足りないもの・してもらうこと:"; printf '%s' "${MISSING:-  - なし}"; [[ -n "$MISSING" ]] || echo
}
trap report EXIT

# ---- 1. 要るものを確かめる（ここでは何も変えない）
clt_ok() { xcode-select -p >/dev/null 2>&1; }

# アプリと同じ順で探す（DashboardCore の knownPaths → PATH。cmux の中継 cmux-cli-shims は除く）
find_cli() {
  local name="$1"; shift
  local p
  for p in "$@"; do [[ -x "$p" ]] && { echo "$p"; return 0; }; done
  local IFS=:
  for p in $PATH; do
    [[ -n "$p" && "$p" != *cmux-cli-shims* && -x "$p/$name" ]] && { echo "$p/$name"; return 0; }
  done
  return 1
}

OS_VER="$(sw_vers -productVersion 2>/dev/null || echo 0)"
if [[ "${OS_VER%%.*}" -lt 15 ]]; then missing "macOS 15 以上が要る（今は ${OS_VER}）。macOS を更新する"; fi
if [[ "$(uname -m)" != "arm64" ]]; then missing "Apple シリコンの Mac が要る（今は $(uname -m)）。Intel の Mac では動かない"; fi
# claude と codex は、どちらか1つあればよい。両方無いときだけ止める。片方だけ無いときは、そのままにしたことに書く
HAVE_CLAUDE=0; HAVE_CODEX=0
find_cli claude "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude >/dev/null && HAVE_CLAUDE=1
find_cli codex /opt/homebrew/bin/codex /usr/local/bin/codex "$HOME/.local/bin/codex" >/dev/null && HAVE_CODEX=1
AGENTS=""
if [[ $HAVE_CLAUDE == 1 && $HAVE_CODEX == 1 ]]; then
  AGENTS="claude・codex"
elif [[ $HAVE_CLAUDE == 1 ]]; then
  AGENTS="claude"
  kept "codex は無い（任意）。Claude だけで動かせる。Codex の人を入れたいときは、ユーザーさんに Codex CLI を入れてもらう（公式の手順で）"
elif [[ $HAVE_CODEX == 1 ]]; then
  AGENTS="codex"
  kept "claude は無い（任意）。Codex だけで動かせる。AI による許可の判断（claude -p）は使わないので、許可の求めはすべて人に回る。Claude の人を入れたいときは、ユーザーさんに Claude Code を入れてもらう（公式の手順で）"
else
  missing "claude も codex も無い（どちらか1つ要る）。ユーザーさんに Claude Code か Codex CLI を入れてもらう（公式の手順で）"
fi
if ! command -v jq >/dev/null 2>&1; then missing "jq が無い（notify.sh・board.sh・deliver.sh が使う）。ユーザーさんに入れてもらう（Homebrew があれば brew install jq）"; fi
# /usr/bin/python3 は、コマンドラインツールが無いと「入れる画面」を出すだけのことがある。そのときは動かさない
PY="$(command -v python3 2>/dev/null || true)"
if [[ -z "$PY" ]]; then
  missing "python3 が無い（set-task.sh が使う）。ユーザーさんに xcode-select --install をしてもらう"
elif [[ "$PY" == /usr/bin/python3 ]] && ! clt_ok; then
  missing "python3 がコマンドラインツールの入口だけ（set-task.sh が使う）。ユーザーさんに xcode-select --install をしてもらう"
elif ! "$PY" -B -c 'import fcntl, json, tempfile' >/dev/null 2>&1; then  # -B: 確かめで python のキャッシュを書かない
  missing "python3 が動かない（${PY}）。ユーザーさんに直してもらう（コマンドラインツールの python3 なら xcode-select --install）"
fi
if [[ -z "$APP_ZIP" ]]; then
  # /usr/bin/swift も、コマンドラインツールが無いと入口だけ
  if ! command -v swift >/dev/null 2>&1 || { [[ "$(command -v swift)" == /usr/bin/swift ]] && ! clt_ok; }; then
    missing "アプリを組み立てる swift が無い。ユーザーさんに xcode-select --install をしてもらうか、組み立て済みの zip を --app-zip で渡す"
  fi
fi
for f in $SCRIPTS; do
  [[ -f "$SCRIPTS_SRC/$f" ]] || missing "リポジトリに scripts/agent-scripts/$f が無い（リポジトリの写しが欠けている）"
done
if [[ -n "$MISSING" ]]; then
  echo "足りないものがあるので、何も変えずに止めました。"
  exit 1
fi
done_ "要るものを確かめた（macOS ${OS_VER}・$(uname -m)・${AGENTS}・jq・python3$([[ -z "$APP_ZIP" ]] && echo "・swift")）"

# ---- 2. 台本を置く
mkdir -p "$SCRIPTS_DEST"
for f in $SCRIPTS; do
  src="$SCRIPTS_SRC/$f"
  dest="$SCRIPTS_DEST/$f"
  if [[ -L "$dest" ]]; then
    # リンク（設定一式を別の場所で管理している Mac）: cp・chmod はリンク先をたどるので、どちらも書き換えない（235番 必須2）
    target="$(readlink "$dest")"
    if [[ -e "$dest" ]] && cmp -s "$src" "$dest"; then
      kept "$dest はリンク（→ ${target}）で、リンク先が同じ中身なので、そのまま"
    else
      LINKS=$((LINKS + 1))
      missing "$dest はリンク（→ ${target}）で、リンク先$([[ -e "$dest" ]] && echo "の中身が違う" || echo "が無い")ので、触らなかった。リンク先を scripts/agent-scripts/$f の中身にするか、ユーザーさんに聞く"
    fi
  elif [[ ! -e "$dest" ]]; then
    cp "$src" "$dest"; chmod 755 "$dest"
    done_ "$dest を置いた"
  elif cmp -s "$src" "$dest"; then
    kept "$dest は同じ中身なので、そのまま"
  else
    # 同じ秒に作り直しても、前の控えを残す（235番 任意）
    stamp="$(date +%Y%m%d-%H%M%S)"
    bak="$dest.$stamp.bak"
    n=1
    while [[ -e "$bak" || -L "$bak" ]]; do n=$((n + 1)); bak="$dest.$stamp-$n.bak"; done
    cp -p "$dest" "$bak"
    cp "$src" "$dest"; chmod 755 "$dest"
    done_ "$dest を置き換えた（前の中身の控え: ${bak}）"
  fi
done

# ---- 3. アプリを置く
if [[ -e "$DEST_APP" ]]; then
  if pgrep -f "$DEST_APP/Contents/MacOS/AgentDashboardMac" >/dev/null 2>&1; then
    missing "$DEST_APP が動いている。ユーザーさんにアプリを閉じてもらってから、流し直す"
    exit 4
  fi
  if [[ "$REPLACE_APP" -ne 1 ]]; then
    missing "$DEST_APP がすでにある。置き換えてよいかユーザーさんに聞き、よければ --replace-app を付けて流し直す"
    exit 3
  fi
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-dashboard-setup.XXXXXX")"
if [[ -n "$APP_ZIP" ]]; then
  if ! ditto -x -k "$APP_ZIP" "$WORK" >/dev/null 2>&1; then
    missing "zip を展開できなかった: $APP_ZIP"; exit 5
  fi
  SRC_APP="$WORK/$APP_NAME"
  FROM="zip（${APP_ZIP}）"
else
  if ! bash "$KIT_DIR/scripts/build-app.sh"; then
    missing "アプリを組み立てられなかった（scripts/build-app.sh の出力を見る）"; exit 5
  fi
  SRC_APP="$KIT_DIR/$APP_NAME"
  FROM="組み立て（scripts/build-app.sh）"
fi
if [[ ! -x "$SRC_APP/Contents/MacOS/AgentDashboardMac" ]]; then
  missing "置くアプリの中身が欠けている（$APP_NAME/Contents/MacOS/AgentDashboardMac が無い）"; exit 5
fi

# 置き先と同じフォルダ（同じボリューム）に新しい一式を用意し、確かめてから名前を入れ替える。前の版は、入れ替えが済むまで消さない（235番 必須1）
mkdir -p "$APPS_DIR"
STAGE="$APPS_DIR/.$APP_NAME.new-$$"
OLD="$APPS_DIR/.$APP_NAME.old-$$"
rm -rf "$STAGE"
if ! ditto "$SRC_APP" "$STAGE"; then
  missing "新しい一式を $APPS_DIR に用意できなかった（前の版は、そのまま）"; exit 5
fi
xattr -dr com.apple.quarantine "$STAGE" >/dev/null 2>&1 || true
# 確かめの命令そのものが失敗したときは、「残っていない」と言わない（235番 任意）
if ! QUAR="$(xattr -lr "$STAGE" 2>/dev/null)"; then
  missing "新しい一式の quarantine を確かめられなかった（前の版は、そのまま）"; exit 5
fi
if grep -q com.apple.quarantine <<<"$QUAR"; then
  missing "新しい一式の quarantine を外せなかった（前の版は、そのまま）。Finder で右クリック →「開く」で開いてもらう"; exit 5
fi
if [[ -e "$DEST_APP" ]]; then
  if ! mv "$DEST_APP" "$OLD"; then
    missing "前の版を退かせなかった（前の版は、そのまま）"; exit 5
  fi
  if ! mv "$STAGE" "$DEST_APP"; then
    if mv "$OLD" "$DEST_APP"; then
      missing "新しい版に入れ替えられなかった（前の版に戻した）"
    else
      missing "新しい版に入れ替えられず、前の版も戻せなかった。前の版は $OLD にある。ユーザーさんに $DEST_APP の名前に戻してもらう"
    fi
    exit 5
  fi
  rm -rf "$OLD"
  done_ "$DEST_APP を置き換えた（$FROM から）"
else
  if ! mv "$STAGE" "$DEST_APP"; then
    missing "$DEST_APP に置けなかった"; exit 5
  fi
  done_ "$DEST_APP を置いた（$FROM から）"
fi
done_ "quarantine を外した（残っていない）"

# ---- 4. リポジトリの写しの場所を書く（アプリの「アップデート」が、ここで git pull と組み立てをする）
if printf '%s\n' "$KIT_DIR" > "$KIT_PATH_FILE.tmp-$$" && mv "$KIT_PATH_FILE.tmp-$$" "$KIT_PATH_FILE"; then
  done_ "リポジトリの写しの場所を $KIT_PATH_FILE に書いた"
else
  rm -f "$KIT_PATH_FILE.tmp-$$"
  kept "リポジトリの写しの場所を書けなかった（アプリの「アップデート」で、フォルダを選んでもらう）"
fi
if [[ "$LINKS" -gt 0 ]]; then
  echo "リンクの台本を置かなかったので、終了コード 6 にします（ほかは済んだ）。"
  exit 6
fi
exit 0
