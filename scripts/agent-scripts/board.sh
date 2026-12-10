#!/usr/bin/env bash
# Agent Dashboard の、組をまたいだ共有の作業表（#59・#65）。作業を置く・取る・終える。
#
# 使い方:
#   board.sh add "<題>" "<中身>"   作業を表に置く
#   board.sh take                  待っている作業を1つ取る。取れた作業の中身（または、待っている作業が無いこと）は、
#                                  アプリが「[作業表から]」で始まる文で届ける（自分の番を終えたあと）
#   board.sh done <番号>           自分が取った作業を終える
#   board.sh release <番号>        自分が取った作業をやめて、表に戻す
#   board.sh list                  表を読む（アプリが組の作業用の場所に写した board.json）
#
# Agent Dashboard の直接の組（CMUX_WORKSPACE_ID が無く AGENT_DASHBOARD_DIR がある）だけで使える。
# add・take・done・release は、組の作業用の場所の board/ に1件1ファイル（{op, from, ...}）で頼みを置く。
# アプリが拾って表に入れ、片づける。表そのもの（~/Library/Application Support/AgentDashboard/work-board.json）は、
# この台本からは書かない（Codex の隔離の外にあるため。置く場所は一時フォルダの中なので、隔離のままで書ける）
set -euo pipefail

usage() {
  echo '使い方: board.sh add "<題>" "<中身>" | take | done <番号> | release <番号> | list' >&2
  exit 2
}

if [[ -n "${CMUX_WORKSPACE_ID:-}" || -z "${AGENT_DASHBOARD_DIR:-}" ]]; then
  echo "ERROR: 作業表は Agent Dashboard の直接の組の中だけで使える" >&2
  exit 1
fi
FROM="${AGENT_DASHBOARD_AGENT:-}"
case "$FROM" in
  a|b|c|d|e) ;;
  *) echo "ERROR: 自分の役の名前（AGENT_DASHBOARD_AGENT）が a〜e でない" >&2; exit 1 ;;
esac

OP="${1:-}"
case "$OP" in
  add)
    [[ $# -eq 3 ]] || usage
    [[ -n "$(printf '%s' "$2" | tr -d '[:space:]')" ]] || { echo "題が空" >&2; exit 2; }
    REQ="$(jq -cn --arg op add --arg from "$FROM" --arg title "$2" --arg text "$3" \
      '{op: $op, from: $from, title: $title, text: $text}')"
    ;;
  take)
    [[ $# -eq 1 ]] || usage
    REQ="$(jq -cn --arg op take --arg from "$FROM" '{op: $op, from: $from}')"
    ;;
  done|release)
    [[ $# -eq 2 && "$2" =~ ^[1-9][0-9]{0,8}$ ]] || usage
    REQ="$(jq -cn --arg op "$OP" --arg from "$FROM" --argjson number "$2" '{op: $op, from: $from, number: $number}')"
    ;;
  list)
    [[ $# -eq 1 ]] || usage
    BOARD="$AGENT_DASHBOARD_DIR/board.json"
    if [[ ! -f "$BOARD" ]]; then
      echo "作業表はまだ写されていません（アプリが写すまで少し待つ）"
      exit 0
    fi
    jq -r 'if length == 0 then "作業表は空です" else .[] |
      "#\(.number) [\({"waiting": "待ち", "taken": "取った", "done": "終わった"}[.state] // .state)] \(.title)"
      + (if .takenBy then "（\(.takenBy.pairName) の \(.takenBy.role)）" else "" end) end' "$BOARD"
    exit 0
    ;;
  *) usage ;;
esac

DIR="$AGENT_DASHBOARD_DIR/board"
mkdir -p "$DIR"
F="$DIR/$(date +%s)-$$-$RANDOM.json"
printf '%s\n' "$REQ" > "$F.tmp"
mv "$F.tmp" "$F"
echo "→ 作業表（Agent Dashboard）: $OP"
