#!/usr/bin/env -S python3 -I
"""Claude Code のふりをする試し用（171番）。--scenario <名前> で動きを変える。本物の Claude は呼ばない。"""
import datetime, json, os, sys, threading, time

args = sys.argv
sc = args[args.index("--scenario") + 1]
out = sys.stdout.buffer

# 会話の記録（工数の過去の分の推し量りの試し）: CLAUDE_CONFIG_DIR があり、MOCK_CONVERSATION_LOG=1 のときだけ、本物と同じ置き場所
# （<設定フォルダ>/projects/<フォルダごとの名前>/<session_id>.jsonl）に、出した行ごとに timestamp の行を足す。
# 本物には timestamp の無い行もあるので、その形の行も混ぜる。無いとき（家の ~/.claude）には書かない
LOG_DIR = os.environ.get("CLAUDE_CONFIG_DIR") if os.environ.get("MOCK_CONVERSATION_LOG") == "1" else None
def log_line(o):
    if not LOG_DIR: return
    folder = os.path.join(LOG_DIR, "projects", os.getcwd().replace("/", "-"))
    os.makedirs(folder, exist_ok=True)
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    with open(os.path.join(folder, "mock-session.jsonl"), "a") as f:
        f.write(json.dumps({"type": o.get("type"), "sessionId": "mock-session", "timestamp": now}) + "\n")
        f.write(json.dumps({"type": "last-prompt", "sessionId": "mock-session"}) + "\n")

def emit(o):
    out.write(json.dumps(o, ensure_ascii=False).encode() + b"\n"); out.flush()
    log_line(o)

def emit_split(o):
    # 7バイトずつ送る（行の途中・UTF-8 の文字の途中でも切れる）
    data = json.dumps(o, ensure_ascii=False).encode() + b"\n"
    for i in range(0, len(data), 7):
        out.write(data[i:i + 7]); out.flush(); time.sleep(0.0005)

def readline():
    line = sys.stdin.buffer.readline()
    return json.loads(line) if line else None

permission_mode = args[args.index("--permission-mode") + 1] if "--permission-mode" in args else "default"
def init(): emit({"type": "system", "permissionMode": permission_mode, "subtype": "init", "session_id": "mock-session", "claude_code_version": "mock", "tools": ["Bash"]})
def text(t): return {"type": "assistant", "message": {"content": [{"type": "text", "text": t}]}}
def result(err=False): emit({"type": "result", "subtype": "success", "is_error": err, "result": "ok"})
def request(rid, tool, inp, subtype="can_use_tool"):
    emit({"type": "control_request", "request_id": rid, "request": {"subtype": subtype, "tool_name": tool, "input": inp}})

if sc == "judge":
    # 許可の求めを AI に見てもらう1回だけの呼び出し（PermissionJudge.live）のふり。標準入力の文を全部読み、
    # 本物の --output-format json の形（result に AI の答えの文）で返す。旗がそろっていなければ is_error。
    # 文に allow-me があれば「許可してよい・edit」、無ければ「人に回す」と答える
    need = [["-p"], ["--output-format", "json"], ["--tools", ""], ["--strict-mcp-config"], ["--no-session-persistence"],
            ["--disable-slash-commands"], ["--max-turns", "1"], ["--system-prompt"]]
    ok = all(any(args[i:i + len(n)] == n for i in range(len(args))) for n in need)
    prompt = sys.stdin.read()
    ok = ok and "<untrusted>" in prompt and "</untrusted>" in prompt
    allow = "allow-me" in prompt
    answer = {"decision": "allow" if allow else "human", "category": "edit" if allow else "other",
              "why": "ふりの答え", "pros": ["進む"], "cons": ["ふり"]}
    emit({"type": "result", "subtype": "success", "is_error": not ok, "result": "```json\n" + json.dumps(answer, ensure_ascii=False) + "\n```"})
    sys.exit(0)
