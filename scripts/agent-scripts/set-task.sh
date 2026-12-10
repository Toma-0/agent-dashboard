#!/bin/bash
# Agent Dashboard の一覧に出す「やっている作業の一言」を書く。
# 使い方: set-task.sh claude|codex|a|b|c|d|e "一言" [済んだ数/全体]
#   例: set-task.sh claude "画面のつなぎ替え" 3/7
#   Agent Dashboard の直接の組では、自分の役の名前（a〜e）を使う（#26）
#   3つ目を省くと、その人の進み具合は消す（前の作業の数を残さない）
# 書く先: $AGENT_DASHBOARD_DIR/task.json（{"<役の名前>": ..., "<役の名前>_done": 3, "<役の名前>_total": 7, "updated_at": ...}）
# AGENT_DASHBOARD_DIR が無い（Agent Dashboard のワークスペースの外）ときは、何もせずに終わる。
set -euo pipefail

if [[ ( $# -ne 2 && $# -ne 3 ) || ! "$1" =~ ^(claude|codex|a|b|c|d|e)$ || -z "$2" ]]; then
  echo "使い方: set-task.sh claude|codex|a|b|c|d|e \"一言\" [済んだ数/全体]" >&2
  exit 2
fi
PROGRESS="${3:-}"
if [[ -n "$PROGRESS" ]]; then
  if [[ ! "$PROGRESS" =~ ^([0-9]+)/([0-9]+)$ ]] || (( 10#${BASH_REMATCH[2]} == 0 || 10#${BASH_REMATCH[1]} > 10#${BASH_REMATCH[2]} )); then
    echo "進み具合は「済んだ数/全体」（例: 3/7。全体は1以上、済んだ数は全体以下）" >&2
    exit 2
  fi
fi
# アプリが渡した場所の task.json に書く（一時フォルダの中。Codex の隔離でも書ける）
[[ -n "${AGENT_DASHBOARD_DIR:-}" ]] || exit 0
mkdir -p "$AGENT_DASHBOARD_DIR"
TARGET="$AGENT_DASHBOARD_DIR/task.json"
python3 - "$TARGET" "$1" "$2" "$PROGRESS" <<'PY'
import fcntl, json, os, sys, tempfile, time
path, kind, text, progress = sys.argv[1], sys.argv[2], " ".join(sys.argv[3].split()), sys.argv[4]
# Claude と Codex が同時に書いても相方の値を消さないよう、読んでから置き換えるまで鍵をかける（189番 必須1）
lock = open(path + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
try:
    with open(path) as f:
        data = json.load(f)
except (OSError, ValueError):
    data = {}
data[kind] = text
if progress:
    done, total = progress.split("/")
    data[kind + "_done"], data[kind + "_total"] = int(done), int(total)
else:
    data.pop(kind + "_done", None)
    data.pop(kind + "_total", None)
data["updated_at"] = time.time()
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".task-", suffix=".tmp")
with os.fdopen(fd, "w") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
fcntl.flock(lock, fcntl.LOCK_UN)
PY
