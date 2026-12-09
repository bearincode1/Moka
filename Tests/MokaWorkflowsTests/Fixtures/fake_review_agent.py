#!/usr/bin/env python3
"""Minimal ACP agent for code-review tests. Usage: fake_review_agent.py <scenario>
Scenarios: review (returns a review object), write (tries to write a file first),
findings-once <state file> (a blocking finding on feature.txt the first time, clean afterwards)."""
import json
import os
import sys

scenario = sys.argv[1] if len(sys.argv) > 1 else "review"
cwd = os.getcwd()
caps = {}
next_id = 1000
usage_calls = 0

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
        respond(rid, {"sessionId": "s1"})
    elif method == "session/prompt":
        if scenario == "silent":
            continue
        usage_calls += 1
        update({"sessionUpdate": "usage_update", "used": 900 * usage_calls, "size": 200000,
                "input_tokens": 500 * usage_calls, "output_tokens": 50 * usage_calls})
        if scenario == "write":
            resp = call_client("fs/write_text_file", {"sessionId": "s1",
                                                      "path": os.path.join(cwd, "written.txt"), "content": "x"})
            chunk("write " + ("refused" if "error" in resp else "accepted"))
        elif scenario == "review":
            chunk("caps " + json.dumps(caps.get("fs") or {}))
        reply = REVIEW
        if scenario == "findings-once":
            state = sys.argv[2]
            if not os.path.exists(state):
                open(state, "w").close()
                reply = dict(REVIEW, findings=[{
                    "file": "feature.txt", "line": 1, "title": "Unclear content", "comment": "Say what it is.",
                    "rationale": "r", "next_action": "describe the feature", "severity": "high",
                    "category": "correctness", "confidence": 0.9, "excerpt": "feature"}])
        chunk(json.dumps(reply))
        respond(rid, {"stopReason": "end_turn"})
    elif method == "session/cancel":
        pass
    elif rid is not None:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})
