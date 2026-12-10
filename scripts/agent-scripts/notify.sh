#!/usr/bin/env bash
# 同じワークスペースのほかの人に文を送る（Agent Dashboard が取り次ぐ）。
#
# Usage: notify.sh <to_role> "<message>"
#   to_role: 相手の役の名前（a〜e）
#   message: 送りたいテキスト（自然言語の指示でよい）

set -euo pipefail

TO="${1:?Usage: $0 <to_role> <message>}"
MSG="${2:?Usage: $0 <to_role> <message>}"

# Agent Dashboard のワークスペースの中: アプリが渡した場所に1件1ファイルで置く。アプリが拾って相手に送り、送れたら消す。
# 置く場所は一時フォルダの中（Codex の隔離でも書ける）。
if [[ -z "${AGENT_DASHBOARD_DIR:-}" ]]; then
  echo "ERROR: notify.sh は Agent Dashboard のワークスペースの中でだけ使える" >&2
  exit 1
fi
# 宛先は役の名前（a〜e）。claude・codex は前の形（アプリが、その種類が1人だけの組に限って受ける）
case "$TO" in
  a|b|c|d|e|claude|codex) ;;
  *) echo "ERROR: 宛先は相手の役の名前（a〜e）" >&2; exit 1 ;;
esac
OUT="$AGENT_DASHBOARD_DIR/outbox"
mkdir -p "$OUT"
F="$OUT/$(date +%s)-$$-$RANDOM.json"
jq -n --arg to "$TO" --arg from "${AGENT_DASHBOARD_AGENT:-}" --arg text "$MSG" '{to: $to, from: $from, text: $text}' > "$F.tmp"
mv "$F.tmp" "$F"
echo "→ ${TO} (Agent Dashboard): ${MSG}"
