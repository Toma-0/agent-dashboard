#!/usr/bin/env bash
# 仮想端末（Android Emulator・iOS Simulator）を、ほかのワークスペースが使っていないものから選んで、このワークスペースにつなぐ（Agent Dashboard が選ぶ）。
#
# Usage: device.sh android|ios   空いている端末をつなぐ。接続中の空きが無ければ停止中のものを起動し、それも無ければ新しく作る
#        device.sh release       つないでいる端末を返す。device.sh で取った端末は止める（人が選んだ端末は止めない）
#   つなげる端末はワークスペースに1台。別の種類を頼むと、前の端末は返る。
#   つないだ端末の操作手順は $AGENT_DASHBOARD_DIR/device/SKILL.md に書かれる。
#
# Agent Dashboard のワークスペースの中だけで動く。アプリが渡した場所の device-requests/ に1件1ファイルで置き、
# アプリが <同じ名前>.result に結果（1行目が ok か ng）を書くのを待って、2行目からを出す。
# 起動・作成に時間がかかって待ちきれないときは、アプリは続けて準備するので、少し待って同じ命令をもう一度動かす。

set -euo pipefail

OP="${1:-}"
if [[ ! "$OP" =~ ^(android|ios|release)$ ]]; then
  echo "使い方: device.sh android|ios|release" >&2
  exit 2
fi
if [[ -z "${AGENT_DASHBOARD_DIR:-}" ]]; then
  echo "ERROR: device.sh は Agent Dashboard のワークスペースの中でだけ使える" >&2
  exit 1
fi
OUT="$AGENT_DASHBOARD_DIR/device-requests"
mkdir -p "$OUT"
# 前に待ちきれなかった頼みの結果は、古くなったら消す
find "$OUT" -maxdepth 1 -name '*.result' -mmin +30 -delete 2>/dev/null || true
BASE="$OUT/$(date +%s)-$$-$RANDOM"
jq -n --arg from "${AGENT_DASHBOARD_AGENT:-}" --arg op "$OP" '{from: $from, op: $op}' > "$BASE.tmp"
mv "$BASE.tmp" "$BASE.json"
WAIT="${AGENT_DASHBOARD_DEVICE_WAIT:-100}"
for ((i = 0; i < WAIT; i++)); do
  if [[ -f "$BASE.result" ]]; then
    STATUS="$(head -n 1 "$BASE.result")"
    tail -n +2 "$BASE.result"
    rm -f "$BASE.result"
    [[ "$STATUS" == "ok" ]] && exit 0
    exit 1
  fi
  sleep 1
done
echo "→ 端末を準備中（起動・作成に時間がかかっている）。1分ほど待ってから、同じ命令をもう一度動かす"
exit 3