elif sc == "news":
    # ニュースの要約の1回だけの呼び出し（NewsSummarizer.live）のふり。旗と <untrusted> がそろっていなければ is_error。
    # 記事 [nX] ごとに「要約X」を返す。いいね（liked: の下の「- 」の行）があり、題に like-me があれば score 3、ほかは 0
    import re
    need = [["-p"], ["--output-format", "json"], ["--tools", ""], ["--strict-mcp-config"], ["--no-session-persistence"],
            ["--disable-slash-commands"], ["--max-turns", "1"], ["--system-prompt"]]
    ok = all(any(args[i:i + len(n)] == n for i in range(len(args))) for n in need)
    prompt = sys.stdin.read()
    ok = ok and prompt.startswith("<untrusted>") and prompt.rstrip().endswith("</untrusted>")
    has_liked = re.search(r"^liked:\n- ", prompt, re.M) is not None
    items = []
    for key, title in re.findall(r"^\[(n\d+)\] \([^)]*\) (.*)$", prompt, re.M):
        items.append({"id": key, "summary": "要約" + key[1:], "score": 3 if has_liked and "like-me" in title else 0})
    items.append({"id": "unknown", "summary": "知らない id", "score": 3})
    emit({"type": "result", "subtype": "success", "is_error": not ok, "result": "```json\n" + json.dumps({"items": items}, ensure_ascii=False) + "\n```"})
    sys.exit(0)
elif sc == "mentions":
    # 自分宛てのタスクの1回だけの呼び出し（MentionReader.live）のふり。旗がそろっていなければ is_error。
    # 読む道具だけ許し（送る・書く道具が --allowedTools に無く、--disallowedTools にある）、--strict-mcp-config が無いこと。
    # MOCK_MENTIONS=notion-fail なら Notion を読めなかったと答え、broken なら JSON の無い文を返す。
    # Slack の1件と、同じ Notion のページの別々のメンション2件を返す（題は範囲の始まりの日付つき）
    def value(flag): return args[args.index(flag) + 1] if flag in args else None
    allowed = (value("--allowedTools") or "").split(",")
    denied = (value("--disallowedTools") or "").split(",")
    ok = all(any(args[i:i + len(n)] == n for i in range(len(args))) for n in
             [["-p"], ["--output-format", "json"], ["--tools", ""], ["--permission-mode", "default"], ["--no-session-persistence"],
              ["--disable-slash-commands"], ["--system-prompt"]])
    ok = ok and "--strict-mcp-config" not in args and value("--max-turns") is not None
    ok = ok and "mcp__claude_ai_Slack__slack_search_public_and_private" in allowed and "mcp__claude_ai_Notion__notion-fetch" in allowed
    ok = ok and not any(w in t for t in allowed for w in ("send", "create", "update", "delete"))
    ok = ok and "mcp__claude_ai_Slack__slack_send_message" in denied
    prompt = sys.stdin.read()
    ok = ok and prompt.startswith("見る範囲: ") and prompt.rstrip().endswith(" まで")
    since = prompt[len("見る範囲: "):len("見る範囲: ") + 10]
    mode = os.environ.get("MOCK_MENTIONS", "")
    tasks = [{"source": "slack", "title": "返事 " + since, "detail": "ふり", "link": "https://example.slack.com/archives/C1/p1", "key": "1.000100", "from": "A", "at": "2026-12-17T01:00:00Z"},
             {"source": "notion", "title": "確認1", "detail": "", "link": "https://www.notion.so/page", "key": "block-1", "from": "B", "at": "2026-12-17T02:00:00Z"},
             {"source": "notion", "title": "確認2", "detail": "", "link": "https://www.notion.so/page", "key": "comment-2", "from": "B", "at": "2026-12-17T03:00:00Z"}]
    answer = {"tasks": tasks, "read": {"slack": True, "notion": mode != "notion-fail"}}
    body = "読めませんでした" if mode == "broken" else "```json\n" + json.dumps(answer, ensure_ascii=False) + "\n```"
    emit({"type": "result", "subtype": "success", "is_error": not ok, "result": body})
    sys.exit(0)
