#!/usr/bin/env python3
"""Live end-to-end test: drives the REAL Nextpad++ instance over MCP HTTP.

Preconditions (the orchestrator sets these up):
  • plugin installed, ini: port 52701, token e2etoken-9c1f4ab2d7e3, autostart=1,
    all four scopes on, pluginmsg_whitelist=NppMCP
  • fixtures mcp-keeper.txt / mcp-a.txt / mcp-b.txt opened in the app
  • shortcuts.xml seeded with macro "MCP E2E Probe" (inserts MACRO_RAN)

The test only mutates ITS OWN fixture buffers (never the user's tabs), and
closes what it created.
"""
import json, socket, sys, time

PORT  = 52701
TOKEN = "e2etoken-9c1f4ab2d7e3"
FIX   = sys.argv[1] if len(sys.argv) > 1 else "."
A     = f"{FIX}/mcp-a.txt"
B     = f"{FIX}/mcp-b.txt"
KEEPER= f"{FIX}/mcp-keeper.txt"

passed = failed = 0
def check(name, cond, detail=""):
    global passed, failed
    if cond: passed += 1; print(f"[PASS] {name}")
    else:    failed += 1; print(f"[FAIL] {name} :: {str(detail)[:300]}")

def http(method, headers=None, body=b"", path="/mcp", timeout=10.0):
    headers = dict(headers or {})
    if body: headers["Content-Length"] = str(len(body))
    head = f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    head += "".join(f"{k}: {v}\r\n" for k, v in headers.items())
    s = socket.create_connection(("127.0.0.1", PORT), timeout=timeout)
    s.sendall(head.encode() + b"\r\n" + body)
    out = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk: break
            out += chunk
    except socket.timeout:
        pass
    s.close()
    status = int(out.split(b" ", 2)[1]) if out else 0
    hdr_blob, _, payload = out.partition(b"\r\n\r\n")
    hdrs = {}
    for line in hdr_blob.decode(errors="replace").split("\r\n")[1:]:
        if ":" in line:
            k, v = line.split(":", 1); hdrs[k.strip().lower()] = v.strip()
    return status, hdrs, payload

SESSION = None
_rpc_id = 0
def rpc(method, params=None, token=TOKEN):
    global _rpc_id
    _rpc_id += 1
    msg = {"jsonrpc": "2.0", "id": _rpc_id, "method": method}
    if params is not None: msg["params"] = params
    h = {"Content-Type": "application/json"}
    if token: h["Authorization"] = f"Bearer {token}"
    if SESSION: h["Mcp-Session-Id"] = SESSION
    st, hdrs, payload = http("POST", h, json.dumps(msg).encode())
    return st, hdrs, (json.loads(payload) if payload.strip() else None)

def tool(name, args=None):
    """tools/call → (isError, parsed-JSON-payload)"""
    st, _, b = rpc("tools/call", {"name": name, "arguments": args or {}})
    if st != 200 or not b or "result" not in b:
        return True, {"transport_error": st, "body": b}
    res = b["result"]
    try:
        payload = json.loads(res["content"][0]["text"])
    except Exception:
        payload = {"raw": res["content"][0]["text"]}
    return bool(res.get("isError")), payload

# ── wait for the autostarted server ──
deadline = time.time() + 30
up = False
while time.time() < deadline:
    try:
        socket.create_connection(("127.0.0.1", PORT), timeout=1).close()
        up = True; break
    except OSError:
        time.sleep(0.5)
check("server autostarted", up)
if not up: print("ABORT"); sys.exit(1)
time.sleep(1.0)

# ── auth / handshake ──
st, _, _ = rpc("ping", token="wrong")
check("401 bad token", st == 401)
st, hdrs, b = rpc("initialize", {"protocolVersion": "2025-06-18",
                                 "clientInfo": {"name": "e2e-test"}, "capabilities": {}})
SESSION = hdrs.get("mcp-session-id")
check("initialize + session", st == 200 and SESSION and len(SESSION) == 32)
caps = b["result"]["capabilities"]
check("capabilities: tools+resources+prompts",
      caps["tools"]["listChanged"] and caps["resources"]["subscribe"] and "prompts" in caps)

# ── get_status ──
e, s = tool("get_status")
hostcaps = s.get("host", {}).get("capabilities", {})
check("status: plugin version 1.0.2", s.get("plugin", {}).get("version") == "1.0.2", s)
check("status: background_buffer_access probed ON", hostcaps.get("background_buffer_access") is True, hostcaps)
check("status: bookmarks + highlighting + untitled_rename ON",
      hostcaps.get("bookmarks") and hostcaps.get("match_highlighting") and hostcaps.get("untitled_rename"), hostcaps)
