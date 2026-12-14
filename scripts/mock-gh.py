#!/usr/bin/env -S python3 -I
"""gh のふりをする試し用（--feedback-mock-probe・--issues-mock-probe）。本物の GitHub は呼ばない。
場面は環境変数 MOCK_GH_SCENARIO、記録の場所は MOCK_GH_LOG（1行1つの JSON。引数と、読んだ標準入力）。"""
import json, os, sys, time

sc = os.environ.get("MOCK_GH_SCENARIO", "ok")
args = sys.argv[1:]

def log(entry):
    with open(os.environ["MOCK_GH_LOG"], "a") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")

if args[:2] == ["auth", "status"]:
    log({"args": args})
    sys.exit(1 if sc == "auth-fail" else 0)

if args[:3] == ["api", "--hostname", "github.com"] and args[4:] == ["--jq", ".state"]:
    print({"repos/test/app/pulls/7": "open", "repos/test/app/pulls/8": "closed"}.get(args[3], "unknown"))
    sys.exit(0)

if args[:3] == ["api", "--hostname", "github.com"] and args[3:4] in (["user"], ["--paginate"]):
    if args[3:] == ["user", "--jq", ".login"]:
        print("self")
    elif args[3:5] == ["--paginate", "--slurp"]:
        row = {"user": {"login": "other"}, "body": "external-text", "id": 3, "updated_at": "today"}
        if args[-1].startswith(("repos/test/app/pulls/8/", "repos/test/app/issues/8/")):
            print("[[]]")
        elif args[-1] == "repos/test/app/pulls/7/comments?per_page=100":
            print(json.dumps([[row], [dict(row, id=4), dict(row, id=5, user={"login": "self"})]]))
        elif args[-1] == "repos/test/app/pulls/7/reviews?per_page=100":
            print(json.dumps([[dict(row, updated_at=None, submitted_at="today", state="CHANGES_REQUESTED", body=None)]]))
        elif args[-1] == "repos/test/app/issues/7/comments?per_page=100":
            print(json.dumps([[row]]))
        else:
            print("bad")
    else:
        sys.exit(1)
    sys.exit(0)

if args[:1] == ["api"]:
    if sc == "early-exit":
        # 本文を読まずに終わる（アプリが閉じた pipe に書いても落ちないことの確かめ）
        log({"args": args})
        sys.exit(1)
    data = sys.stdin.read()
    log({"args": args, "input": json.loads(data)})
    if sc == "api-fail":
        print("HTTP 404", file=sys.stderr)
        sys.exit(1)
    repo = args[args.index("POST") + 1].removeprefix("repos/").removesuffix("/issues")
    if sc == "bad-url":
        print(json.dumps({"html_url": "https://example.com/" + repo + "/issues/7"}))
    elif sc == "bad-number":
        print(json.dumps({"html_url": "https://github.com/" + repo + "/issues/0"}))
    elif sc == "garbage":
        print("not json")
    else:
        print(json.dumps({"number": 7, "html_url": "https://github.com/" + repo + "/issues/7"}))
    sys.exit(0)

if args[:2] == ["issue", "edit"]:
    # 問題報告・要望の画像（--feedback-mock-probe）。--help で --attach を知っているか、本体で本文と添付を受ける
    if args[2:] == ["--help"]:
        log({"args": args})
        print("Flags:\n  -F, --body-file file" + ("" if sc == "attach-unsupported" else "\n  --attach path"))
        sys.exit(0)
    data = sys.stdin.read()
    attached = [args[i + 1] for i, a in enumerate(args) if a == "--attach"]
    log({"args": args, "body": data, "attached": [{"name": os.path.basename(p), "bytes": os.path.getsize(p)} for p in attached]})
    if sc == "attach-fail":
        print("HTTP 403", file=sys.stderr)
        sys.exit(1)
    print("https://github.com/o/r/issues/7")
    sys.exit(0)

if args[:2] in (["issue", "list"], ["issue", "view"]):
    # 残りの作業の issue（--issues-mock-probe、#21）。作り物の2件（親1と子2）
    log({"args": args})
    if sc in ("auth-fail", "issues-fail"):
        print("HTTP 502", file=sys.stderr)
        sys.exit(1)
    if sc == "issues-garbage":
        print("not json")
        sys.exit(0)
    def item(n, parent=None, children=()):
        return {"number": n, "title": "t%d" % n, "state": "OPEN", "url": "https://github.com/o/r/issues/%d" % n,
                "labels": [{"name": "enhancement"}], "body": "- [x] #2 中身" if children else "",
                "parent": parent, "subIssues": {"nodes": list(children), "totalCount": len(children)},
                "subIssuesSummary": {"completed": 0, "total": len(children), "percentCompleted": 0}}
    ref = lambda n: {"number": n, "title": "t%d" % n, "state": "OPEN", "url": "https://github.com/o/r/issues/%d" % n}
    issues = [item(1, children=[ref(2)]), item(2, parent=ref(1))]
    if args[1] == "list":
        print(json.dumps(issues, ensure_ascii=False))
    else:
        print(json.dumps(next(i for i in issues if i["number"] == int(args[2])), ensure_ascii=False))
    sys.exit(0)

log({"args": args, "unexpected": True})
sys.exit(2)