elif sc == "pair":
    # 直接の組の試し（178番）: 送られるたびに答える。"ask" を含むと選択肢の質問を出し、届いた答えを発言にする。
    n = 0
    while True:
        m = readline()
        if m is None: break
        if m.get("type") != "user": continue
        init()
        content = m["message"]["content"]
        if isinstance(content, list):
            # 画像つき（195番）: 画像の塊の数と、中身が PNG かを返す
            import base64
            imgs = [b for b in content if b.get("type") == "image"]
            png = all(base64.b64decode(b["source"]["data"]).startswith(b"\x89PNG") and b["source"]["media_type"] == "image/png" for b in imgs)
            emit(text(f"image={len(imgs)} png={png}")); result()
        elif content == "access-settings":
            emit(text(permission_mode)); result()
        elif content == "permission-settings":
            request("perm-access", "Bash", {"command": "ls"})
            readline()
            emit(text("answered")); result()
        elif content == "resume-settings":
            # 会話をやり直したか（続きから開くときだけ --resume が付く）
            emit(text("resume=" + (args[args.index("--resume") + 1] if "--resume" in args else "none"))); result()
        elif content == "role-settings":
            model = args[args.index("--model") + 1] if "--model" in args else "default"
            effort = args[args.index("--effort") + 1] if "--effort" in args else "default"
            emit(text(f"{model}/{effort}")); result()
        elif "つながりの確かめ" in content:
            # 開いたときの ping・pong（#17）: 頼まれた印で、本物の notify.sh を通して Codex に ping を送る（MOCK_NO_PING なら送らない）
            import os, re, subprocess
            tok = re.search(r"ping (\w+)", content).group(1)
            # 宛先は頼みの文のとおり（#26 から役の名前 a・b）
            to = re.search(r"notify\.sh (\w+) 'ping", content).group(1)
            back = re.search(r'notify\.sh (\w+) "pong', content).group(1)
            if not os.environ.get("MOCK_NO_PING"):
                subprocess.run(["bash", os.path.expanduser("~/.claude/agent-dashboard/scripts/notify.sh"), to,
                                f'ping {tok}: これはつながりの確かめです。 bash ~/.claude/agent-dashboard/scripts/notify.sh {back} "pong {tok}"'],
                               stdout=subprocess.DEVNULL)
            emit(text("pinged")); result()
        elif "relay" in m["message"]["content"]:
            # 本物の notify.sh を通す（outbox に置き、アプリが Codex に取り次ぐ。190番）
            import os, subprocess
            rc = subprocess.run(["bash", os.path.expanduser("~/.claude/agent-dashboard/scripts/notify.sh"), "codex", "from-claude"],
                                stdout=subprocess.DEVNULL).returncode
            emit(text(f"relay={rc}")); result()
        elif "settask" in m["message"]["content"]:
            # 本物の set-task.sh を通す（直接の組の作業用の場所に書けるか）
            import os, subprocess
            rc = subprocess.run(["bash", os.path.expanduser("~/.claude/agent-dashboard/scripts/set-task.sh"), "claude", "調べもの", "3/7"]).returncode
            emit(text(f"settask={rc}")); result()
        elif "env" in m["message"]["content"]:
            import os
            e = os.environ
            emit(text("env=" + "|".join(e.get(k, "") for k in ["AGENT_DASHBOARD_PAIR_ID", "AGENT_DASHBOARD_DIR", "AGENT_DASHBOARD_AGENT"])
                      + "|cmux=" + e.get("CMUX_WORKSPACE_ID", ""))); result()
        elif "usetool" in m["message"]["content"]:
            # 道具を使ったふり（284番 画面の末尾）: 文・Bash（2行の命令）・Read・質問（画面には出さない）を1つの発言で
            emit({"type": "assistant", "message": {"content": [
                {"type": "text", "text": "道具を使います"},
                {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "ls -la\necho two", "description": "d"}},
                {"type": "text", "text": "続けます"},
                {"type": "tool_use", "id": "t2", "name": "Read", "input": {"file_path": "/tmp/x.txt"}},
                {"type": "tool_use", "id": "t3", "name": "AskUserQuestion", "input": {"questions": []}}]}})
            result()
        elif "askmulti" in m["message"]["content"]:
            # 複数選べる質問: 届いた答え（選んだ名前の配列）をそのまま発言にする
            n += 1
            request(f"q{n}", "AskUserQuestion", {"questions": [{"question": "好きな色は？", "header": "色", "multiSelect": True,
                                                              "options": [{"label": "青"}, {"label": "水色"}]}]})
            r = readline()
            ans = (r or {}).get("response", {}).get("response", {}).get("updatedInput", {}).get("answers")
            emit(text("answer=" + json.dumps(ans, ensure_ascii=False))); result()
        elif "askdup" in m["message"]["content"]:
            n += 1
            qs = [{"question": "好きな色は？", "header": "色", "multiSelect": False, "options": [{"label": "青"}, {"label": "水色"}]}] * 2
            # 答えを待たない（アプリが断ることだけを試す。開き直すと消える）
            request(f"q{n}", "AskUserQuestion", {"questions": qs})
        elif "ask" in m["message"]["content"]:
            n += 1
            request(f"q{n}", "AskUserQuestion", {"questions": [{"question": "好きな色は？", "header": "色", "multiSelect": False,
                                                              "options": [{"label": "青"}, {"label": "水色"}]}]})
            r = readline()
            ans = (r or {}).get("response", {}).get("response", {}).get("updatedInput", {}).get("answers")
            emit(text("answer=" + json.dumps(ans, ensure_ascii=False))); result()
        else:
            emit(text("pong")); result()
