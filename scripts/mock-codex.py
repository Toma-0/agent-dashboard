#!/usr/bin/env -S python3 -I
"""codex app-server のふりをする試し用。環境変数ではなく、作業フォルダの名前で場面を決める（CodexConnection は引数を足せないため）。
作業フォルダの名前が場面の名前（例: .../approval）。本物の Codex は呼ばない。"""
import json, os, select, sys, time

sc = os.path.basename(os.getcwd())
here = os.getcwd()  # 実体のパス（/private/var/...）
out = sys.stdout.buffer
raw = b""

def emit(o):
    out.write(json.dumps(o, ensure_ascii=False).encode() + b"\n"); out.flush()

def read(timeout=30):
    """1行読む。timeout 秒来なければ {}、入力が閉じたら None"""
    global raw
    while b"\n" not in raw:
        r, _, _ = select.select([0], [], [], timeout)
        if not r: return {}
        chunk = os.read(0, 1 << 20)
        if not chunk: return None
        raw += chunk
    line, raw = raw.split(b"\n", 1)
    return json.loads(line)

def reply(msg, result): emit({"id": msg["id"], "result": result})
def note(method, params): emit({"method": method, "params": params})
def status(t, flags=None):
    s = {"type": t}
    if t == "active": s["activeFlags"] = flags or []
    note("thread/status/changed", {"threadId": "T1", "status": s})
def message(text): note("item/completed", {"threadId": "T1", "turnId": "U1", "completedAtMs": 0, "item": {"type": "agentMessage", "id": "m", "text": text}})
def turn_done(st="completed"): note("turn/completed", {"threadId": "T1", "turn": {"id": "U1", "status": st}})

