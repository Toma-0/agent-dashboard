#!/bin/bash
# 全体の予定（仕様のページなど）から作った計画を Agent Dashboard に知らせる。アプリの「計画」に、上から下へ順番に出る。
# 使い方:
#   roadmap.sh <役> new "<計画の名前>" "<出どころ（ページの URL など）>"   新しい計画を始める（前の計画は消える）
#   roadmap.sh <役> add "<題>" "<中身>" "<依存>" "<担当>" ["<型のID>"]    ストーリーを1つ、計画の最後に足す
#       依存: 先に済ませるストーリーの番号をカンマで（例: 1,3）。無ければ ""
#       担当: 持ち主（このアプリを使っている人）なら ""。ほかの人なら、その人の名前（例: デザインの〇〇さん）
#       型のID: そのストーリーのワークスペースの役の型（調べものは research、実装は development など）。省けばプロジェクトの型
#   roadmap.sh <役> done <番号>                                          ストーリーを済みにする
#   roadmap.sh <役> remind <番号> "<相手>" "<チャンネル>" "<文>"           ほかの人へのリマインドの下書きを出す（送らない）
#   roadmap.sh <役> preset "<型のID>"                                     プロジェクトのワークスペースで使う役の型を決める（例: development）
#   roadmap.sh <役>                                                      今の計画を出す（変えない）
#   役: claude|codex|a|b|c|d|e
# 書く先: $AGENT_DASHBOARD_DIR/roadmap.json（役の型は $AGENT_DASHBOARD_DIR/project.json）
# AGENT_DASHBOARD_DIR が無い（Agent Dashboard のワークスペースの外）ときは、何もせずに終わる。
set -euo pipefail

usage() {
  echo "使い方: roadmap.sh <役> [new \"<計画の名前>\" \"<出どころ>\" | add \"<題>\" \"<中身>\" \"<依存>\" \"<担当>\" [\"<型のID>\"] | done <番号> | remind <番号> \"<相手>\" \"<チャンネル>\" \"<文>\" | preset \"<型のID>\"]" >&2
  exit 2
}

[[ $# -ge 1 && "$1" =~ ^(claude|codex|a|b|c|d|e)$ ]] || usage
case "${2:-}" in
  "") [[ $# -eq 1 ]] || usage ;;
  new) [[ $# -eq 4 ]] || usage ;;
  add) [[ $# -eq 6 || $# -eq 7 ]] || usage ;;
  done) [[ $# -eq 3 ]] || usage ;;
  remind) [[ $# -eq 6 ]] || usage ;;
  preset) [[ $# -eq 3 ]] || usage ;;
  *) usage ;;
esac
[[ -n "${AGENT_DASHBOARD_DIR:-}" ]] || exit 0
mkdir -p "$AGENT_DASHBOARD_DIR"
python3 - "$AGENT_DASHBOARD_DIR/roadmap.json" "$@" <<'PY'
import fcntl, json, os, sys, tempfile, time

path, by, args = sys.argv[1], sys.argv[2], sys.argv[3:]
op = args[0] if args else ""

def fail(text):
    print(text, file=sys.stderr)
    sys.exit(2)

def one_line(text, limit, what, allow_empty=False):
    text = " ".join(text.split())
    if not text and not allow_empty:
        fail(f"{what}が空")
    if len(text) > limit:
        fail(f"{what}は{limit}文字まで")
    return text

def body(text, limit, what):
    text = text.strip()
    if len(text) > limit:
        fail(f"{what}は{limit}文字まで")
    return text

def number(text, steps):
    if not text.isdigit() or not (1 <= int(text) <= len(steps)):
        fail("その番号のストーリーは計画にありません")
    return int(text)

def read():
    try:
        with open(path) as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("steps"), list):
            return data
    except (OSError, ValueError):
        pass
    return None

def show(data):
    if data is None:
        print("（まだ計画はありません）")
        return
    print(f"{data.get('title', '')}（{data.get('source', '')}）")
    for s in data["steps"]:
        mark = "済" if s.get("done") else "  "
        deps = ",".join(str(d) for d in s.get("depends", []))
        owner = s.get("owner") or "持ち主"
        line = f"[{mark}] #{s.get('number')} {s.get('title', '')}（担当: {owner}"
        if s.get("preset"):
            line += f"・型: {s['preset']}"
        line += f"・依存: {deps}）" if deps else "）"
        if s.get("reminder"):
            line += " ・リマインドの下書きあり"
        print(line)

if not op:
    show(read())
    sys.exit(0)

if op == "preset":
    # 役の型の ID（英小文字・数字・ハイフン）。どの型があるかはアプリが確かめ、無い型なら「開発」で作る
    preset = args[1].strip()
    if not preset or len(preset) > 60 or not all(c.islower() or c.isdigit() or c == "-" for c in preset):
        fail("型の ID は英小文字・数字・ハイフンで（例: development）")
    target = os.path.join(os.path.dirname(path), "project.json")
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".project-", suffix=".tmp")
    with os.fdopen(fd, "w") as f:
        json.dump({"preset": preset, "by": by, "updated_at": time.time()}, f, ensure_ascii=False)
    os.replace(tmp, target)
    print(f"役の型: {preset}")
    sys.exit(0)

lock = open(path + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
now = time.time()
data = read()
if op == "new":
    data = {"title": one_line(args[1], 120, "計画の名前"), "source": one_line(args[2], 500, "出どころ", allow_empty=True),
            "created_at": now, "steps": []}
elif data is None:
    fail("先に roadmap.sh <役> new で計画を始めてください")
elif op == "add":
    steps = data["steps"]
    if len(steps) >= 200:
        fail("ストーリーは200個まで")
    n = len(steps) + 1
    depends = []
    for part in args[3].replace("、", ",").split(","):
        part = part.strip().lstrip("#")
        if not part:
            continue
        if not part.isdigit() or not (1 <= int(part) < n):
            fail("依存は、もう足したストーリーの番号だけ（上から下へ並べるため）")
        if int(part) not in depends:
            depends.append(int(part))
    step = {"number": n, "title": one_line(args[1], 120, "題"), "text": body(args[2], 4000, "中身"),
            "depends": sorted(depends), "owner": one_line(args[4], 60, "担当", allow_empty=True), "done": False}
    if len(args) > 5 and args[5].strip():
        preset = args[5].strip()
        if len(preset) > 60 or not all(c.islower() or c.isdigit() or c == "-" for c in preset):
            fail("型の ID は英小文字・数字・ハイフンで（例: research）")
        step["preset"] = preset
    steps.append(step)
    print(f"#{n}")
elif op == "done":
    data["steps"][number(args[1], data["steps"]) - 1]["done"] = True
elif op == "remind":
    step = data["steps"][number(args[1], data["steps"]) - 1]
    if not step.get("owner"):
        fail("担当が持ち主のストーリーには、リマインドは要りません")
    step["reminder"] = {"to": one_line(args[2], 120, "相手"), "channel": one_line(args[3], 120, "チャンネル"),
                        "text": body(args[4], 2000, "文"), "at": now}
    if not step["reminder"]["text"]:
        fail("文が空")
data["by"] = by
data["updated_at"] = now
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".roadmap-", suffix=".tmp")
with os.fdopen(fd, "w") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
fcntl.flock(lock, fcntl.LOCK_UN)
PY
