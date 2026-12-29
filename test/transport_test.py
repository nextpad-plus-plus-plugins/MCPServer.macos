#!/usr/bin/env python3
"""Transport/protocol test for NppMcpServer v2 (SSE, sessions, resources,
prompts, auth). Drives the standalone harness (test/harness_main.mm) over
real HTTP — no editor needed.

  clang++ -fobjc-arc -std=c++17 -I src test/harness_main.mm src/NppMcpServer.mm \
          -framework Foundation -o /tmp/mcp_harness
  python3 test/transport_test.py /tmp/mcp_harness [port]
"""
import json, socket, subprocess, sys, time

HARNESS = sys.argv[1] if len(sys.argv) > 1 else "/tmp/mcp_harness"
PORT    = int(sys.argv[2]) if len(sys.argv) > 2 else 52798
TOKEN   = "testtoken123"

passed = failed = 0
def check(name, cond, detail=""):
    global passed, failed
    if cond: passed += 1; print(f"[PASS] {name}")
    else:    failed += 1; print(f"[FAIL] {name} {detail}")

def raw_request(data: bytes, timeout=5.0) -> bytes:
    s = socket.create_connection(("127.0.0.1", PORT), timeout=timeout)
    s.sendall(data)
    out = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk: break
            out += chunk
    except socket.timeout:
        pass
    s.close()
    return out