SANDBOX = {"read-only": {"type": "readOnly", "networkAccess": False},
           "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False, "excludeTmpdirEnvVar": False, "excludeSlashTmp": False}}

def handshake(rate_limits=True):
    """initialize → initialized → thread/start か thread/resume（頼まれた保護をそのまま返す。場面によって変える） → account/rateLimits/read"""
    m = read(); reply(m, {"userAgent": "mock-codex/0.0", "codexHome": "/tmp", "platformFamily": "unix", "platformOs": "macos"})
    m = read()  # initialized
    m = read()
    p = m["params"]
    r = {"thread": {"id": p.get("threadId", "T1")}, "model": "mock-model", "cwd": p["cwd"],
         "sandbox": SANDBOX[p["sandbox"]], "approvalPolicy": p["approvalPolicy"], "approvalsReviewer": "user"}
    if sc == "weak-sandbox": r["sandbox"] = {"type": "dangerFullAccess"}
    if sc == "network-on": r["sandbox"] = dict(SANDBOX[p["sandbox"]], networkAccess=True)
    if sc == "outside-root": r["sandbox"] = dict(SANDBOX["workspace-write"], writableRoots=["/"])
    if sc == "wrong-cwd": r["cwd"] = "/"
    if sc == "weak-policy": r["approvalPolicy"] = "never"
    if sc == "granular-policy": r["approvalPolicy"] = {"granular": {"sandbox_approval": True, "rules": True, "skill_approval": True, "request_permissions": True, "mcp_elicitations": True}}
    if sc == "auto-reviewer": r["approvalsReviewer"] = "auto_review"
    if sc == "resume-mismatch": r["thread"] = {"id": "OTHER"}
    reply(m, r)
    m = read()  # account/rateLimits/read
    if rate_limits:
        reply(m, {"rateLimits": {"primary": {"usedPercent": 12, "windowDurationMins": 300}, "secondary": {"usedPercent": 34, "windowDurationMins": 10080}}})

def turn_start(m=None, timeout=30):
    m = m or read(timeout)
    reply(m, {"turn": {"id": "U1"}})
    status("active")
    return m

def report(got):
    message("got=" + ",".join(got)); turn_done(); status("idle")

def collect_until_quiet(t=1.5):
    """届いたものを、t 秒なにも来なくなるまで集める。turn/start には返事をする（期限切れにしない）"""
    got = []
    while True:
        m = read(t)
        if m is None or m == {}: return got
        if m.get("method") == "turn/start": reply(m, {"turn": {"id": "U2"}}); continue
        got.append(m)

def decision(m):
    if "error" in m: return str(m["error"].get("code"))
    return m.get("result", {}).get("decision", "?")

def approval(rid, **over):
    params = {"threadId": "T1", "turnId": "U1", "itemId": "i", "startedAtMs": 0, "kind": "command", "command": "touch x", "cwd": here, "reason": "r"}
    params.update(over)
    for k in [k for k, v in over.items() if v is ...]: del params[k]
    emit({"id": rid, "method": "item/commandExecution/requestApproval", "params": params})

if sc in ("basic", "resume"):
    handshake()
    m = turn_start()
    note("thread/tokenUsage/updated", {"threadId": "T1", "turnId": "U1", "tokenUsage": {"last": {"totalTokens": 50}, "modelContextWindow": 200}})
    message("pong"); turn_done(); status("idle")
    read(30)
elif sc in ("approval", "approval-extra", "filechange"):
    handshake(); turn_start()
    if sc == "filechange":
        emit({"id": 900, "method": "item/fileChange/requestApproval", "params": {"threadId": "T1", "turnId": "U1", "itemId": "i", "startedAtMs": 0, "reason": "r"}})
    elif sc == "approval-extra":
        approval(900, additionalPermissions={"network": True})
    else:
        approval(900)
    status("active", ["waitingOnApproval"])
    got = collect_until_quiet(3)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": 900})
    report([decision(g) for g in got])
    read(30)
elif sc == "approval-bad":
    # 許可できない形を並べて出す: 場所が無い・別の場所・種類の型ちがい・種類が無い・空の命令・判断の一覧が一覧でない
    handshake(); turn_start()
    approval(911, cwd=...)
    approval(912, cwd="/")
    approval(913, kind=5)
    approval(914, kind=...)
    approval(915, command="  ")
    approval(916, availableDecisions="accept")
    status("active", ["waitingOnApproval"])
    got = collect_until_quiet(3)
    report([decision(g) for g in got])
    read(30)
elif sc in ("question", "secret", "dup-qid"):
    handshake(); turn_start()
    q1 = {"id": "q1", "header": "色", "question": "好きな色は？", "isOther": False, "isSecret": sc == "secret",
          "options": [{"label": "青", "description": ""}, {"label": "水色", "description": ""}]}
    q2 = {"id": "q1" if sc == "dup-qid" else "q2", "header": "大きさ", "question": "大きさは？", "isOther": False, "isSecret": False,
          "options": [{"label": "大", "description": ""}, {"label": "小", "description": ""}]}
    emit({"id": "req-s1", "method": "item/tool/requestUserInput", "params": {"threadId": "T1", "turnId": "U1", "itemId": "i", "questions": [q1, q2], "isBlocking": True, "autoResolutionMs": None}})
    status("active", ["waitingOnUserInput"])
    got = collect_until_quiet(3)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": "req-s1"})
    report([json.dumps(g.get("result", g.get("error", {}).get("code")), ensure_ascii=False, sort_keys=True) for g in got])
    read(30)
elif sc == "cancel-queue":
    # 確認を出したあと読まずにいて（相手の書き込みが詰まる）、1.5秒後に片づいた知らせを出す。さらに2秒後から読み、届いた答えを知らせる
    handshake(); turn_start()
    approval(920, command="ls")
    time.sleep(1.5)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": 920})
    time.sleep(2)
    got = collect_until_quiet(1.5)
    report([decision(g) for g in got])
    read(30)
elif sc == "other-thread":
    # 同じ作業場所で、別の会話・会話 ID が無い・型ちがいの確認と質問を混ぜる。別の会話の「片づいた」知らせも混ぜる。正しい会話の確認は 933 だけ
    handshake(); turn_start()
    approval(930, threadId="T2")
    approval(931, threadId=...)
    approval(932, threadId=5)
    q = {"id": "q1", "header": "色", "question": "好きな色は？", "isOther": False, "isSecret": False, "options": [{"label": "青", "description": ""}]}
    emit({"id": "req-o", "method": "item/tool/requestUserInput", "params": {"threadId": "T2", "turnId": "U9", "itemId": "i", "questions": [q], "isBlocking": True, "autoResolutionMs": None}})
    approval(933, command="ls")
    note("serverRequest/resolved", {"threadId": "T2", "requestId": 933})
    status("active", ["waitingOnApproval"])
    got = collect_until_quiet(3)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": 933})
    report([str(g.get("id")) + ":" + decision(g) for g in got])
    read(30)
elif sc == "unknown-method":
    handshake()
    emit({"id": 777, "method": "account/chatgptAuthTokens/refresh", "params": {}})
    # 起動は利用上限を待たないので、-32601 の返事より先に turn/start が届くことがある
    ok, turn = False, None
    while not ok:
        m = read(5)
        if not m: break
        if m.get("method") == "turn/start": turn = m; continue
        ok = m.get("id") == 777 and m.get("error", {}).get("code") == -32601
    turn_start(turn)
    message("unknown-replied=" + str(bool(ok))); turn_done(); status("idle")
    read(30)
elif sc == "cancelled":
    handshake(); turn_start()
    approval(901, command="ls")
    time.sleep(0.5)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": 901})
    got = collect_until_quiet(2)
    report([decision(g) for g in got])
    read(30)
elif sc == "dup-id":
    handshake(); turn_start()
    approval(5, command="ls")
    approval(5, command="rm -rf x")
    time.sleep(30)
elif sc == "turn-error":
    handshake()
    m = read()
    emit({"id": m["id"], "error": {"code": -32000, "message": "no"}})
    read(30)
elif sc == "no-turn-reply":
    handshake()
    read()  # turn/start に返事をしない
    time.sleep(60)
elif sc == "no-ratelimit-reply":
    handshake(rate_limits=False)
    turn_start(timeout=60)  # 試しは期限（30秒）を過ぎてから送る
    message("pong"); turn_done(); status("idle")
    read(30)
elif sc in ("weak-sandbox", "network-on", "outside-root", "wrong-cwd", "weak-policy", "granular-policy", "auto-reviewer", "resume-mismatch"):
    handshake()
    m = read(10)
    if m and m.get("method") == "turn/start": message("turn-start-sent")
    read(30)
elif sc == "pair":
    # 直接の組の試し（178番）: 送られるたびに答える。"approve" を含むとコマンドの確認を出し、届いた判断を発言にする
    handshake()
    n = 0
    while True:
        m = read(120)
        if not m: break
        if m.get("method") != "turn/start": continue
        reply(m, {"turn": {"id": "U1"}}); status("active")
        text = m["params"]["input"][0]["text"]
        if "approve" in text:
            n += 1
            approval(940 + n, command="ls")
            status("active", ["waitingOnApproval"])
            r = read(60)
            message("decision=" + (decision(r) if r else "none"))
        else:
            message("pong")
        turn_done(); status("idle")
elif sc == "no-handshake":
    time.sleep(60)
