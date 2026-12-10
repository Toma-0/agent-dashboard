#!/usr/bin/env -S python3 -I
"""Codex のレビューの 👍 を見張り、指摘が無ければマージする（#39・#74。親 #36）。

決まり（#36 のコメント、2026-12-09）:
- commit 役がこの台本で PR を見張り、自分でマージする。#74 からは、Actions のワークフロー
  （.github/workflows/codex-merge.yml）も --merge --require-status mac-build でこの台本を動かす。
- PR に `@codex review` と書く（--request）か、すでに書いた一番新しい依頼を使う。
- 名前に codex を含む bot が、その依頼より後に 👍 を付けた（PR か依頼のコメントに）。しかも、依頼より後に
  その bot からの指摘（行ごとの指摘・指摘を含むレビュー）が無い。このときを「アプルーブ扱い」にする。
- マージは、見張りを始めたときの PR の先頭の commit が変わっていないときだけ（マージの API に sha を渡す）。
- --request を付けないとき（前に書いた依頼を使うとき）は、その依頼が今の先頭の commit へのものとは限らない。
  Codex のまとめのコメント（codex-review-state）に書かれた、レビューした commit が今の先頭と同じときだけ認める。
  確かめられなければ、--request で依頼し直す（3 で終わる）。
- --request のときも、PR に付いた 👍 は前の commit のレビューが遅れて付いたものかもしれない。今書いた依頼のコメントへの
  👍 でなければ、まとめのレビューした commit が今の先頭と同じになるまで待つ。
- 指摘があればマージしない。決まった時間（既定 30 分）たっても何も無ければマージしない。
- --merge のとき、draft の PR はマージしない。--require-status を付けたときは、先頭の commit にその名前の
  status が success で付いているときだけマージする（Mac でのビルドが通った印。Actions では Swift を組み立てられないため）。
- 本物の 👍 は、リアクションの API で送り主が type: User で返る（2026-12-10、PR #104 で確認）。なので 👍 は login で見る。

使い方:
  codex-merge-watch.py OWNER/REPO 番号 [--request] [--merge] [--method squash|merge|rebase]
                       [--require-status 名前] [--timeout 秒] [--interval 秒]
  --merge を付けないときは、判定だけして終わる（マージしない）。

終わりの番号:
  0 アプルーブ扱い（--merge ならマージした） / 2 指摘がある
  3 依頼が見つからない・前の依頼のレビューが今の先頭の commit のものと確かめられない
  4 先頭の commit が変わった（もう一度依頼する） / 5 時間切れ / 6 PR が開いていない
  7 マージに失敗した / 8 マージの条件がそろっていない（draft・--require-status の印が無い）
  1 gh の失敗など

試しは scripts/test-codex-merge-watch.py（本物の GitHub は呼ばない）。
環境変数 CODEX_WATCH_GH で gh の代わりを渡せる（試し用）。
"""
import argparse, json, os, re, subprocess, sys, time

REQUEST = "@codex review"
FINDING_MARK = "codex-code-review-finding"
STATE_MARK = re.compile(r"codex-review-state:v1 (\{.*?\})\s*-->", re.S)


class GhError(Exception):
    pass


def gh(*args, fields=None, method=None):
    cmd = [os.environ.get("CODEX_WATCH_GH", "gh"), "api"]
    if method:
        cmd += ["-X", method]
    cmd += list(args)
    for key, value in (fields or {}).items():
        cmd += ["-f", f"{key}={value}"]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        # gh の出力は本文を含むことがあるので出さない
        raise GhError(f"gh api {args[0]} が失敗しました（終了 {result.returncode}）")
    try:
        return json.loads(result.stdout) if result.stdout.strip() else None
    except ValueError:
        raise GhError(f"gh api {args[0]} の答えを読めませんでした")


def pages(path):
    """per_page=100 で、ページを順に読む（--paginate は途中で止まることがあるため）"""
    items, page = [], 1
    sep = "&" if "?" in path else "?"
    while True:
        batch = gh(f"{path}{sep}per_page=100&page={page}") or []
        items += batch
        if len(batch) < 100:
            return items
        page += 1


def is_codex_bot(user):
    login = (user or {}).get("login", "")
    return (user or {}).get("type") == "Bot" and "codex" in login.lower()


def is_codex_reactor(user):
    """リアクションの送り主。本物は type: User で返るので login で見る（人の login には [ ] を使えない）"""
    login = (user or {}).get("login", "")
    return login.endswith("[bot]") and "codex" in login.lower()


def has_success_status(repo, sha, context):
    """commit に、その名前の status が success で付いているか（同じ名前は一番新しいものだけを見る）"""
    combined = gh(f"repos/{repo}/commits/{sha}/status?per_page=100") or {}
    return any(s.get("context") == context and s.get("state") == "success" for s in combined.get("statuses") or [])


def latest_request(repo, number):
    comments = pages(f"repos/{repo}/issues/{number}/comments")
    found = [c for c in comments if (c.get("body") or "").strip().startswith(REQUEST)]
    return max(found, key=lambda c: c["created_at"]) if found else None


