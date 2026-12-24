import sys, json

inp = sys.stdin.buffer
out = sys.stdout.buffer
replies = {}
opened = {}
languages = {}
watched = []

def send(obj):
    body = json.dumps(obj).encode()
    out.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    out.flush()

def read():
    length = None
    while True:
        line = inp.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        k, _, v = line.partition(b":")
        if k.lower() == b"content-length":
            length = int(v)
    return json.loads(inp.read(length))

def rng(l, c, l2, c2):
    return {"start": {"line": l, "character": c}, "end": {"line": l2, "character": c2}}

while True:
    m = read()
    if m is None:
        break
    method = m.get("method")
    mid = m.get("id")
    if method and mid is not None:
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"capabilities": {
                "textDocumentSync": 1, "completionProvider": {"resolveProvider": True}}}})
        elif method == "shutdown":
            send({"jsonrpc": "2.0", "id": mid, "result": None})
        elif method == "textDocument/completion":
            send({"jsonrpc": "2.0", "id": mid, "result": {"isIncomplete": False, "items": [
                {"label": "foo", "kind": 3, "detail": "function foo()", "sortText": "a",
                 "textEdit": {"range": rng(0, 0, 0, 1), "newText": "foo(${1:x})$0"}, "insertTextFormat": 2,
                 "additionalTextEdits": [{"range": rng(0, 5, 0, 5), "newText": "\n\nuse App\\foo;"}]},
                {"label": "$bar", "kind": 6, "data": {"id": 9}}]}})
        elif method == "completionItem/resolve":
            item = m["params"]
            item["additionalTextEdits"] = [{"range": rng(1, 0, 1, 0), "newText": "import %s from %d;\n" % (item["label"], item["data"]["id"])}]
            send({"jsonrpc": "2.0", "id": mid, "result": item})
        elif method == "textDocument/signatureHelp":
            col = m["params"]["position"]["character"]
            send({"jsonrpc": "2.0", "id": mid, "result": None if col == 0 else {
                "activeSignature": 1, "activeParameter": col - 1, "signatures": [
                    {"label": "one(int $a)", "parameters": [{"label": [4, 10]}]},
                    {"label": "two(int $a, string $b)", "parameters": [{"label": "int $a"}, {"label": "string $b"}]}]}})
        elif method == "test/languages":
            send({"jsonrpc": "2.0", "id": mid, "result": languages})
        elif method == "test/watched":
            send({"jsonrpc": "2.0", "id": mid, "result": watched})
        elif method == "textDocument/definition":
            uri = m["params"]["textDocument"]["uri"]
            send({"jsonrpc": "2.0", "id": mid, "result": [{"uri": uri, "range": rng(3, 1, 3, 5)}]})
        elif method == "textDocument/hover":
            send({"jsonrpc": "2.0", "id": mid, "result": {"contents": {"kind": "markdown", "value": "**hi**"}}})
        elif method == "textDocument/documentSymbol":
            send({"jsonrpc": "2.0", "id": mid, "result": [
                {"name": "Foo", "kind": 5, "range": rng(0, 0, 5, 0), "selectionRange": rng(0, 6, 0, 9),
                 "children": [{"name": "run", "kind": 6, "range": rng(1, 0, 2, 0), "selectionRange": rng(1, 4, 1, 7)}]}]})
        elif method == "textDocument/codeAction":
            uri = m["params"]["textDocument"]["uri"]
            diags = m["params"]["context"]["diagnostics"]
            send({"jsonrpc": "2.0", "id": mid, "result": [
                {"title": "Import class Foo", "kind": "quickfix", "isPreferred": True,
                 "edit": {"changes": {uri: [{"range": rng(1, 0, 1, 0), "newText": "use App\\Foo;\n"}]}}},
                {"title": "Generate getter", "kind": "refactor.rewrite", "data": {"id": 7}},
                {"title": "Run fixer", "command": "fake.fix", "arguments": [uri]},
                {"title": "diag count %d" % len(diags), "kind": "source"}]})
        elif method == "codeAction/resolve":
            uri = "file:///tmp/resolved.php"
            send({"jsonrpc": "2.0", "id": mid, "result": {"title": "Generate getter", "kind": "refactor.rewrite",
                  "edit": {"changes": {uri: [{"range": rng(0, 0, 0, 0), "newText": "getter"}]}}}})
        elif method == "workspace/executeCommand":
            uri = m["params"]["arguments"][0]
            send({"jsonrpc": "2.0", "id": "srv-apply-1", "method": "workspace/applyEdit",
                  "params": {"edit": {"changes": {uri: [{"range": rng(0, 0, 0, 5), "newText": "FIXED"}]}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": None})
        elif method == "test/serverReplies":
            send({"jsonrpc": "2.0", "id": mid, "result": replies})
        elif method == "test/never":
            pass
        else:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "nope"}})
    elif method and mid is None:
        if method == "initialized":
            send({"jsonrpc": "2.0", "id": "s1", "method": "window/workDoneProgress/create", "params": {"token": 1}})
            send({"jsonrpc": "2.0", "id": "s2", "method": "workspace/configuration",
                  "params": {"items": [{"section": "demo"}, {"section": "unknown"}]}})
        elif method == "textDocument/didOpen":
            td = m["params"]["textDocument"]
            opened[td["uri"]] = td["version"]
            languages[td["uri"]] = td["languageId"]
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {
                "uri": td["uri"], "diagnostics": [
                    {"range": rng(0, 0, 0, 3), "severity": 2, "message": "text:" + td["text"], "source": "fake"}]}})
        elif method == "textDocument/didChange":
            td = m["params"]["textDocument"]
            send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {
                "uri": td["uri"], "diagnostics": [
                    {"range": rng(0, 0, 0, 1), "message": "v%d:%s" % (td["version"], m["params"]["contentChanges"][0]["text"])}]}})
        elif method == "workspace/didChangeWatchedFiles":
            watched += m["params"]["changes"]
        elif method == "test/crash":
            sys.stderr.write("boom\n"); sys.stderr.flush()
            sys.exit(3)
        elif method == "exit":
            break
    else:
        if mid in ("s1", "s2"):
            replies[mid] = m.get("result")
