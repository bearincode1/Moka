#!/usr/bin/env python3
"""Fake ACP agent for tests. Usage: fake_acp_agent.py <scenario>
Scenarios: basic, permission, escape, crash, silent, flood, load, usage."""
import json
import os
import subprocess
import sys
import time

scenario = sys.argv[1] if len(sys.argv) > 1 else "basic"
cwd = os.getcwd()
next_id = 1000
client_capabilities = {}


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def respond(rid, result):
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def update(u):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": u}})


def chunk(text):
    update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})


def read_msg():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    return json.loads(line)


def call_client(method, params):
    """Send a request to the client and block until its response arrives."""
    global next_id
    next_id += 1
    rid = next_id
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    while True:
        msg = read_msg()
        if msg.get("id") == rid and "method" not in msg:
            return msg


def prompt_basic(rid):
    chunk("Hello ")
    chunk("from ")
    chunk("fake agent")
    path = os.path.join(cwd, "a.php")
    with open(path, "w") as f:
        f.write("<?php echo 1;")
    update({"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Edit a.php", "kind": "edit",
            "status": "pending",
            "content": [{"type": "diff", "path": path, "oldText": None, "newText": "<?php echo 1;"}],
            "locations": [{"path": path, "line": 1}]})
    update({"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed"})
    respond(rid, {"stopReason": "end_turn"})


fix_count = 0


def prompt_fixer(rid, msg):
    """A review-round agent: appends a line to a.php on every prompt and drafts a reply to comment c2. A prompt
    containing WAIT works until the client cancels; REPLYONLY only drafts the reply; TOOLAFTER runs a tool after
    drafting it."""
    global fix_count
    blocks = (msg.get("params") or {}).get("prompt") or []
    text = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
    fix_count += 1
    if "REPLYONLY" not in text:
        path = os.path.join(cwd, "a.php")
        with open(path, "a") as f:
            f.write("\n// fix %d" % fix_count)
    if "HOLD" in text:
        # Works until the test creates .release in the worktree.
        while not os.path.exists(os.path.join(cwd, ".release")):
            time.sleep(0.05)
    if "WAIT" in text:
        chunk("Working...")
        while True:
            m = read_msg()
            if m.get("method") == "session/cancel":
                respond(rid, {"stopReason": "cancelled"})
                return
    chunk("Fixed.\n```reply c2\nI'd keep it.\n```")
    if "TOOLAFTER" in text:
        update({"sessionUpdate": "tool_call", "toolCallId": "t9", "title": "Run tests", "kind": "execute",
                "status": "pending"})
        update({"sessionUpdate": "tool_call_update", "toolCallId": "t9", "status": "completed"})
        chunk("Done.")
    respond(rid, {"stopReason": "end_turn"})


