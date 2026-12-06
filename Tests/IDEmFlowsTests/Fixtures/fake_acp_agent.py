#!/usr/bin/env python3
"""Fake ACP agent for tests. Usage: fake_acp_agent.py <scenario>
Scenarios: basic, permission, escape, crash, silent, flood, load, usage, flow."""
import json
import os
import sys
import time

scenario = sys.argv[1] if len(sys.argv) > 1 else "basic"
cwd = os.getcwd()
next_id = 1000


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


FLOW_SPEC = """## Goal
Add a feature file.

## Approach
Write feature.txt at the root.

## Changes
- feature.txt: new file

## Tests
- none"""


def prompt_flow(rid, text):
    """Planner prompts: several messages, the spec in the middle (like a planner whose file write was refused).
    Coder prompts: writes feature.txt and replies."""
    if "Plan this task" in text:
        chunk("Let me look at the code.")
        update({"sessionUpdate": "tool_call", "toolCallId": "r1", "title": "Read README.md", "kind": "read",
                "status": "completed"})
        chunk(FLOW_SPEC)
        update({"sessionUpdate": "tool_call", "toolCallId": "r2", "title": "Write SPEC.md", "kind": "edit",
                "status": "failed"})
        chunk("I couldn't write SPEC.md; the spec is above.")
    else:
        with open(os.path.join(cwd, "feature.txt"), "w") as f:
            f.write("feature\n")
        chunk("Implemented feature.txt.")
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


def prompt_flood(rid):
    for i in range(5000):
        chunk("chunk %d" % i)
    respond(rid, {"stopReason": "end_turn"})


def main():
    global cwd
    established = False
    if scenario == "silent":
        while sys.stdin.readline():
            pass
        return
    while True:
        msg = read_msg()
        method, rid = msg.get("method"), msg.get("id")
        if method == "initialize":
            respond(rid, {"protocolVersion": 1,
                          "agentCapabilities": {"loadSession": scenario in ("load", "usage")},
                          "authMethods": []})
            if scenario == "crash":
                sys.stderr.write("boom\n")
                sys.stderr.flush()
                sys.exit(3)
        elif method == "session/new":
            cwd = (msg.get("params") or {}).get("cwd", cwd)
            established = True
            result = {"sessionId": "s1"}
            if scenario == "config":
                result["configOptions"] = [
                    {"id": "model", "category": "model", "name": "Model", "currentValue": "model-b",
                     "options": [{"value": "model-a", "name": "Model A"}, {"value": "model-b", "name": "Model B"}]},
                    {"id": "effort", "category": "thought_level", "name": "Thinking effort", "currentValue": "high",
                     "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
                ]
            respond(rid, result)
        elif method == "session/set_config_option" and scenario == "config":
            respond(rid, {})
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
        elif method == "session/prompt" and scenario == "flow":
            blocks = (msg.get("params") or {}).get("prompt") or []
            prompt_flow(rid, "".join(b.get("text", "") for b in blocks if isinstance(b, dict)))
        elif method == "session/prompt":
            {"permission": prompt_permission, "escape": prompt_escape, "flood": prompt_flood, "usage": prompt_usage,
             "readonly-write": prompt_readonly_write, "readonly-permission": prompt_readonly_permission}.get(
                scenario, prompt_basic)(rid)
        elif method == "session/cancel":
            pass
        elif rid is not None:
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})


main()
