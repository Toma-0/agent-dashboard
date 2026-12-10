#!/usr/bin/env -S python3 -I
"""codex-merge-watch.py の試し（#39・#74）。本物の GitHub は呼ばず、gh のふりをする小さな台本を使う。
使い方: python3 scripts/test-codex-merge-watch.py   （合格なら終わりの番号 0）"""
import json, os, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
WATCH = os.path.join(HERE, "codex-merge-watch.py")
REPO = "o/r"
BOT = {"login": "chatgpt-codex-connector[bot]", "type": "Bot"}
# 本物のリアクションの API では、同じ bot が type: User で返る（2026-12-10、PR #104 で確認）
BOT_REACTOR = {"login": "chatgpt-codex-connector[bot]", "type": "User"}
ME = {"login": "someone", "type": "User"}

# gh のふり: 場面（state.json）を読み、呼ばれた引数を log に1行ずつ書く
FAKE = r'''#!/usr/bin/env python3
import json, os, sys
state = json.load(open(os.environ["FAKE_STATE"]))
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as f:
    f.write(json.dumps(args) + "\n")
assert args[0] == "api"
args = args[1:]
method = "GET"
if args[0] == "-X":
    method, args = args[1], args[2:]
path = args[0].split("?")[0]
from urllib.parse import parse_qs, urlsplit
page = int(parse_qs(urlsplit(args[0]).query).get("page", ["1"])[0])
calls = state.setdefault("calls", {})
calls[path] = calls.get(path, 0) + 1
json.dump(state, open(os.environ["FAKE_STATE"], "w"))
def out(v):
    print(json.dumps(v)); sys.exit(0)
pr = "repos/o/r/pulls/5"
if path == pr and method == "GET":
    heads = state["heads"]
    out({"state": state.get("pr_state", "open"), "draft": state.get("draft", False),
         "head": {"sha": heads[min(calls[path], len(heads)) - 1]}})
if path == pr + "/merge" and method == "PUT":
    if state.get("merge_fail"):
        print("HTTP 409", file=sys.stderr); sys.exit(1)
    out({"merged": True})
if path == "repos/o/r/issues/5/comments" and method == "POST":
    out({"id": 99, "created_at": "2026-12-09T10:00:00Z", "body": "@codex review"})
if path.startswith("repos/o/r/commits/") and path.endswith("/status") and method == "GET":
    sha = path.split("/")[4]
    out({"sha": sha, "statuses": state.get("statuses", {}).get(sha, [])})
lists = {
    "repos/o/r/issues/5/comments": state.get("comments", []),
    "repos/o/r/issues/5/reactions": state.get("pr_reactions", []),
    "repos/o/r/issues/comments/99/reactions": state.get("request_reactions", []),
    "repos/o/r/issues/comments/11/reactions": state.get("request_reactions", []),
    "repos/o/r/pulls/5/comments": state.get("review_comments", []),
    "repos/o/r/pulls/5/reviews": state.get("reviews", []),
}
if path in lists:
    out(lists[path][(page - 1) * 100: page * 100])
print("unexpected " + path, file=sys.stderr); sys.exit(1)
'''

failures = []


def check(ok, label):
    print(("OK  " if ok else "NG  ") + label)
    if not ok:
        failures.append(label)


def run(state, *extra):
    with tempfile.TemporaryDirectory() as d:
        fake = os.path.join(d, "gh")
        with open(fake, "w") as f:
            f.write(FAKE)
        os.chmod(fake, 0o755)
        state_path, log_path = os.path.join(d, "state.json"), os.path.join(d, "log")
        with open(state_path, "w") as f:
            json.dump(state, f)
        open(log_path, "w").close()
        env = dict(os.environ, CODEX_WATCH_GH=fake, FAKE_STATE=state_path, FAKE_LOG=log_path)
        p = subprocess.run([sys.executable, WATCH, REPO, "5", "--interval", "0", "--timeout", "0.2", *extra],
                           capture_output=True, text=True, env=env)
        calls = [json.loads(line) for line in open(log_path)]
    merges = [c for c in calls if "PUT" in c]
    return p.returncode, merges, p.stdout + p.stderr, calls


REQUEST = {"id": 11, "created_at": "2026-12-09T10:00:00Z", "body": "@codex review\n\n---\nfooter", "user": ME}
OLD_REQUEST = {"id": 10, "created_at": "2026-12-09T09:00:00Z", "body": "@codex review", "user": ME}
THUMB = {"content": "+1", "user": BOT_REACTOR, "created_at": "2026-12-09T10:05:00Z"}
OLD_THUMB = {"content": "+1", "user": BOT_REACTOR, "created_at": "2026-12-09T09:05:00Z"}