check("status: all four scopes on",
      all(s["server"]["write_scopes"].get(k) for k in ("create", "edit", "files", "automation")), s)

# ── tools/list: full surface visible ──
st, _, b = rpc("tools/list")
names = {t["name"] for t in b["result"]["tools"]}
expected = {"get_status","get_active_document","get_selection","get_text","get_caret_context",
            "list_open_documents","find_in_document","find_in_documents","list_menu_commands",
            "list_macros","list_bookmarks","create_document","replace_in_documents",
            "replace_selection","insert_at_caret","apply_text_edits","set_selection",
            "set_language","rename_untitled","set_bookmarks","clear_bookmarks","mark_matches",
            "clear_marks","open_file","activate_document","save_document","save_all",
            "close_document","reload_document","save_session","load_session",
            "run_menu_command","run_macro","plugin_message","get_document_symbols"}
check(f"tools/list = full surface ({len(expected)})", expected <= names, expected - names)
check("status: document_symbols capability ON", hostcaps.get("document_symbols") is True, hostcaps)

# ── workspace shape ──
e, docs = tool("list_open_documents")
by_name = {}
for d in docs["documents"]:
    if d.get("filename"): by_name[d["filename"]] = d
check("fixtures open", {"mcp-a.txt", "mcp-b.txt", "mcp-keeper.txt", "mcp-sym.py"} <= set(by_name), list(by_name))
bufA, bufB = by_name["mcp-a.txt"]["buffer_id"], by_name["mcp-b.txt"]["buffer_id"]
bufK = by_name["mcp-keeper.txt"]["buffer_id"]
bufS = by_name["mcp-sym.py"]["buffer_id"]
check("per-buffer eol metadata (lf vs crlf)",
      by_name["mcp-a.txt"].get("eol") == "lf" and by_name["mcp-b.txt"].get("eol") == "crlf", by_name)
check("per-buffer encoding + dirty metadata present",
      "encoding" in by_name["mcp-a.txt"] and by_name["mcp-a.txt"].get("is_dirty") is False, by_name)

# ── background addressing: the headline test ──
e, _ = tool("activate_document", {"buffer_id": bufK})
check("activate keeper", not e)
e, t = tool("get_text", {"buffer_id": bufA})
check("background get_text content", not e and "alpha one" in t.get("text", ""), t)
check("background get_text reports target id", t.get("buffer_id") == bufA, t)
shaA = t["content_sha256"]
e, act = tool("get_active_document")
check("NO activation on background read (keeper still active)",
      act.get("path", "").endswith("mcp-keeper.txt"), act)
check("active-doc extras (read_only/zoom/encoding)",
      act.get("is_read_only") is False and "zoom" in act and "encoding" in act, act)

e, f = tool("find_in_documents", {"query": "alpha", "buffer_ids": [bufA]})
check("background find: 3 matches", not e and f.get("total_match_count") == 3, f)
check("background find note", "background" in f.get("note", ""), f)
e, act = tool("get_active_document")
check("NO activation on background search", act.get("path", "").endswith("mcp-keeper.txt"), act)

e, r = tool("replace_in_documents", {"query": "alpha", "replacement": "ALPHA",
                                     "buffer_ids": [bufA],
                                     "expected_sha256s": {bufA: shaA}})
check("background replace: 3 replaced", not e and r.get("total_replaced") == 3, r)
e, act = tool("get_active_document")
check("NO activation on background replace", act.get("path", "").endswith("mcp-keeper.txt"), act)
e, t = tool("get_text", {"buffer_id": bufA})
check("replacement landed", "ALPHA one" in t.get("text", ""), t)
shaA = t["content_sha256"]

e, r = tool("apply_text_edits", {"buffer_id": bufA, "expected_sha256": shaA,
                                 "edits": [{"start_line": 1, "end_line": 0, "text": "inserted line\n"}]})
check("background apply_text_edits", not e and r.get("applied_edits") == 1, r)
e, r = tool("apply_text_edits", {"buffer_id": bufA, "expected_sha256": shaA,
                                 "edits": [{"start_line": 1, "end_line": 1, "text": "x\n"}]})
check("stale sha refused", e and "mismatch" in json.dumps(r), r)
e, d = tool("list_open_documents")
dirty = next(x for x in d["documents"] if x["buffer_id"] == bufA)
check("background edits set dirty flag", dirty.get("is_dirty") is True, dirty)

