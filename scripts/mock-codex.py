#!/usr/bin/env -S python3 -I
"""codex app-server のふりをする試し用。環境変数ではなく、作業フォルダの名前で場面を決める（CodexConnection は引数を足せないため）。
作業フォルダの名前が場面の名前（例: .../approval）。本物の Codex は呼ばない。"""
import datetime, json, os, select, sys, time

sc = os.path.basename(os.getcwd())
here = os.getcwd()  # 実体のパス（/private/var/...）
out = sys.stdout.buffer
raw = b""

# 会話の記録（工数の過去の分の推し量りの試し）: CODEX_HOME があり、MOCK_CONVERSATION_LOG=1 のときだけ、本物と同じ置き場所
# （<CODEX_HOME>/sessions/年/月/日/rollout-<時刻>-<threadId>.jsonl。threadId はふりの T1）に、出した行ごとに timestamp の行を足す。
# 無いとき（家の ~/.codex）には書かない
LOG_HOME = os.environ.get("CODEX_HOME") if os.environ.get("MOCK_CONVERSATION_LOG") == "1" else None
def log_line(o):
    if not LOG_HOME: return
    now = datetime.datetime.now(datetime.timezone.utc)
    folder = os.path.join(LOG_HOME, "sessions", now.strftime("%Y"), now.strftime("%m"), now.strftime("%d"))
    os.makedirs(folder, exist_ok=True)
    stamp = now.isoformat(timespec="milliseconds").replace("+00:00", "Z")
    with open(os.path.join(folder, "rollout-2026-01-01T00-00-00-T1.jsonl"), "a") as f:
        f.write(json.dumps({"timestamp": stamp, "type": "event_msg", "payload": {"method": o.get("method")}}) + "\n")

def emit(o):
    out.write(json.dumps(o, ensure_ascii=False).encode() + b"\n"); out.flush()
    log_line(o)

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