elif sc == "burst":
    readline(); init()
    def spam():
        for _ in range(4000): sys.stderr.write("x" * 500 + "\n")
        sys.stderr.flush()
    th = threading.Thread(target=spam); th.start()
    for i in range(300):
        (emit_split if i % 10 == 0 else emit)(text(f"あいう漢字-{i}"))
    th.join(); result()
    readline()
elif sc == "notice":
    # 状況の知らせ: 1つ目を受けたあと、答えの終わりの前に届いた2つ目の行を、同じ番の中で発言にする
    readline(); init()
    m = readline()
    emit(text("notice:" + (m["message"]["content"] if m else "none"))); result()
    readline()
elif sc == "notice-question":
    # 質問待ちのあいだに知らせが書かれないこと: 許可の確認を出し、次に届いた行の種類を発言にする（248番 必須1）
    readline(); init()
    request("q1", "Bash", {"command": "ls", "description": "d"})
    m = readline()
    emit(text("next=" + (m.get("type", "?") if m else "none"))); result()
    readline()
elif sc == "slow-exit":
    # 入力が閉じても2秒待ってから終わる。起動と終わりの時刻を MOCK_LOG に書く（251番: 開き直すとき前の子の終わりを待つ）
    import os
    def mark(w):
        with open(os.environ["MOCK_LOG"], "a") as f: f.write(f"{w} {os.getpid()} {time.time():.3f}\n")
    mark("start")
    while readline() is not None: pass
    time.sleep(2); mark("exit")
elif sc == "notice-stale":
    # 予約した番が終わって次の番が始まったら、前の番あての知らせは書かれないこと（252番 必須1）
    readline(); init(); result()
    readline()
    m = readline()
    emit(text("next=" + (m["message"]["content"] if m and m.get("type") == "user" else (m or {}).get("type", "none")))); result()
    readline()
