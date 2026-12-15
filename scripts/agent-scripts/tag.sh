#!/bin/bash
# いま取り組んでいる機能の名前（工数のタグ）を Agent Dashboard に知らせる。工数（機能ごとの開発時間の月のまとめ）に使う。
# 使い方: tag.sh claude|codex|a|b|c|d|e "機能の名前"
#   例: tag.sh a "工数の集計"
#   機能が決まったとき・変わったときに動かす。同じ機能なら毎回同じ名前を使う（違う名前は別の機能として数える）
#   名前を書かずに tag.sh a だけ動かすと、今のタグを出す（変えない）
#   タグはワークスペースに1つ。だれが書いても、ワークスペースのこれからの時間のタグになる
# 書く先: $AGENT_DASHBOARD_DIR/tag.json（{"tag": "機能の名前", "by": "<役の名前>", "updated_at": ...}）
# AGENT_DASHBOARD_DIR が無い（Agent Dashboard のワークスペースの外）ときは、何もせずに終わる。
set -euo pipefail

if [[ ( $# -ne 1 && $# -ne 2 ) || ! "$1" =~ ^(claude|codex|a|b|c|d|e)$ ]] || [[ $# -eq 2 && -z "${2//[[:space:]]/}" ]]; then
  echo "使い方: tag.sh claude|codex|a|b|c|d|e \"機能の名前\"" >&2
  exit 2
fi
[[ -n "${AGENT_DASHBOARD_DIR:-}" ]] || exit 0
mkdir -p "$AGENT_DASHBOARD_DIR"
TARGET="$AGENT_DASHBOARD_DIR/tag.json"
if [[ $# -eq 1 ]]; then
  python3 - "$TARGET" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        tag = json.load(f).get("tag")
except (OSError, ValueError, AttributeError):
    tag = None
print(tag if isinstance(tag, str) and tag else "（まだタグはありません）")
PY
  exit 0
fi
python3 - "$TARGET" "$1" "$2" <<'PY'
import fcntl, json, os, sys, tempfile, time
path, kind, text = sys.argv[1], sys.argv[2], " ".join(sys.argv[3].split())
if len(text) > 60:
    print("名前は60文字まで", file=sys.stderr)
    sys.exit(2)
lock = open(path + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
data = {"tag": text, "by": kind, "updated_at": time.time()}
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tag-", suffix=".tmp")
with os.fdopen(fd, "w") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
fcntl.flock(lock, fcntl.LOCK_UN)
PY
