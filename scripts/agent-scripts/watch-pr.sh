#!/usr/bin/env bash
# 作った PR の監視を、同じリポジトリの修正ワークスペース（監視PRの管理の担当がいるもの）に渡す（Agent Dashboard が取り次ぐ）。
#
# Usage: watch-pr.sh <PR番号>
#   PR はこのワークスペースのフォルダの origin のリポジトリのもの。渡し先が1つに決まればアプリが登録し、
#   無い・2つ以上あるときは、アプリが人に渡し先を選んでもらう。
#
# Agent Dashboard のワークスペースの中だけで動く。アプリが渡した場所の watch-requests/ に1件1ファイルで置き、アプリが拾ったら消す。

set -euo pipefail

NUMBER="${1:?Usage: $0 <PR番号>}"

if [[ -z "${AGENT_DASHBOARD_DIR:-}" ]]; then
  echo "ERROR: watch-pr.sh は Agent Dashboard のワークスペースの中でだけ使える" >&2
  exit 1
fi
NUMBER="${NUMBER#\#}"
if [[ ! "$NUMBER" =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo "ERROR: PR 番号は数字で書く（例: watch-pr.sh 171）" >&2
  exit 1
fi
OUT="$AGENT_DASHBOARD_DIR/watch-requests"
mkdir -p "$OUT"
F="$OUT/$(date +%s)-$$-$RANDOM.json"
jq -n --arg from "${AGENT_DASHBOARD_AGENT:-}" --argjson number "$NUMBER" '{from: $from, number: $number}' > "$F.tmp"
mv "$F.tmp" "$F"
echo "→ PR #${NUMBER} の監視を頼んだ (Agent Dashboard)"