def summary(sha, status="completed", updated="2026-12-09T10:06:00Z"):
    """Codex のまとめのコメント（レビューした commit が入る）"""
    state = {"code_review": {"commit_sha": sha, "has_any_findings": False, "status": status}}
    return {"id": 50, "user": BOT, "created_at": "2026-12-09T08:00:00Z", "updated_at": updated,
            "body": "<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 " + json.dumps(state) + " -->\nCodex"}


SUMMARY = summary("aaaaaaa1")
base = {"heads": ["aaaaaaa1"], "comments": [SUMMARY, OLD_REQUEST, REQUEST]}

code, merges, out, _ = run(dict(base, pr_reactions=[THUMB]), "--merge")
check(code == 0 and len(merges) == 1 and "sha=aaaaaaa1" in merges[0] and "merge_method=squash" in merges[0],
      f"依頼より後の 👍 で、先頭の sha を付けてマージを1回頼む（{code} {merges}）")

code, merges, _, _ = run(dict(base, request_reactions=[THUMB]), "--merge")
check(code == 0 and len(merges) == 1, f"依頼のコメントに付いた 👍 でもよい（{code}）")

code, merges, _, _ = run(dict(base, pr_reactions=[THUMB]))
check(code == 0 and merges == [], f"--merge が無いときは判定だけで、マージしない（{code} {merges}）")

code, merges, _, _ = run(dict(base, pr_reactions=[OLD_THUMB]), "--merge")
check(code == 5 and merges == [], f"前の依頼への古い 👍 は数えない（時間切れ。{code}）")

code, merges, _, _ = run(dict(base, pr_reactions=[{"content": "+1", "user": ME, "created_at": "2026-12-09T10:05:00Z"}]), "--merge")
check(code == 5 and merges == [], f"人の 👍 は数えない（{code}）")

finding = {"user": BOT, "created_at": "2026-12-09T10:04:00Z", "body": "P2 ..."}
code, merges, out, _ = run(dict(base, pr_reactions=[THUMB], review_comments=[finding]), "--merge")
check(code == 2 and merges == [] and "1 件" in out, f"依頼より後の行ごとの指摘があればマージしない（{code}）")

old_finding = dict(finding, created_at="2026-12-09T09:04:00Z")
code, merges, _, _ = run(dict(base, pr_reactions=[THUMB], review_comments=[old_finding]), "--merge")
check(code == 0 and len(merges) == 1, f"前の依頼への古い指摘は数えない（{code}）")

review = {"user": BOT, "submitted_at": "2026-12-09T10:04:00Z", "body": "<!-- codex-code-review-finding:v1 -->"}
code, merges, _, _ = run(dict(base, pr_reactions=[THUMB], reviews=[review]), "--merge")
check(code == 2 and merges == [], f"指摘の印があるレビューでもマージしない（{code}）")

code, merges, _, _ = run(dict(base, heads=["aaaaaaa1", "bbbbbbb2"], pr_reactions=[THUMB]), "--merge")
check(code == 4 and merges == [], f"見張りのあいだに先頭が変わったらマージしない（{code}）")

code, merges, _, _ = run(dict(base, comments=[]), "--merge")
check(code == 3 and merges == [], f"依頼が無ければ見張らない（{code}）")

code, merges, _, calls = run(dict(base, comments=[], request_reactions=[THUMB]), "--request", "--merge")
posted = [c for c in calls if "POST" in c]
check(code == 0 and len(posted) == 1 and "body=@codex review" in posted[0] and len(merges) == 1,
      f"--request で依頼を1回書き、その依頼への 👍 でマージする（{code} {posted}）")

code, merges, _, _ = run(dict(base, pr_state="closed"), "--merge")
check(code == 6 and merges == [], f"閉じた PR は見張らない（{code}）")

code, merges, _, _ = run(dict(base, pr_reactions=[THUMB], merge_fail=True), "--merge")
check(code == 7 and len(merges) == 1, f"マージに失敗したら 7 で終わる（{code}）")

many = [dict(OLD_REQUEST, id=1000 + i) for i in range(100)] + [REQUEST, SUMMARY]
code, merges, _, _ = run(dict(base, comments=many, request_reactions=[THUMB]), "--merge")
check(code == 0 and len(merges) == 1, f"2ページ目の依頼も読む（{code}）")

# 前に書いた依頼のレビューが、今の先頭の commit のものか（Codex の P1）
code, merges, out, _ = run(dict(base, heads=["bbbbbbb2"], pr_reactions=[THUMB]), "--merge")
check(code == 3 and merges == [] and "--request" in out,
      f"依頼のあとに push した先頭には、前の 👍 を使わない（{code} {merges}）")

code, merges, _, _ = run(dict(base, comments=[OLD_REQUEST, REQUEST], pr_reactions=[THUMB]), "--merge")
check(code == 3 and merges == [], f"まとめのコメントが無く、レビューした commit が分からなければマージしない（{code}）")

