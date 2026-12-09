#!/usr/bin/env -S python3 -I
"""gh のふりをする試し用（--feedback-mock-probe）。本物の GitHub は呼ばない。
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

log({"args": args, "unexpected": True})
sys.exit(2)