def http(method, headers=None, body=None, path="/mcp"):
    headers = dict(headers or {})
    body = body or b""
    if body: headers["Content-Length"] = str(len(body))
    head = f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    head += "".join(f"{k}: {v}\r\n" for k, v in headers.items())
    resp = raw_request(head.encode() + b"\r\n" + body)
    status = int(resp.split(b" ", 2)[1]) if resp else 0
    hdr_blob, _, payload = resp.partition(b"\r\n\r\n")
    hdrs = {}
    for line in hdr_blob.decode(errors="replace").split("\r\n")[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()
    return status, hdrs, payload

def rpc(method, params=None, rpc_id=1, token=TOKEN, extra_headers=None):
    msg = {"jsonrpc": "2.0", "method": method}
    if rpc_id is not None: msg["id"] = rpc_id
    if params is not None: msg["params"] = params
    headers = {"Content-Type": "application/json"}
    if token is not None: headers["Authorization"] = f"Bearer {token}"
    headers.update(extra_headers or {})
    status, hdrs, payload = http("POST", headers, json.dumps(msg).encode())
    body = json.loads(payload) if payload.strip() else None
    return status, hdrs, body

proc = subprocess.Popen([HARNESS, str(PORT)], stdin=subprocess.PIPE,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    time.sleep(0.6)

    # ── auth & origin ──
    st, _, _ = rpc("ping", token=None);        check("401 without token", st == 401)
    st, _, _ = rpc("ping", token="wrong");     check("401 with bad token", st == 401)
    st, _, _ = rpc("ping", extra_headers={"Origin": "https://evil.example"})
    check("403 cross-origin", st == 403)
    st, _, b = rpc("ping", extra_headers={"Origin": "http://localhost:3000"})
    check("local Origin ok", st == 200 and b.get("result") == {})
    st, _, _ = http("GET", {"Authorization": f"Bearer {TOKEN}"})
    check("GET without event-stream Accept = 405", st == 405)
    st, _, _ = http("POST", {"Authorization": f"Bearer {TOKEN}"}, b"{}", path="/other")
    check("404 for non-/mcp path", st == 404)

    # ── initialize: session + version negotiation ──
    st, hdrs, b = rpc("initialize", {"protocolVersion": "2025-06-18",
                                     "clientInfo": {"name": "pytest"},
                                     "capabilities": {}})
    sess = hdrs.get("mcp-session-id", "")
    r = b.get("result", {})
    check("initialize 200", st == 200)
    check("session id issued", len(sess) == 32, sess)
    check("known protocol echoed", r.get("protocolVersion") == "2025-06-18")
    check("serverInfo from host", r.get("serverInfo", {}).get("version") == "9.9.9-test")
    caps = r.get("capabilities", {})
    check("tools.listChanged on", caps.get("tools", {}).get("listChanged") is True)
    check("resources.subscribe on", caps.get("resources", {}).get("subscribe") is True)

    st, _, b = rpc("initialize", {"protocolVersion": "1999-01-01", "capabilities": {}}, rpc_id=2)
    check("unknown protocol → ours", b["result"]["protocolVersion"] == "2025-06-18")

    # ── tools ──
    st, _, b = rpc("tools/list", rpc_id=3)
    check("tools/list", [t["name"] for t in b["result"]["tools"]] == ["get_status"])
    st, _, b = rpc("tools/call", {"name": "get_status", "arguments": {}}, rpc_id=4)
    check("tools/call ok", b["result"]["isError"] is False and "get_status" in b["result"]["content"][0]["text"])
    st, _, b = rpc("tools/call", {"name": "boom", "arguments": {}}, rpc_id=5)
    check("tools/call error flagged", b["result"]["isError"] is True)
    st, _, b = rpc("nope/nope", rpc_id=6)
    check("unknown method -32601", b["error"]["code"] == -32601)

    # ── notifications from client ──
    status, _, payload = http("POST",
        {"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"},
        json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}).encode())
    check("client notification → 202", status == 202 and not payload.strip())

    # ── resources ──
    st, _, b = rpc("resources/list", rpc_id=7)
    uris = [x["uri"] for x in b["result"]["resources"]]
    check("resources/list", uris == ["nextpad://active-document", "nextpad://workspace"])
    st, _, b = rpc("resources/read", {"uri": "nextpad://workspace"}, rpc_id=8)
    c = b["result"]["contents"][0]
    check("resources/read", c["mimeType"] == "application/json" and "workspace" in c["text"])
    st, _, b = rpc("resources/read", {"uri": "nextpad://bogus"}, rpc_id=9)
    check("unknown resource error", "error" in b)

    # ── prompts ──
    st, _, b = rpc("prompts/list", rpc_id=10)
    check("prompts/list", b["result"]["prompts"][0]["name"] == "stub_prompt")
    st, _, b = rpc("prompts/get", {"name": "stub_prompt"}, rpc_id=11)
    check("prompts/get", b["result"]["messages"][0]["content"]["text"] == "hello")
    st, _, b = rpc("prompts/get", {"name": "bogus"}, rpc_id=12)
    check("unknown prompt error", "error" in b)

    # ── SSE stream + subscription filtering ──
    def open_stream(session=None):
        s = socket.create_connection(("127.0.0.1", PORT), timeout=10)
        head = (f"GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                f"Authorization: Bearer {TOKEN}\r\nAccept: text/event-stream\r\n")
        if session: head += f"Mcp-Session-Id: {session}\r\n"
        s.sendall(head.encode() + b"\r\n")
        buf = b""
        while b"\r\n\r\n" not in buf:
            buf += s.recv(4096)
        return s, buf

    def read_events(s, want, timeout=4.0):
        s.settimeout(timeout)
        buf = b""
        deadline = time.time() + timeout
        events = []
        while time.time() < deadline and len(events) < want:
            try:
                chunk = s.recv(4096)
            except socket.timeout:
                break
            if not chunk: break
            buf += chunk
            while b"\n\n" in buf:
                blob, _, buf = buf.partition(b"\n\n")
                for line in blob.decode(errors="replace").splitlines():
                    if line.startswith("data: "):
                        events.append(json.loads(line[6:]))
        return events

    # Stream A: subscribed session — gets only its uri. Stream B: sessionless — gets all.
    sA, hA = open_stream(session=sess)
    check("SSE headers", b"text/event-stream" in hA)
    sB, _ = open_stream(session=None)
    time.sleep(0.3)
    st, _, b = rpc("resources/subscribe", {"uri": "nextpad://workspace"}, rpc_id=13,
                   extra_headers={"Mcp-Session-Id": sess})
    check("resources/subscribe ok", st == 200 and b.get("result") == {})

    proc.stdin.write(b"update nextpad://active-document\n")
    proc.stdin.write(b"update nextpad://workspace\n")
    proc.stdin.write(b"toolschanged\n")
    proc.stdin.flush()

    evA = read_events(sA, want=2)
    evB = read_events(sB, want=3)
    methodsA = [e["method"] for e in evA]
    methodsB = [e["method"] for e in evB]
    check("subscribed stream: workspace update only (filtered)",
          "notifications/resources/updated" in methodsA and
          all(e.get("params", {}).get("uri") != "nextpad://active-document"
              for e in evA if e["method"] == "notifications/resources/updated"),
          str(evA))
    check("subscribed stream: tools/list_changed broadcast",
          "notifications/tools/list_changed" in methodsA, str(evA))
    check("sessionless stream: gets both updates + toolschanged",
          methodsB.count("notifications/resources/updated") == 2 and
          "notifications/tools/list_changed" in methodsB, str(evB))

    # ── DELETE session closes its stream ──
    st, _, _ = http("DELETE", {"Authorization": f"Bearer {TOKEN}", "Mcp-Session-Id": sess})
    check("DELETE session 200", st == 200)
    sA.settimeout(3.0)
    closed = False
    try:
        while True:
            if not sA.recv(4096): closed = True; break
    except socket.timeout:
        pass
    check("session's stream closed by DELETE", closed)
    sB.close(); sA.close()

    # ── oversized body ──
    st, _, _ = http("POST", {"Authorization": f"Bearer {TOKEN}",
                             "Content-Length": str(20 * 1024 * 1024)}, b"")
    check("413 oversized", st == 413)

finally:
    proc.kill()

print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
