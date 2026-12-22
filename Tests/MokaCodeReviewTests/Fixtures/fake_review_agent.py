#!/usr/bin/env python3
"""Minimal ACP agent for code-review tests. Usage: fake_review_agent.py <scenario>
Scenarios: review (returns a review object), write (tries to write a file first),
models (advertises models and reports the one in use), read-files (reads two files through the client),
silent (never answers the prompt)."""
import json
import os
import sys

scenario = sys.argv[1] if len(sys.argv) > 1 else "review"
# An optional second argument: a file each session/new and session/set_mode request is appended to, as JSON lines.
record_path = sys.argv[2] if len(sys.argv) > 2 else None


def record(method, params):
    if record_path:
        with open(record_path, "a") as f:
            f.write(json.dumps({"method": method, "params": params}) + "\n")
cwd = os.getcwd()
caps = {}
next_id = 1000
usage_calls = 0
current_model = "model-b"

REVIEW = {
    "schema_version": 1,
    "summary": {"verdict": "clear", "headline": "No supported concern", "change_overview": ["adds a file"],
                "risks": [], "test_gaps": [], "limitations": []},
    "risk": 0,
    "risk_rationale": "nothing to report",
    "findings": [],
}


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
    global next_id
    next_id += 1
    rid = next_id
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    while True:
        msg = read_msg()
        if msg.get("id") == rid and "method" not in msg:
            return msg


while True:
    msg = read_msg()
    method, rid = msg.get("method"), msg.get("id")
    if method == "initialize":
        caps = (msg.get("params") or {}).get("clientCapabilities") or {}
        respond(rid, {"protocolVersion": 1, "agentCapabilities": {"loadSession": False}, "authMethods": []})
    elif method == "session/new":
        cwd = (msg.get("params") or {}).get("cwd", cwd)
        record(method, msg.get("params") or {})
        result = {"sessionId": "s1"}
        if scenario == "modes-ro":
            result["modes"] = {"currentModeId": "auto", "availableModes": [
                {"id": "read-only", "name": "Read Only"}, {"id": "auto", "name": "Auto"}]}
        if scenario == "modes-plan":
            result["modes"] = {"currentModeId": "default", "availableModes": [
                {"id": "default", "name": "Default"}, {"id": "plan", "name": "Plan"}]}
        if scenario == "models":
            result["configOptions"] = [
                {"id": "model", "category": "model", "name": "Model", "currentValue": current_model,
                 "options": [{"value": "model-a", "name": "Model A"}, {"value": "model-b", "name": "Model B"}]},
            ]
        respond(rid, result)
    elif method == "session/set_mode":
        record(method, msg.get("params") or {})
        respond(rid, {})
    elif method == "session/set_config_option" and scenario == "models":
        current_model = (msg.get("params") or {}).get("value", current_model)
        respond(rid, {})
    elif method == "session/prompt":
        if scenario == "silent":
            continue
        usage_calls += 1
        update({"sessionUpdate": "usage_update", "used": 900 * usage_calls, "size": 200000,
                "input_tokens": 500 * usage_calls, "output_tokens": 50 * usage_calls})
        if scenario == "reads":
            # Its own read tool (counted, once per call id), a search, an edit (not a read) and Moka's tool (logged elsewhere).
            for tid, kind, title in [("t1", "read", "Read a.swift"), ("t1", "read", "Read a.swift"),
                                     ("t2", "search", "Grep foo"), ("t3", "edit", "Edit a.swift"),
                                     ("t4", "read", "mcp__moka-review__read_file")]:
                update({"sessionUpdate": "tool_call", "toolCallId": tid, "title": title, "kind": kind,
                        "status": "completed"})
        if scenario == "mcp-approval":
            # Codex's shape: an MCP call announced with its server, then an approval naming only the call id.
            update({"sessionUpdate": "tool_call", "toolCallId": "m1", "title": "moka-review: read_file",
                    "kind": "execute", "status": "in_progress", "rawInput": {"server": "moka-review", "tool": "read_file"}})
            resp = call_client("session/request_permission", {
                "sessionId": "s1", "toolCall": {"toolCallId": "m1", "kind": "execute", "status": "pending"},
                "options": [{"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                            {"optionId": "cancel", "name": "Cancel", "kind": "reject_once"}]})
            outcome = (resp.get("result") or {}).get("outcome", {})
            record("permission", {"answer": outcome.get("optionId") or outcome.get("outcome")})
        if scenario == "write":
            resp = call_client("fs/write_text_file", {"sessionId": "s1",
                                                      "path": os.path.join(cwd, "written.txt"), "content": "x"})
            chunk("write " + ("refused" if "error" in resp else "accepted"))
        else:
            chunk("caps " + json.dumps(caps.get("fs") or {}))
        if scenario == "models":
            chunk("model " + current_model)
        if scenario == "read-files":
            for name in [".env", "a.txt"]:
                resp = call_client("fs/read_text_file", {"sessionId": "s1", "path": os.path.join(cwd, name)})
                chunk("<" + name + ": " + ((resp.get("result") or {}).get("content") or "refused") + ">")
        chunk(json.dumps(REVIEW))
        respond(rid, {"stopReason": "end_turn"})
    elif method == "session/cancel":
        pass
    elif rid is not None:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})