def reviewed_sha(repo, number):
    """Codex のまとめのコメント（一番新しく書き換えたもの）にある、コードレビューをした commit。無い・読めなければ None"""
    summaries = []
    for c in pages(f"repos/{repo}/issues/{number}/comments"):
        if not is_codex_bot(c.get("user")):
            continue
        m = STATE_MARK.search(c.get("body") or "")
        if m:
            summaries.append((c.get("updated_at") or c.get("created_at") or "", m.group(1)))
    if not summaries:
        return None
    try:
        review = json.loads(max(summaries)[1]).get("code_review") or {}
    except (ValueError, AttributeError):
        return None
    sha = review.get("commit_sha")
    return sha if isinstance(sha, str) and review.get("status") == "completed" else None


def thumbs_up_after(repo, number, request):
    """依頼より後に、codex の bot が付けた 👍 があるか。（PR に付いたか, 依頼のコメントに付いたか）の組で返す"""
    since = request["created_at"]

    def thumbs(path):
        return any(r.get("content") == "+1" and is_codex_reactor(r.get("user")) and r.get("created_at", "") >= since
                   for r in pages(path))

    return (thumbs(f"repos/{repo}/issues/{number}/reactions"),
            thumbs(f"repos/{repo}/issues/comments/{request['id']}/reactions"))


def findings_after(repo, number, request):
    """依頼より後の、codex の bot からの指摘の数（行ごとの指摘と、指摘の印があるレビュー）"""
    since = request["created_at"]
    count = sum(1 for c in pages(f"repos/{repo}/pulls/{number}/comments")
                if is_codex_bot(c.get("user")) and c.get("created_at", "") >= since)
    count += sum(1 for r in pages(f"repos/{repo}/pulls/{number}/reviews")
                 if is_codex_bot(r.get("user")) and (r.get("submitted_at") or "") >= since
                 and FINDING_MARK in (r.get("body") or ""))
    return count


def main(argv):
    p = argparse.ArgumentParser(description="Codex の 👍 を見張り、指摘が無ければマージする")
    p.add_argument("repo")
    p.add_argument("number", type=int)
    p.add_argument("--request", action="store_true", help="PR に @codex review を書いてから見張る")
    p.add_argument("--merge", action="store_true", help="アプルーブ扱いになったらマージする")
    p.add_argument("--method", choices=["squash", "merge", "rebase"], default="squash")
    p.add_argument("--require-status", metavar="名前",
                   help="--merge のとき、先頭の commit にこの名前の status が success で付いているときだけマージする")
    p.add_argument("--timeout", type=float, default=1800)
    p.add_argument("--interval", type=float, default=30)
    a = p.parse_args(argv)
    repo, number = a.repo, a.number

    try:
        pr = gh(f"repos/{repo}/pulls/{number}")
        if pr.get("state") != "open":
            print(f"PR #{number} は開いていません")
            return 6
        head = pr["head"]["sha"]
        if a.request:
            request = gh(f"repos/{repo}/issues/{number}/comments", method="POST", fields={"body": REQUEST})
        else:
            request = latest_request(repo, number)
            if request is None:
                print(f"PR #{number} に「{REQUEST}」の依頼が見つかりません（--request で書けます）")
                return 3
        print(f"PR #{number} を見張ります（先頭 {head[:7]}、依頼 {request['created_at']}）")

        deadline = time.monotonic() + a.timeout
        while True:
            pr = gh(f"repos/{repo}/pulls/{number}")
            if pr.get("state") != "open":
                print(f"PR #{number} は開いていません")
                return 6
            if pr["head"]["sha"] != head:
                print(f"PR #{number} の先頭の commit が変わりました（{head[:7]} → {pr['head']['sha'][:7]}）。もう一度依頼してください")
                return 4
            found = findings_after(repo, number, request)
            if found:
                print(f"PR #{number} に Codex の指摘が {found} 件あります。マージしません")
                return 2
            on_pr, on_request = thumbs_up_after(repo, number, request)
            if a.request and on_request:
                # 今書いた依頼のコメントへの 👍 は、その依頼への返事
                break
            if on_pr or on_request:
                # PR の 👍 や前に書いた依頼への 👍 は、前の commit へのものかもしれない。レビューした commit を確かめる
                if reviewed_sha(repo, number) == head:
                    break
                if not a.request:
                    print(f"PR #{number}: 一番新しい依頼のレビューが、今の先頭の commit（{head[:7]}）のものと確かめられません。"
                          "--request で依頼し直してください")
                    return 3
                # --request のときは、まとめが今の先頭のレビューになるまで待つ
            if time.monotonic() >= deadline:
                print(f"PR #{number}: {int(a.timeout)} 秒たっても Codex の 👍 も指摘もありません。マージしません")
                return 5
            time.sleep(a.interval)

        if not a.merge:
            print(f"PR #{number} は Codex の 👍 で、指摘はありません（アプルーブ扱い）。--merge が無いのでマージしません")
            return 0
        if pr.get("draft"):
            print(f"PR #{number} は draft なのでマージしません")
            return 8
        if a.require_status and not has_success_status(repo, head, a.require_status):
            print(f"PR #{number}: 先頭の commit（{head[:7]}）に {a.require_status} の印（success）がありません。マージしません")
            return 8
        try:
            # sha を渡すと、先頭が変わっていたらマージされない
            gh(f"repos/{repo}/pulls/{number}/merge", method="PUT", fields={"sha": head, "merge_method": a.method})
        except GhError:
            print(f"PR #{number} をマージできませんでした（先頭が変わった・衝突・権限など）")
            return 7
        print(f"PR #{number} をマージしました（{a.method}、先頭 {head[:7]}）")
        return 0
    except GhError as e:
        print(str(e), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