# ── bookmarks ──
e, r = tool("set_bookmarks", {"buffer_id": bufA, "lines": [1, 3, 999]})
check("set_bookmarks adds 2, flags out-of-range", not e and r.get("added_count") == 2
      and r.get("out_of_range") == [999], r)
e, r = tool("list_bookmarks", {"buffer_id": bufA})
check("list_bookmarks", not e and r.get("bookmark_count") == 2
      and r["bookmarks"][0]["line"] == 1, r)
e, r = tool("list_bookmarks", {"all_documents": True})
check("list_bookmarks all_documents", not e and r.get("total_bookmark_count") == 2, r)
e, r = tool("clear_bookmarks", {"buffer_id": bufA, "lines": [1]})
check("clear one bookmark", not e and r.get("cleared_count") == 1, r)
e, r = tool("clear_bookmarks", {"buffer_id": bufA})
check("clear all bookmarks", not e and r.get("cleared_all") is True, r)

# ── document symbols (background, by buffer_id — keeper stays active) ──
e, r = tool("get_document_symbols", {"buffer_id": bufS})
check("get_document_symbols ok", not e and r.get("symbol_count", 0) >= 3, r)
check("symbols: python language", "python" in (r.get("language") or "").lower(), r)
def flat(items, out):
    for it in items:
        out.append(it)
        flat(it.get("children") or [], out)
    return out
allsyms = flat(r.get("symbols") or [], [])
names_ = [s.get("name", "") for s in allsyms]
alpha = next((s for s in allsyms if "Alpha" in s.get("name", "")), None)
check("symbols: class Alpha is a container with methods",
      alpha and alpha.get("kind") == "container" and
      any("method_one" in c.get("name", "") for c in (alpha.get("children") or [])), names_)
check("symbols: top_level function with 1-based line",
      any("top_level" in s.get("name", "") and s.get("kind") == "function"
          and isinstance(s.get("line"), int) and s["line"] >= 7 for s in allsyms), allsyms)
e, act = tool("get_active_document")
check("NO activation on background symbol scan", act.get("path", "").endswith("mcp-keeper.txt"), act)
e, r = tool("get_document_symbols", {"buffer_id": "0xdeadbeef"})
check("symbols: stale buffer_id refused", e, r)

# ── mark_matches ──
e, r = tool("mark_matches", {"query": "ALPHA", "buffer_id": bufA})
check("mark_matches marks 3", not e and r.get("marked_count") == 3 and r.get("first_match_line") == 2, r)
e, r = tool("clear_marks", {"buffer_id": bufA})
check("clear_marks", not e and r.get("cleared") is True, r)

# ── scratch tab: create → rename → macro → menu commands ──
e, r = tool("create_document", {"text": "scratch body\nsecond line\n", "language": "markdown"})
check("create_document", not e and r.get("buffer_id"), r)
scratch = r["buffer_id"]
e, r = tool("rename_untitled", {"name": "MCP Probe Notes"})
check("rename_untitled", not e and r.get("renamed") is True, r)
e, r = tool("rename_untitled", {"name": "bad/name"})
check("rename_untitled rejects reserved chars", e, r)

e, r = tool("run_macro", {"name": "MCP E2E Probe"})
check("run_macro executed", not e and r.get("executed") is True, r)
e, t = tool("get_text")
check("macro really ran (MACRO_RAN in buffer)", "MACRO_RAN" in t.get("text", ""), t)
e, r = tool("run_macro", {"name": "No Such Macro Exists"})
check("run_macro unknown name lists available", e and "MCP E2E Probe" in json.dumps(r), r)

# The user's shortcuts.xml holds commented-out example macros too — the menu
# (runtime truth) carries only the real ones, seeded probe included.
e, r = tool("list_macros")
check("list_macros sees seeded + user macros", not e and r.get("macro_count", 0) >= 10
      and any(m["name"] == "MCP E2E Probe" for m in r["macros"]), r.get("macro_count"))

e, r = tool("list_menu_commands")
check("list_menu_commands catalog", not e and r.get("command_count", 0) >= 50, r.get("command_count"))

e, _ = tool("set_selection", {"start_line": 1, "start_column": 1, "end_line": 1, "end_column": 13})
e, sel = tool("get_selection")
check("set/get selection", sel.get("has_selection") and "scratch" in sel.get("text", "").lower(), sel)
e, r = tool("run_menu_command", {"command": "uppercase"})
check("run_menu_command uppercase", not e and r.get("executed") is True, r)
e, t = tool("get_text")
check("uppercase applied to selection", "SCRATCH BODY" in t.get("text", ""), t)
e, r = tool("run_menu_command", {"command": "convert_eol_to_crlf"})
check("convert_eol_to_crlf post-state", not e and r.get("active_document", {}).get("eol") == "CRLF", r)
e, r = tool("run_menu_command", {"command": "no_such_command"})
check("unknown command refused", e and "list_menu_commands" in json.dumps(r), r)