SANDBOX = {"danger-full-access": {"type": "dangerFullAccess"}, "read-only": {"type": "readOnly", "networkAccess": False},
           "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False, "excludeTmpdirEnvVar": False, "excludeSlashTmp": False}}

def handshake(rate_limits=True, limits=None):
    """initialize → initialized → thread/start か thread/resume（頼まれた保護をそのまま返す。場面によって変える） → account/rateLimits/read
    → model/list（#135。隠すもの・名前の形でないものも混ぜて返す）"""
    m = read(); reply(m, {"userAgent": "mock-codex/0.0", "codexHome": "/tmp", "platformFamily": "unix", "platformOs": "macos"})
    m = read()  # initialized
    m = read()
    p = m["params"]
    if sc.startswith("resume-missing"):
        assert m["method"] == "thread/resume" and p["threadId"] == "T9"
        error = {"code": -32600, "message": "no rollout found for thread id T9"}
        if sc == "resume-missing-code": error["code"] = -32000
        if sc == "resume-missing-other": error["message"] = "no rollout found for thread id T90"
        if sc == "resume-missing-denied": error["message"] = "permission denied"
        response = {"id": m["id"], "error": error}
        if sc == "resume-missing-mixed": response["result"] = {}
        emit(response)
        m = read()
        if not m: sys.exit(0)
        del p["threadId"]
        p["ephemeral"] = False
        assert m["method"] == "thread/start" and m["params"] == p
    global access_settings
    access_settings = "/".join([p["sandbox"], p["approvalPolicy"], p.get("approvalsReviewer", "user")])
    if sc == "instructions":
        # 受け取った指示文を作業フォルダに書く（試しが照らし合わせる）
        with open(os.path.join(here, "start-params.json"), "w") as f:
            json.dump({"method": m.get("method"), "has": "developerInstructions" in p,
                       "developerInstructions": p.get("developerInstructions"),
                       "hasModel": "model" in p, "model": p.get("model")}, f, ensure_ascii=False)
    r = {"thread": {"id": p.get("threadId", "T1")}, "model": "mock-model", "cwd": p["cwd"],
         "sandbox": SANDBOX[p["sandbox"]], "approvalPolicy": p["approvalPolicy"], "approvalsReviewer": p.get("approvalsReviewer", "user")}
    if sc in ("weak-sandbox", "resume-missing-weak"): r["sandbox"] = {"type": "dangerFullAccess"}
    if sc == "network-on": r["sandbox"] = dict(SANDBOX[p["sandbox"]], networkAccess=True)
    if sc == "outside-root": r["sandbox"] = dict(SANDBOX["workspace-write"], writableRoots=["/"])
    if sc == "wrong-cwd": r["cwd"] = "/"
    if sc == "weak-policy": r["approvalPolicy"] = "never"
    if sc == "granular-policy": r["approvalPolicy"] = {"granular": {"sandbox_approval": True, "rules": True, "skill_approval": True, "request_permissions": True, "mcp_elicitations": True}}
    if os.environ.get("MOCK_REJECT_DELEGATION"): r["approvalsReviewer"] = "user"
    if sc == "auto-reviewer": r["approvalsReviewer"] = "auto_review"
    if sc == "resume-mismatch": r["thread"] = {"id": "OTHER"}
    reply(m, r)
    m = read()  # account/rateLimits/read
    if rate_limits:
        reply(m, {"rateLimits": limits or {"primary": {"usedPercent": 12, "windowDurationMins": 300}, "secondary": {"usedPercent": 34, "windowDurationMins": 10080}}})
    m = read()  # model/list
    if m: reply(m, {"data": [{"id": "mock-model", "model": "mock-model", "displayName": "Mock"},
                          {"id": "mock-model-mini", "model": "mock-model-mini", "displayName": "Mock mini"},
                          {"id": "mock-hidden", "model": "mock-hidden", "hidden": True},
                          {"id": "-bad", "model": "-bad"},
                          {"id": "mock-model", "model": "mock-model"}], "nextCursor": None})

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

if sc in ("basic", "resume") or sc.startswith("resume-missing"):
    handshake()
    m = turn_start()
    if sc == "resume-missing": assert m["method"] == "turn/start" and m["params"]["threadId"] == "T1"
    note("thread/tokenUsage/updated", {"threadId": "T1", "turnId": "U1", "tokenUsage": {"last": {"totalTokens": 50}, "modelContextWindow": 200}})
    message("pong"); turn_done(); status("idle")
    read(30)
elif sc in ("image-quota", "image-quota-ok", "image-quota-later", "image-quota-during", "image-quota-unknown", "image-quota-stale", "image-quota-stale-during"):
    # 利用枠を使い切ったあとの画像の生成（本物の 0.153.3 の形: credits・rateLimitReachedType がある）。
    # image-quota は始めから 100%、image-quota-later は番の途中の rateLimits/updated で 100% になる。止める頼み（turn/interrupt）が来たら答える
    # image-quota-during は画像が始まったあとに 100% になる。image-quota-unknown は利用上限に答えない（枠が分からない）。
    # image-quota-stale は 100% のときに、前の番（U0）の画像の始まりが遅れて届く（今の番 U1 は止めない）。
    # image-quota-stale-during は今の番の画像が始まったあと、前の番の始まりが遅れて届き、そのあと 100% になる（今の番を止める）
    def limits(used):
        return {"limitId": "codex", "primary": {"usedPercent": used, "windowDurationMins": 300},
                "secondary": {"usedPercent": 34, "windowDurationMins": 10080},
                "credits": {"hasCredits": True, "unlimited": False, "balance": "10"}, "planType": "plus", "rateLimitReachedType": None}
    handshake(rate_limits=sc != "image-quota-unknown", limits=limits(100 if sc in ("image-quota", "image-quota-stale") else 50))
    turn_start()
    if sc == "image-quota-later":
        note("account/rateLimits/updated", {"rateLimits": limits(100)})
    note("item/started", {"threadId": "T1", "turnId": "U0" if sc == "image-quota-stale" else "U1",
                          "item": {"type": "imageGeneration", "id": "g", "status": "inProgress"}})
    if sc == "image-quota-stale-during":
        note("item/started", {"threadId": "T1", "turnId": "U0", "item": {"type": "imageGeneration", "id": "g0", "status": "inProgress"}})
    if sc in ("image-quota-during", "image-quota-stale-during"):
        note("account/rateLimits/updated", {"rateLimits": limits(100)})
    got = collect_until_quiet(3)
    for g in got:
        if g.get("method") == "turn/interrupt": reply(g, {})
    report([g.get("method", "?") for g in got])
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
elif sc == "filechange-shown":
    # 本物の 0.174.0 の形: ファイル変更の始まり（変える場所と差分）が先に届き、そのあと同じ項目 ID の確認が来る（#121）
    handshake(); turn_start()
    changes = [{"path": here + "/a.swift", "kind": {"type": "update", "move_path": None}, "diff": "@@ -1 +1 @@\n-old\n+new\n"},
               {"path": here + "/b.swift", "kind": {"type": "add"}, "diff": "let b = 1\n"},
               {"path": here + "/c.swift", "kind": {"type": "update", "move_path": here + "/d.swift"}, "diff": ""}]
    note("item/started", {"threadId": "T1", "turnId": "U1", "startedAtMs": 0,
                          "item": {"type": "fileChange", "id": "p1", "changes": changes, "status": "inProgress"}})
    emit({"id": 940, "method": "item/fileChange/requestApproval",
          "params": {"threadId": "T1", "turnId": "U1", "itemId": "p1", "startedAtMs": 0, "reason": "r", "grantRoot": None}})
    status("active", ["waitingOnApproval"])
    got = collect_until_quiet(3)
    note("serverRequest/resolved", {"threadId": "T1", "requestId": 940})
    report([decision(g) for g in got])
    read(30)
elif sc == "filechange-bad":
    # 許可できないファイル変更の確認を並べて出す（#121）
    handshake(); turn_start()
    def started(item_id, changes, thread="T1", turn="U1"):
        note("item/started", {"threadId": thread, "turnId": turn, "startedAtMs": 0,
                              "item": {"type": "fileChange", "id": item_id, "changes": changes, "status": "inProgress"}})
    def ok(name): return [{"path": here + "/" + name, "kind": {"type": "update", "move_path": None}, "diff": "x"}]
    def ask(rid, item_id, **over):
        params = {"threadId": "T1", "turnId": "U1", "itemId": item_id, "startedAtMs": 0, "reason": "r"}
        params.update(over)
        emit({"id": rid, "method": "item/fileChange/requestApproval", "params": params})
    started("p0", ok("a.swift")); ask(950, "p0", grantRoot=here)                       # 書ける場所を広げる求め
    started("p1", [{"path": here + "/\u202eb.swift", "kind": {"type": "add"}, "diff": ""}]); ask(951, "p1")   # 見えない文字
    started("p2", [{"path": here + "/c.swift", "kind": {"type": "add"}, "diff": "", "extra": 1}]); ask(952, "p2")  # 知らない項目
    started("p3", ok("d.swift"), turn="U0"); ask(953, "p3")                             # 別の番の始まり
    started("p4", ok("e.swift"), thread="T2"); ask(954, "p4")                           # 別の会話の始まり
    started("p5", ok("f.swift")); ask(955, "p5", extra="x")                             # 確認に知らない項目
    started("p6", [{"path": here + "/g.swift", "kind": {"type": "rename"}, "diff": ""}]); ask(956, "p6")  # 知らない種類
    started("p7", ok("h.swift"))
    note("item/completed", {"threadId": "T1", "turnId": "U1", "completedAtMs": 0,
                            "item": {"type": "fileChange", "id": "p7", "changes": ok("h.swift"), "status": "completed"}})
    ask(957, "p7")                                                                       # 終わった項目
    started("p8", [{"path": here + "/i\nj.swift", "kind": {"type": "add"}, "diff": ""}]); ask(958, "p8")  # 改行の入った場所
    started("p9", []); ask(959, "p9")                                                    # 空の一覧
    started("pa", [{"path": here + "/k.swift", "kind": {"type": "add", "move_path": here + "/l.swift"}, "diff": ""}]); ask(960, "pa")  # 追加に移し先
    status("active", ["waitingOnApproval"])
    got = collect_until_quiet(3)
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
elif sc in ("question", "secret", "dup-qid", "question-other"):
    handshake(); turn_start()
    q1 = {"id": "q1", "header": "色", "question": "好きな色は？", "isOther": sc == "question-other", "isSecret": sc == "secret",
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
        text = m["params"]["input"][0]["text"]
        # 取り次ぎの受け付け（201番）: "noreply" は返事をせずに終わる。"reject" は turn/start を断る
        if "noreply" in text: sys.exit(0)
        if "reject" in text:
            emit({"id": m["id"], "error": {"code": -32000, "message": "no"}}); continue
        if "fastreply" in text:
            # すばやい返事（302番 必須3）: turn/start の返事より前に、道具の始まりを知らせる
            note("item/started", {"threadId": "T1", "turnId": "U1", "item": {"type": "commandExecution", "id": "c5", "command": "echo fast", "cwd": here, "commandActions": []}})
            reply(m, {"turn": {"id": "U1"}}); status("active")
            message("fast done"); turn_done(); status("idle")
            continue
        if "bare" in text:
            # 受け付けたか分からない返事（209番の回帰。210番）: 作業中を知らせ、識別子だけを返し、3秒たってから答え・終わり・待機を知らせる
            status("active"); emit({"id": m["id"]})
            time.sleep(3)
            message("late"); turn_done(); status("idle")
            continue
        reply(m, {"turn": {"id": "U1"}}); status("active")
        imgs = [i for i in m["params"]["input"] if i.get("type") == "localImage"]
        if text == "access-settings":
            message(access_settings)
        elif text == "role-settings":
            message("codex/" + m["params"].get("effort", "default"))
        elif "つながりの確かめ" in text:
            # 開いたときの ping・pong（#17）: 届いた印で、本物の notify.sh を通して Claude に pong を返す（MOCK_NO_PONG なら返さない）
            import re, subprocess
            tok = re.search(r"ping (\w+)", text).group(1)
            # 返す先は頼みの文のとおり（#26 から役の名前 a・b）
            back = re.search(r'notify\.sh (\w+) "pong', text).group(1)
            if not os.environ.get("MOCK_NO_PONG"):
                subprocess.run(["bash", os.path.expanduser("~/.claude/agent-dashboard/scripts/notify.sh"), back, f"pong {tok}"],
                               stdout=subprocess.DEVNULL)
            message("ponged")
        elif imgs:
            # 画像つき（195番）: localImage の数と、場所にファイルがあるかを返す
            message(f"image={len(imgs)} exists={all(os.path.exists(i['path']) for i in imgs)}")
        elif "draw" in text:
            # 画像の生成（195番）: 今の会話で、保存した画像の完了を知らせる
            png = os.path.join(here, "gen.png")
            with open(png, "wb") as f: f.write(b"\x89PNG\r\n\x1a\n" + b"\0" * 16)
            note("item/completed", {"threadId": "T1", "turnId": "U1", "completedAtMs": 1700000005000,
                                    "item": {"type": "imageGeneration", "id": "g", "status": "completed", "revisedPrompt": "blue circle", "result": "", "savedPath": png}})
        elif "usetool" in text:
            # 道具を使ったふり（284番 画面の末尾）: 命令・ファイルの変更・別の会話の命令（出さない）・発言（道具ではない）
            note("item/started", {"threadId": "T1", "turnId": "U1", "item": {"type": "commandExecution", "id": "c1", "command": "git status", "cwd": here, "commandActions": []}})
            note("item/started", {"threadId": "T1", "turnId": "U1", "item": {"type": "fileChange", "id": "f1", "changes": [{"path": "a.swift", "kind": "update", "diff": ""}, {"path": "b.swift", "kind": "add", "diff": ""}]}})
            note("item/started", {"threadId": "T2", "turnId": "U9", "item": {"type": "commandExecution", "id": "c9", "command": "rm -rf other", "cwd": here, "commandActions": []}})
            note("item/started", {"threadId": "T1", "turnId": "U1", "item": {"type": "agentMessage", "id": "m1", "text": ""}})
            # 別の会話の発言（出さない。302番 必須1）
            note("item/completed", {"threadId": "T2", "turnId": "U9", "completedAtMs": 0, "item": {"type": "agentMessage", "id": "m9", "text": "other thread said"}})
            message("tools done")
        elif "approve" in text:
            n += 1
            approval(940 + n, command="ls")
            status("active", ["waitingOnApproval"])
            r = read(60)
            message("decision=" + (decision(r) if r else "none"))
        elif "slow" in text:
            # 3秒作業中のまま（取り次ぎが、作業中には送らないことを試す。190番）。
            # そのあいだに状況の知らせ（turn/steer）が来たら、受け付けて発言にする（待機中の知らせの試し）
            end = time.time() + 3
            while time.time() < end:
                r = read(max(0.05, end - time.time()))
                if r is None: sys.exit(0)
                if r.get("method") == "turn/steer":
                    reply(r, {"turnId": "U1"})
                    message("steer:" + r["params"]["input"][0]["text"])
            message("slow-done")
        else:
            message("pong")
        turn_done(); status("idle")
elif sc == "image":
    # 画像の生成（200番 必須1・2）: 今の会話 T1 の成功・失敗と、別の会話 T2 の成功。時刻は通知の引数に置く（codex-cli 0.174.0 の型）
    handshake(); turn_start()
    png = os.path.join(here, "gen.png")
    with open(png, "wb") as f: f.write(b"\x89PNG\r\n\x1a\n" + b"\0" * 16)
    def image(thread, item, at):
        note("item/completed", {"threadId": thread, "turnId": "U1", "completedAtMs": at, "item": dict({"type": "imageGeneration", "id": "g"}, **item)})
    image("T2", {"status": "completed", "revisedPrompt": "other", "result": "", "savedPath": png}, 1700000001000)
    image("T1", {"status": "completed", "revisedPrompt": "blue circle", "result": "", "savedPath": png}, 1700000002000)
    image("T1", {"status": "failed", "revisedPrompt": None, "result": "", "failure": {"message": "no"}}, 1700000003000)
    image("T2", {"status": "failed", "revisedPrompt": None, "result": "", "failure": {"message": "no"}}, 1700000004000)
    turn_done(); status("idle")
    read(30)
elif sc == "turn-exit":
    # turn/start を受けたが、返事をせずに終わる（200番 必須1: 届いたか分からない）
    handshake()
    read()
    sys.exit(0)
elif sc in ("turn-null", "turn-bare", "turn-both", "turn-null-error", "turn-empty-error"):
    # turn/start に、受け付けか分からない返事をする（203番 必須2・206番 必須）
    handshake()
    m = read()
    emit({"turn-null": {"id": m["id"], "result": None},
          "turn-bare": {"id": m["id"]},
          "turn-both": {"id": m["id"], "result": {"turn": {"id": "U1"}}, "error": {"code": -32000, "message": "no"}},
          "turn-null-error": {"id": m["id"], "error": None},
          "turn-empty-error": {"id": m["id"], "error": {}}}[sc])
    read(30)
elif sc == "turn-bare-busy":
    # 作業中を知らせ、turn/start に識別子だけ返し、1.5秒あとに答えを終えて待機を知らせる（209番 必須）
    handshake()
    m = read()
    status("active")
    emit({"id": m["id"]})
    time.sleep(1.5)
    message("late"); turn_done(); status("idle")
    read(30)
elif sc == "notice-stale":
    # 予約した番（U1）が終わって次の番（U2）が始まったあと、また同じ番で許可待ちになったあとは、知らせを書かないこと（252番 必須1）
    handshake(); turn_start(); read(1); turn_done(); status("idle")
    m = read(30)
    reply(m, {"turn": {"id": "U2"}})
    note("turn/started", {"threadId": "T1", "turn": {"id": "U2"}})
    status("active")
    r = read(3)
    first = "none" if r == {} else (r.get("method") or "?")
    approval(7, turnId="U2")
    status("active", ["waitingOnApproval"])
    r = read(10)
    second = "none" if r == {} else (r.get("method") or ("response" if "result" in r else "?"))
    status("active")
    message(f"first={first} second={second}")
    note("turn/completed", {"threadId": "T1", "turn": {"id": "U2", "status": "completed"}}); status("idle")
    read(30)
elif sc in ("notice-after-idle", "notice-after-error"):
    # 同じ会話の idle・systemError を受けたあと、turn/completed の前でも、知らせを書かないこと（254番 必須）
    handshake(); turn_start()
    read(1)
    status("idle" if sc == "notice-after-idle" else "systemError")
    r = read(3)
    message("got=" + ("none" if r == {} else (r.get("method") or "?")))
    turn_done()
    read(30)
elif sc == "other-thread-status":
    # 別の会話の idle・番の終わりで、今の会話の状態と番の ID を変えないこと（248番 必須2）
    handshake(); turn_start()
    note("thread/status/changed", {"threadId": "T2", "status": {"type": "idle"}})
    note("turn/completed", {"threadId": "T2", "turn": {"id": "U9", "status": "completed"}})
    note("turn/started", {"threadId": "T2", "turn": {"id": "U9"}})
    r = read(5)
    if r and r.get("method") == "turn/steer":
        reply(r, {"turnId": "U1"})
        message(f"steer-expected={r['params'].get('expectedTurnId')}")
    turn_done(); status("idle")
    read(30)
elif sc == "steer":
    # 状況の知らせ: 作業中の番に turn/steer が来たら、今の番の ID と照らし合わせて受け付け、発言にする
    handshake(); turn_start()
    r = read(30)
    if r and r.get("method") == "turn/steer":
        p = r["params"]
        reply(r, {"turnId": "U1"})
        message(f"steer:{p['input'][0]['text']} expected={p.get('expectedTurnId')}")
    turn_done(); status("idle")
    read(30)
elif sc in ("unsupported-ping", "unsupported-regular", "unsupported-after-tool"):
    handshake()
    turn_start()
    def unsupported(turn_id):
        note("turn/completed", {"threadId": "T1", "turn": {"id": turn_id, "status": "failed",
             "error": {"message": "The model is not supported for this account."}}})
    unsupported("old")
    if sc == "unsupported-after-tool":
        note("item/started", {"threadId": "T1", "turnId": "U1", "item": {"id": "cmd", "type": "commandExecution",
             "command": "echo done", "cwd": here, "commandActions": []}})
    unsupported("U1")
    status("idle")
    m = read(20)
    if m and m.get("method") == "turn/start":
        reply(m, {"turn": {"id": "U2"}})
        message(m["params"].get("model", "missing") + "/" + m["params"]["input"][0]["text"])
        unsupported("U2")
        status("idle")
    read(20)
elif sc == "instructions":
    handshake()
    read(30)
elif sc == "stall":
    # 起動のあと入力を読まない（203番 必須1: 書き始めてから期限切れ）
    handshake()
    time.sleep(60)
elif sc == "no-handshake":
    time.sleep(60)