elif sc == "ratelimit":
    # 使用量の知らせ: 本物の形（unifiedWindows に 0〜1）と、前の形（utilization を直接）
    readline(); init()
    emit({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "rateLimitType": "five_hour",
          "unifiedWindows": {"five_hour": {"utilization": 0.14, "status": "allowed"}, "seven_day": {"utilization": 0.31, "status": "allowed"}}}})
    emit({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "rateLimitType": "seven_day", "utilization": 80}})
    emit(text("ok")); result()
    readline()
elif sc == "result-then-exit":
    readline(); init(); emit(text("最後の発言")); result()
    sys.exit(0)
elif sc in ("permission", "permission-extra", "permission-extra-reason"):
    readline(); init()
    inp = {"command": "touch x", "description": "d"}
    if sc != "permission": inp["dangerouslyDisableSandbox"] = True
    request("r1", "Bash", inp)
    behaviors = []
    while True:
        msg = readline()
        if msg is None: break
        if msg.get("type") == "control_response":
            behaviors.append(msg["response"]["response"]["behavior"])
            # #130: 拒否の理由（message）も届いたかを見る場面
            reason = " message=" + str(msg["response"]["response"].get("message")) if sc == "permission-extra-reason" else ""
            emit(text("behaviors=" + ",".join(behaviors) + reason)); result()
elif sc == "permission-file":
    # #45: 送られた文（JSON の tool・input）を、そのまま確認として出す。届いた答えの behavior と updatedInput を発言にする
    n = 0
    while True:
        m = readline()
        if m is None: break
        if m.get("type") != "user": continue
        init(); n += 1
        spec = json.loads(m["message"]["content"])
        request(f"f{n}", spec["tool"], spec["input"])
        while True:
            r = readline()
            if r is None: sys.exit(0)
            if r.get("type") == "control_response":
                resp = r["response"]["response"]
                emit(text("behavior=" + resp["behavior"] + " input="
                          + json.dumps(resp.get("updatedInput"), ensure_ascii=False, sort_keys=True))); result()
                break
elif sc == "dup-id":
    readline(); init()
    request("r1", "Bash", {"command": "ls", "description": "d"})
    request("r1", "Bash", {"command": "rm -rf x", "description": "d"})
    time.sleep(30)
elif sc == "unknown":
    readline(); init()
    request("r9", "Bash", {}, subtype="mystery")
    time.sleep(30)
elif sc == "no-read":
    init()
    time.sleep(30)

# ---- 172番で足した場面 ----
import os, select, signal
raw = b""
def read_raw(timeout):
    """os.read で読む（select と合わせるため）。timeout 秒なにも来なければ戻る。None は入力が閉じた"""
    global raw
    lines = []
    while True:
        r, _, _ = select.select([0], [], [], timeout)
        if not r: return lines
        chunk = os.read(0, 1 << 20)
        if not chunk:
            lines.append(None); return lines
        raw += chunk
        while b"\n" in raw:
            l, raw = raw.split(b"\n", 1)
            lines.append(json.loads(l))
def report(lines):
    kinds = [m.get("type") for m in lines if m]
    emit(text("got=" + ",".join(kinds)))

if sc == "stop-queue":
    # 要求を出して3秒読まない → そのあと入力が閉じるまで読み、届いたものを知らせる
    init(); request("r1", "Bash", {"command": "ls", "description": "d"})
    time.sleep(3)
    got = []
    while not got or got[-1] is not None:
        got += read_raw(20)
        if not got: break
    report(got); result()
elif sc == "cancel-queue":
    # 要求を出し、1秒後に取り消す。3秒後から読み、1.5秒なにも来なくなったら届いたものを知らせる
    init(); request("r1", "Bash", {"command": "ls", "description": "d"})
    time.sleep(1)
    emit({"type": "control_cancel_request", "request_id": "r1"})
    time.sleep(2)
    got = read_raw(1.5)
    report(got); result()
    while True:
        more = read_raw(30)
        if not more or more[-1] is None: break
elif sc == "close-stdout":
    init()
    os.close(1)
    time.sleep(60)
elif sc == "ignore-term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    init()
    time.sleep(60)
