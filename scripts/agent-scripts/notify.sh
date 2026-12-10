#!/usr/bin/env bash
# 指定したroleのペインにメッセージを送り、Enterも送る。
#
# Usage: notify.sh <to_role> "<message>"
#   to_role: main / agent1 / agent2 / ...
#   message: 送りたいテキスト（自然言語の指示でよい）

set -euo pipefail

TO="${1:?Usage: $0 <to_role> <message>}"
MSG="${2:?Usage: $0 <to_role> <message>}"

# Agent Dashboard の直接の組（cmux の外）: アプリが渡した場所に1件1ファイルで置く。アプリが拾って相手に送り、送れたら消す。
# 置く場所は一時フォルダの中（Codex の隔離でも書ける）。cmux の中では、ここを通らない。
if [[ -n "${AGENT_DASHBOARD_DIR:-}" && -z "${CMUX_WORKSPACE_ID:-}" ]]; then
  # 宛先は役の名前（a〜e）。claude・codex は前の形（アプリが、その種類が1人だけの組に限って受ける）
  case "$TO" in
    a|b|c|d|e|claude|codex) ;;
    *) echo "ERROR: Agent Dashboard の直接の組では、宛先は相手の役の名前（a〜e）" >&2; exit 1 ;;
  esac
  OUT="$AGENT_DASHBOARD_DIR/outbox"
  mkdir -p "$OUT"
  F="$OUT/$(date +%s)-$$-$RANDOM.json"
  jq -n --arg to "$TO" --arg from "${AGENT_DASHBOARD_AGENT:-}" --arg text "$MSG" '{to: $to, from: $from, text: $text}' > "$F.tmp"
  mv "$F.tmp" "$F"
  echo "→ ${TO} (Agent Dashboard): ${MSG}"
  exit 0
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SURFACE="$("$HERE/get-surface.sh" "$TO")"

if [[ -z "$SURFACE" ]]; then
  echo "ERROR: role '$TO' の surface_id が取れない" >&2
  exit 1
fi

cmux send --surface "$SURFACE" "$MSG"
sleep 0.5
cmux send-key --surface "$SURFACE" enter

# Agent Dashboard 用: 誰から誰へ送ったかを、ワークスペースごとに1行記録する。
# 本文は書かず、指紋（SHA-256）だけを書く。失敗しても送信の結果（終了コード・出力）は変えない。
{
  LOG_DIR="$("$HERE/instance-dir.sh")/messages"
  mkdir -p "$LOG_DIR"
  SHA="$(printf '%s' "$MSG" | shasum -a 256 | cut -d' ' -f1)"
  jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg from "${CMUX_SURFACE_ID:-}" \
    --arg to "$SURFACE" --arg role "$TO" --arg sha "$SHA" \
    '{ts: $ts, from_surface: $from, to_surface: $to, to_role: $role, sha256: $sha}' >> "$LOG_DIR/notify.jsonl"
} >/dev/null 2>&1 || true

echo "→ ${TO} (${SURFACE}): ${MSG}"
