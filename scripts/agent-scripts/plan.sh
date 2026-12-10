#!/bin/bash
# これからの作業でやる予定の命令を、Agent Dashboard に先に見せる（#132）。
# 使い方: plan.sh claude|codex|a|b|c|d|e "命令1" ["命令2" ...]
#   例: plan.sh a "swift build" "swift test"
#   人が1件ずつ見てチェックし、まとめて承認する。承認された命令と字まで同じ命令の確認だけ、アプリが許可する。
#   命令を1つも書かないと、その人の予定を消す。書くたびに、前の予定はまるごと置き換わる（前の承認も消える）
# 書く先: $AGENT_DASHBOARD_DIR/plan.json（{"<役の名前>": ["命令1", ...], "<役の名前>_revision": "<書くたびに変わる印>", "updated_at": ...}）
#   アプリは、承認したときの印と今の印が同じときだけ承認を使う（同じ命令を書き直しても、前の承認は使わない）
# AGENT_DASHBOARD_DIR が無い（Agent Dashboard のワークスペースの外）ときは、何もせずに終わる。
set -euo pipefail

if [[ $# -lt 1 || ! "$1" =~ ^(claude|codex|a|b|c|d|e)$ ]]; then
  echo "使い方: plan.sh claude|codex|a|b|c|d|e \"命令1\" [\"命令2\" ...]" >&2
  exit 2
fi
[[ -n "${AGENT_DASHBOARD_DIR:-}" ]] || exit 0
mkdir -p "$AGENT_DASHBOARD_DIR"
TARGET="$AGENT_DASHBOARD_DIR/plan.json"
python3 - "$TARGET" "$@" <<'PY'
import fcntl, json, os, sys, tempfile, time, uuid
path, kind, commands = sys.argv[1], sys.argv[2], sys.argv[3:]
lock = open(path + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
try:
    with open(path) as f:
        data = json.load(f)
except (OSError, ValueError):
    data = {}
if commands:
    data[kind] = commands
else:
    data.pop(kind, None)
data[kind + "_revision"] = uuid.uuid4().hex
data["updated_at"] = time.time()
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".plan-", suffix=".tmp")
with os.fdopen(fd, "w") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
fcntl.flock(lock, fcntl.LOCK_UN)
PY
