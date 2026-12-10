#!/usr/bin/env bash
# 作った成果物（HTML のモック・SwiftUI のコード）を、Agent Dashboard の「成果物」の一覧に出す（役の作り替えの段階4の2）。
#
# Usage: deliver.sh <ファイルの場所> ["<ひとこと>"]
#   ファイルは、ワークスペースのフォルダの中の .html・.htm・.swift（5MB まで）。確かめるのはアプリ（外のファイル・リンクで外を指すものは出さない）
#
# Agent Dashboard の直接の組だけで動く。アプリが渡した場所の deliveries/ に1件1ファイルで置き、アプリが拾って確かめ、拾ったら消す。

set -euo pipefail

FILE="${1:?Usage: $0 <ファイルの場所> [\"<ひとこと>\"]}"
NOTE="${2:-}"

if [[ -z "${AGENT_DASHBOARD_DIR:-}" || -n "${CMUX_WORKSPACE_ID:-}" ]]; then
  echo "ERROR: deliver.sh は Agent Dashboard の直接の組の中でだけ使える" >&2
  exit 1
fi
if [[ ! -f "$FILE" ]]; then
  echo "ERROR: ファイルが無い: $FILE" >&2
  exit 1
fi

# 場所は絶対パスにして渡す（リンクをたどるのと、フォルダの中かの確かめはアプリがする）
ABS="$(cd "$(dirname "$FILE")" && pwd)/$(basename "$FILE")"
OUT="$AGENT_DASHBOARD_DIR/deliveries"
mkdir -p "$OUT"
F="$OUT/$(date +%s)-$$-$RANDOM.json"
jq -n --arg from "${AGENT_DASHBOARD_AGENT:-}" --arg path "$ABS" --arg note "$NOTE" '{from: $from, path: $path, note: $note}' > "$F.tmp"
mv "$F.tmp" "$F"
echo "→ 成果物 (Agent Dashboard): ${ABS}"