def prompt_permission(rid):
    resp = call_client("session/request_permission", {
        "sessionId": "s1",
        "toolCall": {"toolCallId": "t2", "title": "Write approved.txt", "kind": "edit", "status": "pending"},
        "options": [{"optionId": "allow", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]})
    outcome = (resp.get("result") or {}).get("outcome", {})
    if outcome.get("outcome") == "selected":
        call_client("fs/write_text_file", {"sessionId": "s1", "path": os.path.join(cwd, "approved.txt"),
                                          "content": "ok"})
        respond(rid, {"stopReason": "end_turn"})
    else:
        chunk("cancelled")
        respond(rid, {"stopReason": "cancelled"})


CLAUDE_QUESTION = {
    "mode": "form", "sessionId": "s1", "toolCallId": "q1", "message": "Which database?",
    "requestedSchema": {"type": "object", "properties": {
        "question_0": {"type": "string", "title": "Database", "oneOf": [
            {"const": "MySQL", "title": "MySQL", "description": "What you use today"},
            {"const": "Postgres", "title": "Postgres"}]},
        "question_0_custom": {"type": "string", "title": "Other"}}}}


def prompt_question(rid):
    """Asks one question the way the Claude adapter does, if the client takes forms, and repeats the reply it got."""
    if not ((client_capabilities.get("elicitation") or {}).get("form") is not None):
        chunk("no forms")
        respond(rid, {"stopReason": "end_turn"})
        return
    resp = call_client("elicitation/create", CLAUDE_QUESTION)
    chunk("got " + json.dumps(resp.get("result") or resp.get("error"), sort_keys=True))
    respond(rid, {"stopReason": "end_turn"})


late_reply = None


def prompt_question_late(rid, msg):
    """Codex's background question: the turn ends without waiting for it. The next prompt repeats the reply it got."""
    global late_reply
    if late_reply is not None:
        chunk(late_reply + " | " + msg["params"]["prompt"][0]["text"])
        respond(rid, {"stopReason": "end_turn"})
        return
    global next_id
    next_id += 1
    ask = next_id
    send({"jsonrpc": "2.0", "id": ask, "method": "elicitation/create",
          "params": dict(CLAUDE_QUESTION, _meta={"codex": {"delivery": "async"}})})
    time.sleep(0.3)
    chunk("I asked.")
    respond(rid, {"stopReason": "end_turn"})
    while True:
        reply = read_msg()
        if reply.get("id") == ask:
            break
    late_reply = "error" if "error" in reply else json.dumps(reply.get("result"))


def prompt_question_withdrawn(rid):
    """Asks, then withdraws the question before it is answered."""
    global next_id
    next_id += 1
    ask = next_id
    send({"jsonrpc": "2.0", "id": ask, "method": "elicitation/create", "params": CLAUDE_QUESTION})
    time.sleep(0.5)
    send({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": ask}})
    while read_msg().get("id") != ask:
        pass
    chunk("withdrawn")
    while not os.path.exists(os.path.join(cwd, ".release")):
        time.sleep(0.05)
    respond(rid, {"stopReason": "end_turn"})


def prompt_escape(rid):
    resp = call_client("fs/write_text_file", {"sessionId": "s1", "path": os.path.join(cwd, "..", "outside.txt"),
                                             "content": "x"})
    if "error" in resp:
        chunk("error: " + resp["error"].get("message", ""))
    else:
        chunk("written")
    respond(rid, {"stopReason": "end_turn"})


def prompt_readonly_write(rid):
    resp = call_client("fs/write_text_file", {"sessionId": "s1", "path": os.path.join(cwd, "written.txt"),
                                             "content": "x"})
    if "error" in resp:
        chunk("write refused: " + resp["error"].get("message", ""))
    else:
        chunk("write accepted")
    respond(rid, {"stopReason": "end_turn"})


def prompt_readonly_permission(rid):
    for tool_id, kind in (("t3", "edit"), ("t4", "read")):
        resp = call_client("session/request_permission", {
            "sessionId": "s1",
            "toolCall": {"toolCallId": tool_id, "title": kind + " a.php", "kind": kind, "status": "pending"},
            "options": [{"optionId": "allow", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]})
        outcome = (resp.get("result") or {}).get("outcome", {})
        chunk(kind + " " + (outcome.get("optionId") or outcome.get("outcome", "none")))
    respond(rid, {"stopReason": "end_turn"})


def prompt_readonly_mcp(rid):
    # Codex's shape: the call is announced with its MCP server, then its approval names only the call id.
    for tool_id, raw in (("m1", {"server": "moka-review", "tool": "read_file"}),
                         ("m2", {"server": "other-server", "tool": "read_file"}),
                         ("x1", {"command": "ls ~"})):
        update({"sessionUpdate": "tool_call", "toolCallId": tool_id, "title": tool_id, "kind": "execute",
                "status": "in_progress", "rawInput": raw})
    for tool_id in ("m1", "m2", "x1"):
        resp = call_client("session/request_permission", {
            "sessionId": "s1", "_meta": {"is_mcp_tool_approval": True},
            "toolCall": {"toolCallId": tool_id, "kind": "execute", "status": "pending"},
            "options": [{"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                        {"optionId": "cancel", "name": "Cancel", "kind": "reject_once"}]})
        outcome = (resp.get("result") or {}).get("outcome", {})
        chunk(tool_id + " " + (outcome.get("optionId") or outcome.get("outcome", "none")) + ";")
    respond(rid, {"stopReason": "end_turn"})


usage_calls = 0
usage_state = sys.argv[2] if scenario == "usage" and len(sys.argv) > 2 else None


def load_usage_calls():
    if usage_state and os.path.exists(usage_state):
        with open(usage_state) as f:
            return int(f.read().strip() or 0)
    return usage_calls


def save_usage_calls(n):
    global usage_calls
    usage_calls = n
    if usage_state:
        with open(usage_state, "w") as f:
            f.write(str(n))


def usage_snapshot():
    """The session's cumulative counts after `usage_calls` prompts: every prompt adds 1000 input (400 cached) and
    100 output tokens."""
    n = usage_calls
    return {"sessionUpdate": "usage_update", "used": 1200 + n * 1000, "size": 200000,
            "input_tokens": 1000 * n, "output_tokens": 100 * n, "cached_input_tokens": 400 * n,
            "cost": {"amount": 0.01 * n, "currency": "USD"}}


def prompt_usage(rid):
    """Reports usage like a real agent: a cumulative snapshot of the session, sent twice (a duplicate must not
    count), with the context window and the cumulative cost."""
    save_usage_calls(load_usage_calls() + 1)
    update(usage_snapshot())
    update(usage_snapshot())
    chunk("Hello from fake agent")
    respond(rid, {"stopReason": "end_turn"})


def save_servers(msg):
    """The MCP servers a "script" session was given, one JSON line for each time it was opened, in <argv[2]>.mcp."""
    if len(sys.argv) > 2 and sys.argv[1] == "script":
        with open(sys.argv[2] + ".mcp", "a") as f:
            f.write(json.dumps([s["name"] for s in (msg.get("params") or {}).get("mcpServers", [])]) + "\n")


def prompt_script(rid, msg):
    """Answers each prompt with the next step of the JSON list in argv[2] (kept across processes in <argv[2]>.n), and
    logs what it was sent to <argv[2]>.log, one JSON line a prompt. A step: {"say": text, "error": {...}} or
    {"say": text, "usage": {...}, "stop": reason}, either with "sh": a command to run in the session's folder first."""
    path = sys.argv[2]
    n = int(open(path + ".n").read()) if os.path.exists(path + ".n") else 0
    with open(path + ".n", "w") as f:
        f.write(str(n + 1))
    with open(path + ".log", "a") as f:
        f.write(json.dumps("\n".join(b.get("text", "") for b in msg["params"]["prompt"])) + "\n")
    steps = json.load(open(path))
    step = steps[min(n, len(steps) - 1)]
    if "sh" in step:
        subprocess.run(step["sh"], shell=True, cwd=cwd, stdout=subprocess.DEVNULL, check=True)
    if "say" in step:
        chunk(step["say"])
    if "error" in step:
        send({"jsonrpc": "2.0", "id": rid, "error": step["error"]})
        return
    result = {"stopReason": step.get("stop", "end_turn")}
    if "usage" in step:
        result["usage"] = step["usage"]
    respond(rid, result)


def prompt_flood(rid):
    for i in range(5000):
        chunk("chunk %d" % i)
    respond(rid, {"stopReason": "end_turn"})


def main():
    global cwd, client_capabilities
    established = False
    if scenario == "silent":
        while sys.stdin.readline():
            pass
        return
    while True:
        msg = read_msg()
        method, rid = msg.get("method"), msg.get("id")
        if method == "initialize":
            client_capabilities = (msg.get("params") or {}).get("clientCapabilities") or {}
            respond(rid, {"protocolVersion": 1,
                          "agentCapabilities": {"loadSession": scenario in ("load", "usage", "script")},
                          "authMethods": []})
            if scenario == "crash-once" and not os.path.exists(sys.argv[2]):
                open(sys.argv[2], "w").close()
                sys.stderr.write("first run fails\n")
                sys.stderr.flush()
                sys.exit(3)
            if scenario == "crash":
                sys.stderr.write("boom\n")
                sys.stderr.flush()
                sys.exit(3)
        elif method == "session/new":
            cwd = (msg.get("params") or {}).get("cwd", cwd)
            established = True
            save_servers(msg)
            result = {"sessionId": "s1"}
            if scenario in ("config", "script"):
                result["configOptions"] = [
                    {"id": "model", "category": "model", "name": "Model", "currentValue": "model-b",
                     "options": [{"value": "model-a", "name": "Model A"}, {"value": "model-b", "name": "Model B"}]},
                    {"id": "effort", "category": "thought_level", "name": "Thinking effort", "currentValue": "high",
                     "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
                ]
            respond(rid, result)
        elif method == "session/set_config_option" and scenario in ("config", "script"):
            if scenario == "script":
                with open(sys.argv[2] + ".log", "a") as f:
                    f.write(json.dumps("set %s %s" % (msg["params"]["configId"], msg["params"]["value"])) + "\n")
            respond(rid, {})
        elif method == "session/load" and scenario == "script":
            save_servers(msg)
            cwd = (msg.get("params") or {}).get("cwd", cwd)
            respond(rid, {"configOptions": [
                {"id": "model", "category": "model", "name": "Model", "currentValue": "model-b",
                 "options": [{"value": "model-a", "name": "Model A"}, {"value": "model-b", "name": "Model B"}]}]})
        elif method == "session/load":
            cwd = (msg.get("params") or {}).get("cwd", cwd)
            established = True
            if scenario == "usage":
                save_usage_calls(load_usage_calls())
                update(usage_snapshot())  # the session's counts so far: history, not work to count again
            else:
                chunk("replayed 1")
                chunk("replayed 2")
            respond(rid, {})
        elif method == "session/prompt" and scenario == "load" and (
                not established or (msg.get("params") or {}).get("sessionId") != "s1"):
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "no established session"}})
        elif method == "session/prompt" and scenario == "echo-context":
            chunk(json.dumps(msg["params"]["prompt"]))
            respond(rid, {"stopReason": "end_turn"})
        elif method == "session/prompt" and scenario in ("echo", "crash-once"):
            blocks = (msg.get("params") or {}).get("prompt") or []
            first = next((b.get("text", "") for b in blocks if b.get("type") == "text"), "")
            chunk(first)
            respond(rid, {"stopReason": "end_turn"})
        elif method == "session/prompt":
            {"permission": prompt_permission, "question": prompt_question, "question-withdrawn": prompt_question_withdrawn, "question-late": lambda r: prompt_question_late(r, msg), "escape": prompt_escape, "fixer": lambda r: prompt_fixer(r, msg), "flood": prompt_flood, "script": lambda r: prompt_script(r, msg), "usage": prompt_usage,
             "readonly-write": prompt_readonly_write, "readonly-permission": prompt_readonly_permission,
             "readonly-mcp": prompt_readonly_mcp}.get(
                scenario, prompt_basic)(rid)
        elif method == "session/cancel":
            pass
        elif rid is not None:
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})


main()