e, r = tool("close_document", {"buffer_id": scratch, "discard": True})
check("close scratch (discard)", not e and r.get("closed") is True, r)

# ── caret context on keeper ──
e, _ = tool("activate_document", {"buffer_id": bufK})
e, r = tool("get_caret_context", {"lines_before": 2, "lines_after": 2})
check("get_caret_context", not e and "keeper" in r.get("text", ""), r)
e, r = tool("find_in_document", {"query": "keeper"})
check("find_in_document", not e and r.get("match_count", 0) >= 1, r)

# ── files: save / reload / open ──
e, r = tool("save_document", {"buffer_id": bufA})
check("save_document", not e and r.get("saved") is True, r)
e, r = tool("reload_document", {"path": A})
check("reload_document", not e and r.get("reloaded") is True, r)
e, r = tool("open_file", {"path": B})
check("open_file focuses existing tab", not e and r.get("path", "").endswith("mcp-b.txt"), r)
e, r = tool("save_all")
check("save_all", not e, r)

# ── sessions ──
sess_path = f"{FIX}/e2e-snapshot.session"
e, r = tool("save_session", {"path": sess_path})
check("save_session", not e and r.get("saved") is True, r)
e, r = tool("load_session", {"path": sess_path})
check("load_session without confirm refused", e and "confirm" in json.dumps(r), r)
e, r = tool("load_session", {"path": f"{FIX}/missing.session", "confirm": True})
check("load_session missing file refused", e, r)
e, r = tool("save_session", {"path": "relative/path.session"})
check("save_session relative path refused", e, r)

# ── plugin_message ──
e, r = tool("plugin_message", {"target": "NppMCP", "internal_msg": 2})
check("plugin_message to whitelisted self (start-server) → 1", not e and r.get("result") == 1, r)
e, r = tool("plugin_message", {"target": "ComparePlus", "internal_msg": 1})
check("plugin_message non-whitelisted refused", e and "whitelist" in json.dumps(r), r)

# ── resources + SSE notifications ──
st, _, b = rpc("resources/list")
uris = {x["uri"] for x in b["result"]["resources"]}
check("resources/list", uris == {"nextpad://active-document", "nextpad://workspace"}, uris)
st, _, b = rpc("resources/read", {"uri": "nextpad://workspace"})
ws = json.loads(b["result"]["contents"][0]["text"])
check("resources/read workspace", any((d.get("filename") or "") == "mcp-a.txt" for d in ws["documents"]), ws)

stream = socket.create_connection(("127.0.0.1", PORT), timeout=15)
stream.sendall((f"GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {TOKEN}\r\n"
                f"Accept: text/event-stream\r\nMcp-Session-Id: {SESSION}\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf: buf += stream.recv(4096)
st, _, b = rpc("resources/subscribe", {"uri": "nextpad://active-document"})
check("subscribe active-document", st == 200)
time.sleep(0.3)
tool("activate_document", {"buffer_id": bufA})   # triggers BUFFERACTIVATED

events = []
stream.settimeout(5.0)
raw = b""
deadline = time.time() + 5
while time.time() < deadline and not events:
    try: chunk = stream.recv(4096)
    except socket.timeout: break
    if not chunk: break
    raw += chunk
    for blob in raw.decode(errors="replace").split("\n\n"):
        for line in blob.splitlines():
            if line.startswith("data: "):
                events.append(json.loads(line[6:]))
check("SSE: resources/updated after tab switch",
      any(ev.get("method") == "notifications/resources/updated" and
          ev.get("params", {}).get("uri") == "nextpad://active-document" for ev in events), events)
stream.close()

# ── prompts ──
st, _, b = rpc("prompts/list")
check("prompts/list", b["result"]["prompts"][0]["name"] == "summarize_active_document")
st, _, b = rpc("prompts/get", {"name": "summarize_active_document"})
check("prompts/get", "get_text" in b["result"]["messages"][0]["content"]["text"])

# ── cleanup: close fixtures (keeper + user tabs untouched) ──
e, r = tool("close_document", {"buffer_id": bufA, "discard": True})
check("cleanup: close mcp-a", not e, r)
e, r = tool("close_document", {"buffer_id": bufB, "discard": True})
check("cleanup: close mcp-b", not e, r)
e, r = tool("close_document", {"buffer_id": bufS, "discard": True})
check("cleanup: close mcp-sym", not e, r)

print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
