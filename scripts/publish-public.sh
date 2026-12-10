#!/bin/bash
# 非公開のこのリポジトリの main を、公開リポジトリ（Toma-0/agent-dashboard）に写す。
# リリースを出したときに .github/workflows/publish-public.yml から動く。手元でも、送らずに確かめるだけならできる。
#
# 使い方: scripts/publish-public.sh <写す commit> [--push]
#   <写す commit>  main にある commit（リリースのタグなど）。main に無ければ止める
#   --push         確かめが全部通ったら、公開リポジトリの main に送る（強制はしない）。付けなければ送らない
# 送り先は環境変数 PUBLIC_REMOTE（既定 https://github.com/Toma-0/agent-dashboard.git）。
# 足して止めたい文字（マシン名・会社名など、ここに書くと公開されてしまうもの）は、
# 環境変数 PUBLISH_DENY_PATTERNS に1行1つの正規表現（grep -E）で渡す。
# 環境変数 PUBLISH_TAG を渡すと、公開側にその名前のタグも作る（main と同じ1回の push。すでにあれば止める）。
# 環境変数 PUBLISH_NOTES_FILE を渡すと、そのファイル（公開側のリリースの文）も同じ形で確かめる。
#
# すること（#29 で公開側を作ったときと同じ書き換え。同じ commit は同じ ID になる）:
#   1. 写しを作り、<写す commit> までの履歴だけにする
#   2. git filter-repo で書き換える
#      - 作者・コミッターのメールのうち noreply でないものを、GitHub の noreply にする
#      - commit の文の「Claude-Session:」の行を消す
#   3. 確かめる。1つでも当たれば、何も送らずに止める
#      - メールが noreply だけか
#      - commit の文に「Claude-Session:」が残っていないか
#      - 全部の版のファイルに、家のパス（/Users/<名前>/・/home/<名前>/）・個人のメールの形・PUBLISH_DENY_PATTERNS が無いか
#        （試しでよく使う /Users/me/ などの置き場の名前だけは通す。allowed_hit を見る）
#      - 公開側の今の main が、書き換えた履歴の中にあるか（強制 push せずに足せるか）
#      - PUBLISH_TAG のタグが公開側にまだ無いか。PUBLISH_NOTES_FILE に止めたい文字が無いか
#   4. 公開側に無い commit の一覧を出す。--push のときだけ送る
set -euo pipefail

target="${1:-}"
push=0
[ "${2:-}" = "--push" ] && push=1
if [ -z "$target" ]; then
  echo "使い方: scripts/publish-public.sh <写す commit> [--push]" >&2
  exit 2
fi

public_remote="${PUBLIC_REMOTE:-https://github.com/Toma-0/agent-dashboard.git}"
noreply="69076412+Toma-0@users.noreply.github.com"
allowed_email='(@users\.noreply\.github\.com|^noreply@github\.com|^noreply@anthropic\.com)$'

command -v git-filter-repo >/dev/null || { echo "git-filter-repo がありません" >&2; exit 2; }

src="$(git rev-parse --show-toplevel)"
if [ "$(git -C "$src" rev-parse --is-shallow-repository)" = "true" ]; then
  # 履歴が途中までだと、書き換えた commit の ID が公開側と合わない
  echo "止めた: 履歴が途中までしかありません（git fetch --unshallow をしてから動かす）" >&2
  exit 2
fi
commit="$(git -C "$src" rev-parse --verify "$target^{commit}")"
git -C "$src" fetch -q origin main
if ! git -C "$src" merge-base --is-ancestor "$commit" origin/main; then
  echo "止めた: $target は main にありません" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git clone -q --no-local --no-checkout "$src" "$work/repo"
cd "$work/repo"
git checkout -q -B main "$commit"
# main のほかの枝・タグ・origin を消し、<写す commit> までの履歴だけにする
git for-each-ref --format='%(refname)' | grep -v '^refs/heads/main$' | while read -r ref; do git update-ref -d "$ref"; done
git remote remove origin

git filter-repo --force --quiet \
  --email-callback "
import re
return email if re.search(rb'$allowed_email', email) else b'$noreply'
" \
  --message-callback '
import re
return re.sub(rb"(?m)^Claude-Session:.*\n?", b"", message)
'

# 当たるか（0）・当たらないか（1）を返す。読めない・正規表現が壊れているなど（2 以上）は、止める。
# パイプで grep -q に渡すと、当たったところで grep が先に終わり、書く側が SIGPIPE で落ちて pipefail で「当たらない」に見えるので、
# いったんファイルに書いてから読む
# 当たった文字のうち、試しでよく使う置き場の名前（/Users/me/ など。だれの家でもないもの）だけなら、当たらないとみなす
allowed_hit='^/(Users|home)/(me|user|you|someone|example|test|alice|bob|name)/$'
scan() {
  local rc=0
  grep -IoE "$2" "$1" > "$work/hits" || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "止めた: 確かめに失敗しました（grep $rc）" >&2
    exit 1
  fi
  [ "$rc" -eq 1 ] && return 1
  rc=0
  grep -vE "$allowed_hit" "$work/hits" > /dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "止めた: 確かめに失敗しました（grep $rc）" >&2
    exit 1
  fi
  return "$rc"
}
git log main --format=%B > "$work/messages"