code, merges, _, _ = run(dict(base, comments=[summary("aaaaaaa1", status="in_progress"), REQUEST], pr_reactions=[THUMB]), "--merge")
check(code == 3 and merges == [], f"まとめがレビュー中のままなら認めない（{code}）")

code, merges, _, _ = run(dict(base, comments=[summary("bbbbbbb2", updated="2026-12-09T09:00:00Z"),
                                              dict(SUMMARY, id=51, updated_at="2026-12-09T10:07:00Z"), REQUEST],
                              pr_reactions=[THUMB]), "--merge")
check(code == 0 and len(merges) == 1, f"まとめが2つあれば、一番新しく書き換えた方を使う（{code}）")

fake_summary = dict(SUMMARY, user=ME)
code, merges, _, _ = run(dict(base, heads=["bbbbbbb2"], comments=[summary("aaaaaaa1"), dict(fake_summary, body=SUMMARY["body"].replace("aaaaaaa1", "bbbbbbb2"), updated_at="2026-12-09T11:00:00Z"), REQUEST],
                              pr_reactions=[THUMB]), "--merge")
check(code == 3 and merges == [], f"人が書いたまとめの形のコメントは使わない（{code}）")

code, merges, _, _ = run(dict(base, heads=["bbbbbbb2"], comments=[SUMMARY], request_reactions=[THUMB]), "--request", "--merge")
check(code == 0 and len(merges) == 1 and "sha=bbbbbbb2" in merges[0],
      f"--request なら、新しく書いた依頼への 👍 でマージする（まとめは前の commit のままでよい。{code}）")

# --request でも、PR に付いた 👍 は前の commit のレビューかもしれない（Codex の P1）
code, merges, _, _ = run(dict(base, heads=["bbbbbbb2"], comments=[SUMMARY], pr_reactions=[THUMB]), "--request", "--merge")
check(code == 5 and merges == [],
      f"--request でも、まとめが前の commit のままなら PR の 👍 でマージしない（{code} {merges}）")

code, merges, _, _ = run(dict(base, heads=["bbbbbbb2"], comments=[summary("bbbbbbb2")], pr_reactions=[THUMB]), "--request", "--merge")
check(code == 0 and len(merges) == 1 and "sha=bbbbbbb2" in merges[0],
      f"--request で、まとめが今の先頭のレビューなら PR の 👍 でマージする（{code} {merges}）")

# #74: 👍 は login で見る。draft と Mac のビルドの印（--require-status）
code, merges, _, _ = run(dict(base, pr_reactions=[dict(THUMB, user={"login": "codex-fan", "type": "User"})]), "--merge")
check(code == 5 and merges == [], f"login に codex を含む人の 👍 は数えない（{code}）")

code, merges, _, _ = run(dict(base, pr_reactions=[dict(THUMB, user=BOT)]), "--merge")
check(code == 0 and len(merges) == 1, f"type: Bot で返った 👍 も数える（{code}）")

code, merges, out, _ = run(dict(base, draft=True, pr_reactions=[THUMB]), "--merge")
check(code == 8 and merges == [] and "draft" in out, f"draft の PR はマージしない（{code} {merges}）")

code, merges, _, _ = run(dict(base, draft=True, pr_reactions=[THUMB]))
check(code == 0 and merges == [], f"--merge が無ければ draft でも判定だけ 0 で終わる（{code}）")

MAC = {"context": "mac-build", "state": "success"}
code, merges, _, _ = run(dict(base, pr_reactions=[THUMB], statuses={"aaaaaaa1": [MAC]}),
                         "--merge", "--require-status", "mac-build")
check(code == 0 and len(merges) == 1 and "sha=aaaaaaa1" in merges[0],
      f"先頭に mac-build の success があればマージする（{code} {merges}）")

code, merges, out, _ = run(dict(base, pr_reactions=[THUMB]), "--merge", "--require-status", "mac-build")
check(code == 8 and merges == [] and "mac-build" in out, f"mac-build の印が無ければマージしない（{code} {merges}）")

for bad in ({"context": "mac-build", "state": "failure"}, {"context": "mac-build", "state": "pending"},
            {"context": "other", "state": "success"}):
    code, merges, _, _ = run(dict(base, pr_reactions=[THUMB], statuses={"aaaaaaa1": [bad]}),
                             "--merge", "--require-status", "mac-build")
    check(code == 8 and merges == [], f"mac-build が success でなければマージしない（{bad}: {code}）")

code, merges, _, _ = run(dict(base, heads=["bbbbbbb2"], comments=[summary("bbbbbbb2"), REQUEST], pr_reactions=[THUMB],
                              statuses={"aaaaaaa1": [MAC]}), "--merge", "--require-status", "mac-build")
check(code == 8 and merges == [], f"前の commit に付いた mac-build の印は使わない（{code}）")

print("合格" if not failures else f"不合格: {len(failures)} 件")
sys.exit(0 if not failures else 1)
