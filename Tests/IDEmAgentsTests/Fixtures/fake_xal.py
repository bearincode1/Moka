#!/usr/bin/env python3
import json
import sys
import time

scenario = sys.argv[1]

def emit(event):
    print(json.dumps(event), flush=True)

emit({"type": "session_started", "provider": "fake", "model": "fake-model", "thinking": "low"})
emit({"type": "assistant_message", "text": sys.argv[-1] if scenario == "echo" else "hello from Xal"})
# What a provider reported for the turn (cache reads included in the input total) and what its last request held in
# context.
USAGE = {"totalInputTokens": 120, "cacheReadInputTokens": 80, "cacheWriteInputTokens": 0, "outputTokens": 15}
if scenario == "slow":
    time.sleep(30)
elif scenario == "fail":
    emit({"type": "turn_failed", "message": "fake failure",
          "usage": {"totalInputTokens": 60, "cacheReadInputTokens": 20, "cacheWriteInputTokens": 0, "outputTokens": 5},
          "context": USAGE})
    sys.exit(7)
else:
    emit({"type": "turn_ended", "usage": USAGE, "context": USAGE})