fail=0
git log main --format='%ae%n%ce' | sort -u > "$work/emails"
rc=0
grep -Ev "$allowed_email" "$work/emails" > "$work/bad-emails" || rc=$?
if [ "$rc" -gt 1 ]; then
  echo "止めた: 確かめに失敗しました（grep $rc）" >&2
  exit 1
fi
if [ "$rc" -eq 0 ]; then
  echo "止めた: noreply でないメールが残っています（$(wc -l < "$work/bad-emails") 件）" >&2
  fail=1
fi
if scan "$work/messages" '^Claude-Session:'; then
  echo "止めた: commit の文に Claude-Session: が残っています" >&2
  fail=1
fi

deny='/Users/[A-Za-z0-9._-]+/|/home/[a-z][A-Za-z0-9._-]*/|[A-Za-z0-9._%+-]+@(icloud|gmail|me|mac|yahoo|outlook|hotmail)\.com|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.co\.jp'
if [ -n "${PUBLISH_DENY_PATTERNS:-}" ]; then
  while IFS= read -r p; do
    [ -n "$p" ] && deny="$deny|$p"
  done <<< "$PUBLISH_DENY_PATTERNS"
fi
# 全部の版の、全部のファイル（文字のもの）を見る。当たった中身は出さず、ファイル名と件数だけ出す
hits=0
while read -r sha path; do
  git cat-file blob "$sha" > "$work/blob"
  if scan "$work/blob" "$deny"; then
    echo "止めた: 消してはいけない文字の形に当たりました: $path（$sha）" >&2
    hits=$((hits + 1))
  fi
done < <(git rev-list --objects main | git cat-file --batch-check='%(objecttype) %(objectname) %(rest)' | awk '$1 == "blob" { print $2, $3 }')
[ "$hits" -gt 0 ] && fail=1
if scan "$work/messages" "$deny"; then
  echo "止めた: commit の文が、消してはいけない文字の形に当たりました" >&2
  fail=1
fi

if [ -n "${PUBLISH_NOTES_FILE:-}" ]; then
  cp "$PUBLISH_NOTES_FILE" "$work/notes"
  if scan "$work/notes" "$deny"; then
    echo "止めた: リリースの文が、消してはいけない文字の形に当たりました" >&2
    fail=1
  fi
fi

git fetch -q "$public_remote" main:refs/remotes/public/main
tag="${PUBLISH_TAG:-}"
if [ -n "$tag" ]; then
  printf '%s\n' "$tag" > "$work/tag"
  if scan "$work/tag" "$deny"; then
    echo "止めた: タグの名前が、消してはいけない文字の形に当たりました" >&2
    fail=1
  elif ! git check-ref-format "refs/tags/$tag"; then
    echo "止めた: タグの名前が使えません" >&2
    fail=1
  else
    rc=0
    git ls-remote --exit-code --tags "$public_remote" "refs/tags/$tag" > /dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "止めた: 公開側にタグ $tag がもうあります" >&2
      fail=1
    elif [ "$rc" -ne 2 ]; then
      echo "止めた: 公開側のタグを確かめられませんでした（git $rc）" >&2
      fail=1
    fi
  fi
fi
if ! git merge-base --is-ancestor public/main main; then
  echo "止めた: 公開側の main ($(git rev-parse --short public/main)) が、書き換えた履歴の中にありません（強制 push が要る形）" >&2
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo "何も送っていません" >&2
  exit 1
fi

echo "公開側の今の main: $(git rev-parse --short public/main)"
echo "送る先端: $(git rev-parse --short main)（元の $(git -C "$src" rev-parse --short "$commit")）"
echo "公開側に足される commit:"
git log --reverse --format='  %h %s' public/main..main
echo "変わるファイル:"
git diff --stat public/main main | tail -n 50

[ -n "$tag" ] && echo "作るタグ: $tag（$(git rev-parse --short main)）"

if [ "$push" -eq 1 ]; then
  if [ -n "$tag" ]; then
    git tag "$tag" main
    # main とタグを、どちらも入るか、どちらも入らないかにする
    git push --atomic "$public_remote" main:refs/heads/main "refs/tags/$tag:refs/tags/$tag"
  else
    git push "$public_remote" main:refs/heads/main
  fi
  echo "送りました"
else
  echo "送っていません（--push を付けると送ります）"
fi
