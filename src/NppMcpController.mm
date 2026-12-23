// NppMcpController.mm — see NppMcpController.h.

#import "NppMcpController.h"
#import "NppMcpPanel.h"
#import "NppMcpApi.h"          // inter-plugin status query (Parakeet nudge flow)
#include "Scintilla.h"
#include <CommonCrypto/CommonDigest.h>   // content_sha256 (optimistic concurrency)

// The global the SendMessage(...) compat macro binds to (declared in PluginEntry.mm).
extern NppData nppData;

// IDM_* menu commands the host's NPPM_MENUCOMMAND supports (async — see the
// two-phase tool pattern in mcpCallTool below).
static const int kIdmFileNew   = 41001;
static const int kIdmFileClose = 41003;

@implementation NppMcpController {
    NppData        _npp;
    FuncItem      *_items;
    int            _itemCount;
    int            _showPanelSlot;
    int            _startStopSlot;
    BOOL           _haveInfo;

    NppMcpServer  *_server;
    NppMcpPanel   *_panel;
    uint64_t       _panelHandle;
    BOOL           _panelVisible;

    // config
    int            _cfgPort;
    NSString      *_cfgToken;
    BOOL           _cfgAutoStart;
    // Phase 2 write scopes — all default OFF (read-only server by default).
    BOOL           _cfgAllowCreate;   // create_document
    BOOL           _cfgAllowEdit;     // buffer-editing tools
    BOOL           _cfgAllowFiles;    // open/save/close/activate/reload
}

+ (instancetype)shared {
    static NppMcpController *g;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g = [[NppMcpController alloc] init]; });
    return g;
}

- (instancetype)init {
    if ((self = [super init])) {
        _cfgPort = 52700;
        _cfgToken = @"";
        _cfgAutoStart = NO;
        _cfgAllowCreate = NO;
        _cfgAllowEdit   = NO;
        _cfgAllowFiles  = NO;
        _server = [[NppMcpServer alloc] init];
        _server.host = self;
    }
    return self;
}

- (void)setInfo:(NppData)data funcItems:(FuncItem *)items count:(int)count
   showPanelSlot:(int)showPanelSlot startStopSlot:(int)startStopSlot {
    _npp = data;
    _items = items;
    _itemCount = count;
    _showPanelSlot = showPanelSlot;
    _startStopSlot = startStopSlot;
    _haveInfo = YES;
}

// ── host messaging shims ────────────────────────────────────────────────────
- (intptr_t)npp:(uint32_t)m w:(uintptr_t)w l:(intptr_t)l {
    if (!_haveInfo || !_npp._sendMessage) return 0;
    return _npp._sendMessage(_npp._nppHandle, m, w, l);
}
- (NppHandle)curSci {
    int which = -1;
    [self npp:NPPM_GETCURRENTSCINTILLA w:0 l:(intptr_t)&which];
    if (which == SUB_VIEW) return _npp._scintillaSecondHandle;
    return _npp._scintillaMainHandle;
}
- (intptr_t)sci:(NppHandle)h m:(uint32_t)m w:(uintptr_t)w l:(intptr_t)l {
    if (!_npp._sendMessage || !h) return 0;
    return _npp._sendMessage(h, m, w, l);
}

// ── notifications ───────────────────────────────────────────────────────────
- (void)beNotified:(SCNotification *)n {
    if (!n) return;
    unsigned int code = n->nmhdr.code;
    if (code == NPPN_READY) {
        [self loadConfig];
        [self ensurePanel];
        [self syncMenuChecks];
        if (_cfgAutoStart) [self setServerEnabled:YES];
    } else if (code == NPPN_TBMODIFICATION) {
        // Add a toolbar button that toggles the MCP Server panel. lParam=0 → the
        // host loads toolbar.png / toolbar_dark.png from our plugin dir.
        if (_items && _showPanelSlot >= 0 && _showPanelSlot < _itemCount)
            [self npp:NPPM_ADDTOOLBARICON_FORDARKMODE
                    w:(uintptr_t)_items[_showPanelSlot]._cmdID l:0];
    } else if (code == NPPN_SHUTDOWN) {
        // NPPN_SHUTDOWN only: BEFORESHUTDOWN can be followed by
        // NPPN_CANCELSHUTDOWN (user cancels the quit, host 1.1.5+), and a
        // teardown here would leave the MCP server stopped and the panel
        // dead for the rest of the session. SHUTDOWN is final on every host.
        [_server stop];
        if (_panelHandle) { [self npp:NPPM_DMM_UNREGISTERPANEL w:(uintptr_t)_panelHandle l:0]; _panelHandle = 0; }
    }
}

- (intptr_t)messageProc:(uint32_t)msg wParam:(uintptr_t)wParam lParam:(intptr_t)lParam {
    // Inter-plugin API (NppMcpApi.h): a peer (Parakeet) asks for our live
    // endpoint/token/scope state so it can wire up an AI client and nudge it.
    // Return 1 when we recognized + handled the message (proves we're loaded);
    // 0 otherwise. The host delivers this via NPPM_MSGTOPLUGIN with lParam =
    // CommunicationInfo*.
    if (msg != NPPM_MSGTOPLUGIN || !lParam) return 0;
    struct CommunicationInfo *ci = (struct CommunicationInfo *)lParam;

    switch (ci->internalMsg) {
        case kNppMcpQueryStatus: {
            NppMcpStatus *st = (NppMcpStatus *)ci->info;
            if (!st) return 0;
            st->abiVersion    = NPPMCP_ABI_VERSION;
            st->running       = [self serverRunning] ? 1 : 0;
            st->port          = [self serverPort];
            st->createGranted = _cfgAllowCreate ? 1 : 0;
            st->editGranted   = _cfgAllowEdit   ? 1 : 0;
            st->filesGranted  = _cfgAllowFiles  ? 1 : 0;
            snprintf(st->endpoint, sizeof st->endpoint,
                     "http://127.0.0.1:%d/mcp", [self serverPort]);
            strlcpy(st->token, _cfgToken.UTF8String ?: "", sizeof st->token);
            return 1;
        }
        case kNppMcpStartServer: {
            // Start listening + surface the panel so the action is visible (not
            // sneaky). Scope-granting stays manual. Runs on main (touches UI).
            void (^work)(void) = ^{
                if (![self serverRunning]) [self setServerEnabled:YES];
                if (!self->_panelVisible)  [self cmdToggleShowPanel];
                [self mcpLog:@"▶ Server started at a peer plugin's request (Parakeet)"];
            };
            if ([NSThread isMainThread]) work();
            else dispatch_sync(dispatch_get_main_queue(), work);
            return [self serverRunning] ? 1 : 0;
        }
    }
    return 0;
}

// ── config ──────────────────────────────────────────────────────────────────
- (NSString *)configPath {
    char buf[2048]; buf[0] = 0;
    [self npp:NPPM_GETPLUGINSCONFIGDIR w:sizeof(buf) l:(intptr_t)buf];
    NSString *dir = buf[0] ? [NSString stringWithUTF8String:buf] : NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"NppMcpServer.ini"];
}

// plugins/NppMCP — the installed plugin dir (dylib + bundled resources like
// noisy-texture.webp). The host hands us plugins/Config; the plugin dir is its
// sibling. (Same derivation Parakeet uses.)
- (NSString *)pluginDir {
    char buf[2048]; buf[0] = 0;
    [self npp:NPPM_GETPLUGINSCONFIGDIR w:sizeof(buf) l:(intptr_t)buf];
    NSString *base = buf[0] ? [[NSString stringWithUTF8String:buf] stringByDeletingLastPathComponent] : nil;
    return [base stringByAppendingPathComponent:@"NppMCP"];
}

- (void)loadConfig {
    NSString *path = [self configPath];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:eq.location] lowercaseString];
        NSString *v = [line substringFromIndex:eq.location + 1];
        if ([k isEqualToString:@"port"])      _cfgPort = MAX(1, MIN(65535, v.intValue));
        else if ([k isEqualToString:@"token"])     _cfgToken = v;
        else if ([k isEqualToString:@"autostart"]) _cfgAutoStart = v.intValue != 0;
        // Phase-1 configs had a single "readonly" key; Phase 1 shipped no write
        // tools, so it granted nothing — ignored on load. The three Phase-2
        // scopes below replace it and default OFF.
        else if ([k isEqualToString:@"allowcreate"]) _cfgAllowCreate = v.intValue != 0;
        else if ([k isEqualToString:@"allowedit"])   _cfgAllowEdit   = v.intValue != 0;
        else if ([k isEqualToString:@"allowfiles"])  _cfgAllowFiles  = v.intValue != 0;
    }
    if (_cfgToken.length == 0) { _cfgToken = [self generateToken]; [self saveConfig]; }
}

- (void)saveConfig {
    NSString *text = [NSString stringWithFormat:
        @"# Nextpad++ MCP Server config\nport=%d\ntoken=%@\nautostart=%d\n"
        @"allowcreate=%d\nallowedit=%d\nallowfiles=%d\n",
        _cfgPort, _cfgToken, _cfgAutoStart ? 1 : 0,
        _cfgAllowCreate ? 1 : 0, _cfgAllowEdit ? 1 : 0, _cfgAllowFiles ? 1 : 0];
    NSString *path = [self configPath];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    // Tighten perms — the token is a credential (best-effort).
    [[NSFileManager defaultManager] setAttributes:@{ NSFilePosixPermissions: @(0600) }
                                     ofItemAtPath:path error:nil];
}

- (NSString *)generateToken {
    unsigned char raw[24];
    arc4random_buf(raw, sizeof raw);
    NSMutableString *s = [NSMutableString stringWithCapacity:sizeof(raw) * 2];
    for (size_t i = 0; i < sizeof raw; i++) [s appendFormat:@"%02x", raw[i]];
    return s;
}

// ── panel ───────────────────────────────────────────────────────────────────
- (void)ensurePanel {
    if (_panel) return;
    _panel = [[NppMcpPanel alloc] initWithController:self];
    _panelHandle = (uint64_t)[self npp:NPPM_DMM_REGISTERPANEL
                                    w:(uintptr_t)(__bridge void *)_panel
                                    l:(intptr_t)"MCP Server"];
    if (_panelHandle) {
        // Panel restore across restarts (host ≥ 1.1.0; older hosts don't know
        // the message and return 0 — safe to ignore): declare that FuncItem 0
        // ("Show MCP Server Panel" / MNU_SHOW_PANEL, a pure toggle) re-opens
        // this panel, Windows tTbData-dlgID style.
        NppPanelInfo info = { "NppMCP", 0 };
        [self npp:NPPM_DMM_SETPANELINFO w:(uintptr_t)_panelHandle
                l:(intptr_t)&info];
    }
    [_panel refreshFromController];
}

- (void)cmdToggleShowPanel {
    [self ensurePanel];
    _panelVisible = !_panelVisible;
    if (_panelHandle)
        [self npp:(_panelVisible ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL) w:(uintptr_t)_panelHandle l:0];
    if (_panelVisible) [_panel refreshFromController];
    [self syncMenuChecks];
}

// The host closed the panel via its PanelFrame X (routed through the panel's
// -panelWillClose). Reflect it so the menu check clears and the next menu
// toggle reopens rather than trying to hide an already-hidden panel.
- (void)panelDidClose {
    _panelVisible = NO;
    [self syncMenuChecks];
}

- (void)cmdToggleServer      { [self setServerEnabled:![self serverRunning]]; }
- (void)cmdCopyClaudeCodeSetup {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:[self setupSnippetForClient:@"claude"] forType:NSPasteboardTypeString];
    [self mcpLog:@"⧉ Copied Claude Code setup command to clipboard"];
}

- (void)cmdAbout {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Nextpad++ MCP Server";
        a.informativeText = @"Exposes the live editor to AI agents over the Model Context Protocol: "
                            @"documents, selection, search — and, when you grant it, editing.\n\n"
                            @"Local only (127.0.0.1), Bearer-token authenticated. Read-only by default; "
                            @"write access is split into three separate grants (create tabs / edit "
                            @"buffers / file operations) in the panel.\n\n"
                            @"Open the MCP Server panel to start it and copy a client setup snippet.";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    });
}

- (void)syncMenuChecks {
    if (!_haveInfo || !_items) return;
    if (_showPanelSlot >= 0 && _showPanelSlot < _itemCount)
        [self npp:NPPM_SETMENUITEMCHECK w:(uintptr_t)_items[_showPanelSlot]._cmdID l:(_panelVisible ? 1 : 0)];
    if (_startStopSlot >= 0 && _startStopSlot < _itemCount)
        [self npp:NPPM_SETMENUITEMCHECK w:(uintptr_t)_items[_startStopSlot]._cmdID l:([self serverRunning] ? 1 : 0)];
}

// ── panel/menu-facing accessors ─────────────────────────────────────────────
- (void)setServerEnabled:(BOOL)enabled {
    if (enabled) {
        if (_cfgToken.length == 0) { _cfgToken = [self generateToken]; [self saveConfig]; }
        [_server startOnPort:_cfgPort];
    } else {
        [_server stop];
    }
    [self syncMenuChecks];
    [_panel refreshFromController];
}
- (BOOL)serverRunning { return _server.running; }
- (int)serverPort     { return _server.running ? _server.port : _cfgPort; }
- (void)setServerPort:(int)port {
    _cfgPort = MAX(1, MIN(65535, port));
    [self saveConfig];
    if (_server.running) { [_server stop]; [_server startOnPort:_cfgPort]; }
    [_panel refreshFromController];
}
- (NSString *)authToken { return _cfgToken; }
- (void)regenerateToken {
    _cfgToken = [self generateToken];
    [self saveConfig];
    if (_server.running) { [_server stop]; [_server startOnPort:_cfgPort]; }
    [self mcpLog:@"↻ New auth token generated — update your client config"];
    [_panel refreshFromController];
}
- (BOOL)isReadOnly     { return !(_cfgAllowCreate || _cfgAllowEdit || _cfgAllowFiles); }
- (BOOL)allowCreate    { return _cfgAllowCreate; }
- (BOOL)allowEdit      { return _cfgAllowEdit; }
- (BOOL)allowFiles     { return _cfgAllowFiles; }
- (void)_logScopes {
    // Clients may cache tools/list per session — surface that in the log so a
    // "missing tool" report has an obvious answer.
    [self mcpLog:[NSString stringWithFormat:
        @"✎ Write access: create-tabs=%@ edit-buffers=%@ files-tabs=%@ "
        @"(clients that cache the tool list may need to reconnect)",
        _cfgAllowCreate ? @"ON" : @"off", _cfgAllowEdit ? @"ON" : @"off",
        _cfgAllowFiles ? @"ON" : @"off"]];
}
- (void)setAllowCreate:(BOOL)v { _cfgAllowCreate = v; [self saveConfig]; [self _logScopes]; }
- (void)setAllowEdit:(BOOL)v   { _cfgAllowEdit   = v; [self saveConfig]; [self _logScopes]; }
- (void)setAllowFiles:(BOOL)v  { _cfgAllowFiles  = v; [self saveConfig]; [self _logScopes]; }
- (BOOL)autoStart      { return _cfgAutoStart; }
- (void)setAutoStart:(BOOL)a { _cfgAutoStart = a; [self saveConfig]; }

- (NSString *)setupSnippetForClient:(NSString *)client {
    int port = [self serverPort];
    NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%d/mcp", port];
    NSString *bearer = [NSString stringWithFormat:@"Bearer %@", _cfgToken];
    if ([client isEqualToString:@"claude"]) {
        return [NSString stringWithFormat:
            @"claude mcp add --transport http nextpad %@ --header \"Authorization: %@\"", url, bearer];
    }
    if ([client isEqualToString:@"desktop"]) {
        // Claude Desktop can't reach localhost HTTP directly — bridge via mcp-remote.
        return [NSString stringWithFormat:
            @"{\n  \"mcpServers\": {\n    \"nextpad\": {\n      \"command\": \"npx\",\n"
            @"      \"args\": [\"mcp-remote\", \"%@\", \"--header\", \"Authorization:${AUTH}\"],\n"
            @"      \"env\": { \"AUTH\": \"%@\" }\n    }\n  }\n}", url, bearer];
    }
    // cursor / vscode / generic streamable-http JSON
    return [NSString stringWithFormat:
        @"{\n  \"mcpServers\": {\n    \"nextpad\": {\n      \"type\": \"http\",\n"
        @"      \"url\": \"%@\",\n      \"headers\": { \"Authorization\": \"%@\" }\n    }\n  }\n}",
        url, bearer];
}

// ═══════════════════════════════════════════════════════════════════════════
// NppMcpToolHost — called from the server's background queue
// ═══════════════════════════════════════════════════════════════════════════
- (NSString *)mcpAuthToken { return _cfgToken; }
- (BOOL)mcpReadOnly        { return [self isReadOnly]; }   // derived: no write scope granted

- (void)mcpLog:(NSString *)line {
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_panel appendLog:line]; });
}

- (NSArray<NSDictionary *> *)mcpToolDefinitions { return [self toolDefinitions]; }

// Scope required per tool. Missing key = read (always allowed).
- (NSString *)scopeForTool:(NSString *)name {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"create_document":   @"create",
            @"replace_in_documents": @"edit",
            @"replace_selection": @"edit",
            @"insert_at_caret":   @"edit",
            @"apply_text_edits":  @"edit",
            @"set_selection":     @"edit",
            @"set_language":      @"edit",
            @"open_file":         @"files",
            @"activate_document": @"files",
            @"save_document":     @"files",
            @"save_all":          @"files",
            @"close_document":    @"files",
            @"reload_document":   @"files",
        };
    });
    return map[name];
}
- (BOOL)scopeGranted:(NSString *)scope {
    if (!scope) return YES;
    if ([scope isEqualToString:@"create"]) return _cfgAllowCreate;
    if ([scope isEqualToString:@"edit"])   return _cfgAllowEdit;
    if ([scope isEqualToString:@"files"])  return _cfgAllowFiles;
    return NO;
}

- (NSString *)mcpCallTool:(NSString *)name arguments:(NSDictionary *)arguments isError:(BOOL *)isError {
    // Scope enforcement lives HERE (not only in tools/list): a client that
    // caches an old tool list — or guesses a name — still gets refused.
    NSString *scope = [self scopeForTool:name];
    if (![self scopeGranted:scope]) {
        if (isError) *isError = YES;
        return [self jsonString:@{ @"error": [NSString stringWithFormat:
            @"Tool '%@' requires the '%@' write scope, which is not granted. "
            @"The user can grant it in the MCP Server panel in Nextpad++.", name, scope] }];
    }

    // Two-phase tools wrap an ASYNC host menu command (NPPM_MENUCOMMAND
    // dispatch_asyncs to the main queue). One dispatch_sync can't see the
    // result, but two can: hop 1 issues the command (enqueuing the host's
    // async block behind it), hop 2 runs after that block by main-queue FIFO
    // order — so the effect is visible. Requires being OFF the main thread
    // (the server's socket queue always is; guarded anyway).
    BOOL twoPhase = [name isEqualToString:@"create_document"]
                 || [name isEqualToString:@"open_file"]
                 || [name isEqualToString:@"close_document"];
    if (twoPhase && [NSThread isMainThread]) {
        if (isError) *isError = YES;
        return [self jsonString:@{ @"error": @"internal: two-phase tool called on main thread" }];
    }

    __block NSString *out = nil;
    __block BOOL err = NO;
    if (twoPhase) {
        if ([name isEqualToString:@"create_document"])
            out = [self toolCreateDocumentTwoPhase:arguments isError:&err];
        else if ([name isEqualToString:@"open_file"])
            out = [self toolOpenFileTwoPhase:arguments isError:&err];
        else
            out = [self toolCloseDocumentTwoPhase:arguments isError:&err];
    } else {
        void (^work)(void) = ^{ out = [self runTool:name args:arguments isError:&err]; };
        if ([NSThread isMainThread]) work();
        else dispatch_sync(dispatch_get_main_queue(), work);
    }
    if (isError) *isError = err;
    return out ?: @"{}";
}

// ── tool catalog (JSON-schema for tools/list) ───────────────────────────────
// Read tools are always listed; write tools appear only when their scope is
// granted (and tools/call re-checks regardless — see mcpCallTool).
- (NSArray<NSDictionary *> *)toolDefinitions {
    NSDictionary *emptyObj = @{ @"type": @"object", @"properties": @{} };
    NSDictionary *bufferIdProp =
        @{ @"type": @"string",
           @"description": @"buffer id from list_open_documents/get_active_document "
                           @"(hex string). Omit for the active document. Addressing a "
                           @"non-active buffer activates its tab (visible to the user)." };

    NSMutableArray *tools = [@[
      @{ @"name": @"get_status",
         @"description": @"Server, host, and plugin status (version, port, granted write scopes, tool count).",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_active_document",
         @"description": @"Metadata for the document the user is currently editing: path (or untitled), "
                         @"buffer id, language, EOL, dirty flag, length, line count, caret line/column, "
                         @"the current selection range, and content_sha256 (pass it to apply_text_edits).",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_selection",
         @"description": @"The text currently selected in the active document (empty if nothing is selected).",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_text",
         @"description": @"The LIVE text of a document, including unsaved edits. Defaults to the active "
                         @"document; pass buffer_id for another tab. Optionally limit to a 1-based "
                         @"inclusive line range. Returns content_sha256 of the WHOLE document "
                         @"(pass it to apply_text_edits for conflict detection).",
         @"inputSchema": @{ @"type": @"object", @"properties": @{
             @"buffer_id":  bufferIdProp,
             @"start_line": @{ @"type": @"integer", @"description": @"1-based first line (optional)" },
             @"end_line":   @{ @"type": @"integer", @"description": @"1-based last line, inclusive (optional)" } } } },
      @{ @"name": @"get_caret_context",
         @"description": @"The lines around the caret in the active document — for 'look at what I'm on'.",
         @"inputSchema": @{ @"type": @"object", @"properties": @{
             @"lines_before": @{ @"type": @"integer", @"description": @"lines above caret (default 20)" },
             @"lines_after":  @{ @"type": @"integer", @"description": @"lines below caret (default 20)" } } } },
      @{ @"name": @"list_open_documents",
         @"description": @"Every open tab in both editor views — saved files AND untitled scratch tabs — "
                         @"with buffer ids, view/tab position, language, and which one is active.",
         @"inputSchema": emptyObj },
      @{ @"name": @"find_in_document",
         @"description": @"Search the active document and return each match's line, column and line text.",
         @"inputSchema": @{ @"type": @"object",
             @"properties": @{
                 @"query":      @{ @"type": @"string" },
                 @"regex":      @{ @"type": @"boolean", @"description": @"treat query as a regular expression" },
                 @"match_case": @{ @"type": @"boolean" },
                 @"whole_word": @{ @"type": @"boolean" },
                 @"max_results":@{ @"type": @"integer", @"description": @"cap (default 200)" } },
             @"required": @[ @"query" ] } },
      @{ @"name": @"find_in_documents",
         @"description": @"Search ALL open tabs (both views, untitled included) and return matches "
                          @"grouped per document with each document's content_sha256. Tabs are briefly "
                          @"activated during the sweep; the active tab is restored afterwards.",
         @"inputSchema": @{ @"type": @"object",
             @"properties": @{
                 @"query":      @{ @"type": @"string" },
                 @"regex":      @{ @"type": @"boolean", @"description": @"treat query as a regular expression" },
                 @"match_case": @{ @"type": @"boolean" },
                 @"whole_word": @{ @"type": @"boolean" },
                 @"max_results":@{ @"type": @"integer", @"description": @"global cap across all documents (default 200)" },
                 @"buffer_ids": @{ @"type": @"array", @"items": @{ @"type": @"string" },
                                   @"description": @"restrict the sweep to these buffers (from list_open_documents)" } },
             @"required": @[ @"query" ] } },
    ] mutableCopy];

    if (_cfgAllowCreate) {
        [tools addObject:
          @{ @"name": @"create_document",
             @"description": @"Open a NEW tab, optionally pre-filled with text and a syntax language. "
                             @"Cannot touch existing documents. Use this to present results (reports, "
                             @"summaries, converted text) to the user inside the editor.",
             @"inputSchema": @{ @"type": @"object", @"properties": @{
                 @"text":     @{ @"type": @"string", @"description": @"initial content (optional)" },
                 @"language": @{ @"type": @"string",
                                 @"description": @"syntax language name, e.g. python, cpp, json, xml, "
                                                 @"yaml, markdown (optional; best-effort)" } } } }];
    }
    if (_cfgAllowEdit) {
        [tools addObjectsFromArray:@[
          @{ @"name": @"replace_in_documents",
             @"description": @"Find-and-replace across ALL open tabs (both views, untitled included). "
                              @"Same flags as find_in_documents; regex replacements support \\1-\\9 "
                              @"group references. One undo step per document; documents are modified "
                              @"but NOT saved. Set dry_run to preview per-document counts without "
                              @"changing anything. Tabs are briefly activated during the sweep; the "
                              @"active tab is restored afterwards.",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{
                     @"query":       @{ @"type": @"string" },
                     @"replacement": @{ @"type": @"string", @"description": @"empty string deletes matches" },
                     @"regex":       @{ @"type": @"boolean", @"description": @"treat query as a regular expression" },
                     @"match_case":  @{ @"type": @"boolean" },
                     @"whole_word":  @{ @"type": @"boolean" },
                     @"dry_run":     @{ @"type": @"boolean", @"description": @"count would-be replacements without modifying anything" },
                     @"buffer_ids":  @{ @"type": @"array", @"items": @{ @"type": @"string" },
                                        @"description": @"restrict the sweep to these buffers (from list_open_documents)" },
                     @"expected_sha256s": @{ @"type": @"object",
                                             @"description": @"optional map of buffer_id to content_sha256; a document whose content changed since is skipped (reported as sha_mismatch)" } },
                 @"required": @[ @"query", @"replacement" ] } },
          @{ @"name": @"replace_selection",
             @"description": @"Replace the current selection in the active document with text "
                             @"(inserts at the caret when nothing is selected). One undo step.",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{ @"text": @{ @"type": @"string" } },
                 @"required": @[ @"text" ] } },
          @{ @"name": @"insert_at_caret",
             @"description": @"Insert text at the caret position in the active document (unlike "
                             @"replace_selection, selected text is not removed). Caret moves to the "
                             @"end of the inserted text. One undo step.",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{ @"text": @{ @"type": @"string" } },
                 @"required": @[ @"text" ] } },
          @{ @"name": @"apply_text_edits",
             @"description": @"Apply multiple line-range edits to a document as ONE undo step. "
                             @"Each edit replaces the 1-based inclusive line range [start_line, end_line] "
                             @"(including its trailing newline — replacement text should normally end "
                             @"with \\n). end_line = start_line - 1 means INSERT before start_line "
                             @"(start_line = line_count + 1 appends at end of file). Ranges must not "
                             @"overlap. Strongly recommended: pass expected_sha256 from a fresh "
                             @"get_text — the edit is refused if the buffer changed since (so you "
                             @"never clobber the user's typing).",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{
                     @"buffer_id": bufferIdProp,
                     @"expected_sha256": @{ @"type": @"string",
                         @"description": @"content_sha256 from get_text/get_active_document" },
                     @"edits": @{ @"type": @"array", @"items": @{ @"type": @"object",
                         @"properties": @{
                             @"start_line": @{ @"type": @"integer" },
                             @"end_line":   @{ @"type": @"integer" },
                             @"text":       @{ @"type": @"string" } },
                         @"required": @[ @"start_line", @"end_line", @"text" ] } } },
                 @"required": @[ @"edits" ] } },
          @{ @"name": @"set_selection",
             @"description": @"Select a range (or just move the caret) in the active document and "
                             @"scroll it into view. 1-based lines/columns; omit end_* to place the "
                             @"caret. Use it to SHOW the user what you're talking about.",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{
                     @"start_line":   @{ @"type": @"integer" },
                     @"start_column": @{ @"type": @"integer", @"description": @"default 1" },
                     @"end_line":     @{ @"type": @"integer" },
                     @"end_column":   @{ @"type": @"integer" } },
                 @"required": @[ @"start_line" ] } },
          @{ @"name": @"set_language",
             @"description": @"Set the syntax language of the active document (e.g. python, cpp, json).",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{ @"language": @{ @"type": @"string" } },
                 @"required": @[ @"language" ] } },
        ]];
    }
    if (_cfgAllowFiles) {
        [tools addObjectsFromArray:@[
          @{ @"name": @"open_file",
             @"description": @"Open a file from disk in a new tab (or focus its tab if already open).",
             @"inputSchema": @{ @"type": @"object",
                 @"properties": @{ @"path": @{ @"type": @"string", @"description": @"absolute path" } },
                 @"required": @[ @"path" ] } },
          @{ @"name": @"activate_document",
             @"description": @"Bring a tab to the front, by buffer_id or by file path.",
             @"inputSchema": @{ @"type": @"object", @"properties": @{
                 @"buffer_id": bufferIdProp,
                 @"path":      @{ @"type": @"string", @"description": @"absolute path of an open file" } } } },
          @{ @"name": @"save_document",
             @"description": @"Save a document to disk (active one, or by buffer_id). Untitled documents "
                             @"can't be saved this way — that needs the user's Save As dialog.",
             @"inputSchema": @{ @"type": @"object", @"properties": @{ @"buffer_id": bufferIdProp } } },
          @{ @"name": @"save_all",
             @"description": @"Save every modified NAMED document. Untitled documents are skipped "
                             @"(saving those needs the user's own Save As dialog).",
             @"inputSchema": emptyObj },
          @{ @"name": @"close_document",
             @"description": @"Close a tab (active one, or by buffer_id). Refuses a document with unsaved "
                             @"changes unless discard is true. Pinned tabs can't be closed.",
             @"inputSchema": @{ @"type": @"object", @"properties": @{
                 @"buffer_id": bufferIdProp,
                 @"discard":   @{ @"type": @"boolean",
                                  @"description": @"true = close even with unsaved changes (loses them)" } } } },
          @{ @"name": @"reload_document",
             @"description": @"Reload an open file from disk, discarding unsaved changes (by path or buffer_id).",
             @"inputSchema": @{ @"type": @"object", @"properties": @{
                 @"path":      @{ @"type": @"string" },
                 @"buffer_id": bufferIdProp } } },
        ]];
    }
    return tools;
}

// ── tool dispatch (runs on the MAIN thread) ─────────────────────────────────
- (NSString *)jsonString:(id)obj {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj
                    options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{}";
}
- (NSString *)errText:(NSString *)msg isError:(BOOL *)err { if (err) *err = YES; return [self jsonString:@{ @"error": msg }]; }

- (NSString *)runTool:(NSString *)name args:(NSDictionary *)a isError:(BOOL *)err {
    if ([name isEqualToString:@"get_status"])          return [self toolStatus];
    if ([name isEqualToString:@"get_active_document"])  return [self toolActiveDocument:err];
    if ([name isEqualToString:@"get_selection"])        return [self toolSelection:err];
    if ([name isEqualToString:@"get_text"])             return [self toolGetText:a isError:err];
    if ([name isEqualToString:@"get_caret_context"])    return [self toolCaretContext:a isError:err];
    if ([name isEqualToString:@"list_open_documents"])  return [self toolListOpenDocuments:err];
    if ([name isEqualToString:@"find_in_document"])      return [self toolFind:a isError:err];
    if ([name isEqualToString:@"find_in_documents"])     return [self toolFindAll:a isError:err];
    if ([name isEqualToString:@"replace_in_documents"]) return [self toolReplaceAll:a isError:err];
    // Phase 2 write tools (single-phase; scope already checked in mcpCallTool).
    if ([name isEqualToString:@"replace_selection"])    return [self toolReplaceSelection:a isError:err];
    if ([name isEqualToString:@"insert_at_caret"])      return [self toolInsertAtCaret:a isError:err];
    if ([name isEqualToString:@"apply_text_edits"])     return [self toolApplyTextEdits:a isError:err];
    if ([name isEqualToString:@"set_selection"])        return [self toolSetSelection:a isError:err];
    if ([name isEqualToString:@"set_language"])         return [self toolSetLanguage:a isError:err];
    if ([name isEqualToString:@"activate_document"])    return [self toolActivateDocument:a isError:err];
    if ([name isEqualToString:@"save_document"])        return [self toolSaveDocument:a isError:err];
    if ([name isEqualToString:@"save_all"])             return [self toolSaveAll:a isError:err];
    if ([name isEqualToString:@"reload_document"])      return [self toolReloadDocument:a isError:err];
    return [self errText:[NSString stringWithFormat:@"Unknown tool: %@", name] isError:err];
}

// ── Phase-2 shared helpers (main thread unless noted) ───────────────────────

static NSString *nppSha256Hex(const void *bytes, size_t len) {
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes ?: (const void *)"", (CC_LONG)len, d);
    NSMutableString *s = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", d[i]];
    return s;
}

// sha256 of the WHOLE document — the optimistic-concurrency anchor.
- (NSString *)docSha256:(NppHandle)h {
    intptr_t len = [self sci:h m:SCI_GETLENGTH w:0 l:0];
    const char *p = (const char *)[self sci:h m:SCI_GETCHARACTERPOINTER w:0 l:0];
    if (!p) return @"";
    return nppSha256Hex(p, (size_t)len);
}

// Parse the "0x…" buffer-id string our own tools emit. 0 = missing/garbage.
static intptr_t nppParseBufferId(id v) {
    if (![v isKindOfClass:[NSString class]]) return 0;
    const char *s = [(NSString *)v UTF8String];
    if (!s) return 0;
    return (intptr_t)strtoull(s, NULL, 0);   // accepts 0x-prefixed and decimal
}

// Make `bufId` the active document (activate-first addressing; visible by
// design). Returns NO for an unknown id. No-op when already active.
- (BOOL)activateBufferId:(intptr_t)bufId {
    if (!bufId) return NO;
    if ([self npp:NPPM_GETCURRENTBUFFERID w:0 l:0] == bufId) return YES;
    intptr_t pos = [self npp:NPPM_GETPOSFROMBUFFERID w:(uintptr_t)bufId l:0];
    if (pos < 0) return NO;
    int view      = (int)((pos >> 30) & 0x3);
    intptr_t idx  = pos & 0x3FFFFFFF;
    [self npp:NPPM_ACTIVATEDOC w:(uintptr_t)view l:idx];
    return [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0] == bufId;
}

// Optional buffer_id argument → activate it (or stay on the active document).
// Returns NO + fills *errOut when the id is stale/unknown.
- (BOOL)selectTargetBuffer:(NSDictionary *)a error:(NSString **)errOut {
    id bid = a[@"buffer_id"];
    if (!bid) return YES;
    intptr_t bufId = nppParseBufferId(bid);
    if (!bufId || ![self activateBufferId:bufId]) {
        if (errOut) *errOut = @"Unknown buffer_id (stale? call list_open_documents again)";
        return NO;
    }
    return YES;
}

// Normalize replacement-text line endings to the target document's EOL mode —
// agents habitually send \n; the document may be CRLF/CR.
- (NSString *)normalizeEOLs:(NSString *)text forSci:(NppHandle)h {
    if (!text.length) return text ?: @"";
    NSString *eol = [self eolName:[self sci:h m:SCI_GETEOLMODE w:0 l:0]];
    NSString *sep = [eol isEqualToString:@"CRLF"] ? @"\r\n"
                  : [eol isEqualToString:@"CR"]   ? @"\r" : @"\n";
    NSString *unified = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    unified = [unified stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    return [sep isEqualToString:@"\n"] ? unified
        : [unified stringByReplacingOccurrencesOfString:@"\n" withString:sep];
}

// Canonical language name → Windows NPP LangType id, for set_language /
// create_document. Values are the frozen Windows constants (the same table
// the host uses for NPPM_GETBUFFERLANGTYPE); unknown names are refused and
// UDL names (markdown, …) resolve host-side via NPPM_SETBUFFERLANGTYPE? No —
// L_USER can't be set by id, so UDLs aren't settable through this tool.
static NSDictionary<NSString *, NSNumber *> *nppLangNameToType(void) {
    static NSDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{ @"php": @1, @"c": @2, @"cpp": @3, @"cs": @4, @"objc": @5,
                 @"java": @6, @"rc": @7, @"html": @8, @"xml": @9, @"makefile": @10,
                 @"pascal": @11, @"batch": @12, @"ini": @13, @"asp": @16, @"sql": @17,
                 @"vb": @18, @"css": @20, @"perl": @21, @"python": @22, @"lua": @23,
                 @"tex": @24, @"fortran": @25, @"bash": @26, @"actionscript": @27,
                 @"nsis": @28, @"tcl": @29, @"lisp": @30, @"scheme": @31, @"asm": @32,
                 @"diff": @33, @"props": @34, @"postscript": @35, @"ruby": @36,
                 @"smalltalk": @37, @"vhdl": @38, @"kix": @39, @"autoit": @40,
                 @"caml": @41, @"ada": @42, @"verilog": @43, @"matlab": @44,
                 @"haskell": @45, @"inno": @46, @"cmake": @48, @"yaml": @49,
                 @"cobol": @50, @"d": @52, @"powershell": @53, @"r": @54,
                 @"coffeescript": @56, @"json": @57, @"javascript": @58,
                 @"fortran77": @59, @"baanc": @60, @"swift": @64, @"avs": @66,
                 @"blitzbasic": @67, @"purebasic": @68, @"freebasic": @69,
                 @"csound": @70, @"erlang": @71, @"escript": @72, @"forth": @73,
                 @"latex": @74, @"nim": @76, @"nncrontab": @77, @"oscript": @78,
                 @"registry": @80, @"rust": @81, @"spice": @82, @"visualprolog": @84,
                 @"typescript": @85, @"mssql": @87, @"gdscript": @88,
                 @"hollywood": @89, @"go": @90, @"raku": @91, @"toml": @92,
                 @"sas": @93 };
    });
    return map;
}

// Read a UTF-8 byte range [start,end) from a Scintilla view via its character pointer.
- (NSString *)editorTextFrom:(intptr_t)start to:(intptr_t)end onSci:(NppHandle)h {
    intptr_t len = [self sci:h m:SCI_GETLENGTH w:0 l:0];
    if (start < 0) start = 0;
    if (end > len) end = len;
    if (end <= start) return @"";
    const char *p = (const char *)[self sci:h m:SCI_GETCHARACTERPOINTER w:0 l:0];
    if (!p) return @"";
    NSString *s = [[NSString alloc] initWithBytes:p + start length:(NSUInteger)(end - start)
                                         encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

- (NSString *)eolName:(intptr_t)mode {
    switch (mode) { case SC_EOL_CRLF: return @"CRLF"; case SC_EOL_CR: return @"CR"; default: return @"LF"; }
}

- (NSString *)toolStatus {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown";
    intptr_t v = [self npp:NPPM_GETNPPVERSION w:0 l:0];
    return [self jsonString:@{
        @"server": @{ @"running": @([self serverRunning]), @"port": @([self serverPort]),
                      @"bind": @"127.0.0.1", @"auth": @"bearer-token",
                      @"read_only": @([self isReadOnly]),
                      @"write_scopes": @{ @"create": @(_cfgAllowCreate),
                                          @"edit":   @(_cfgAllowEdit),
                                          @"files":  @(_cfgAllowFiles) } },
        @"host":   @{ @"app": @"Nextpad++", @"version": ver,
                      @"npp_api_compat": [NSString stringWithFormat:@"%ld.%ld", (long)(v >> 16), (long)(v & 0xFFFF)] },
        @"plugin": @{ @"name": @"nextpad-mcp", @"version": @"1.0.1", @"phase": @2 },
        @"tool_count": @([self toolDefinitions].count)
    }];
}

- (NSString *)toolActiveDocument:(BOOL *)err {
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];

    char pathBuf[2048]; pathBuf[0] = 0;
    [self npp:NPPM_GETFULLCURRENTPATH w:0 l:(intptr_t)pathBuf];
    BOOL untitled = pathBuf[0] == 0;
    NSString *path = untitled ? nil : [NSString stringWithUTF8String:pathBuf];

    int langType = 0;
    [self npp:NPPM_GETCURRENTLANGTYPE w:0 l:(intptr_t)&langType];
    char langBuf[1024]; langBuf[0] = 0;   // host assumes buffer ≥ 1024 bytes
    [self npp:NPPM_GETLANGUAGENAME w:(uintptr_t)langType l:(intptr_t)langBuf];

    intptr_t bufId  = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    intptr_t caret  = [self sci:h m:SCI_GETCURRENTPOS w:0 l:0];
    intptr_t line   = [self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)caret l:0];
    intptr_t col    = [self sci:h m:SCI_GETCOLUMN w:(uintptr_t)caret l:0];
    intptr_t selS   = [self sci:h m:SCI_GETSELECTIONSTART w:0 l:0];
    intptr_t selE   = [self sci:h m:SCI_GETSELECTIONEND w:0 l:0];

    return [self jsonString:@{
        @"path": path ?: [NSNull null],
        @"is_untitled": @(untitled),
        @"buffer_id": [NSString stringWithFormat:@"0x%lx", (unsigned long)bufId],
        @"language": langBuf[0] ? [NSString stringWithUTF8String:langBuf] : @"Normal Text",
        @"eol": [self eolName:[self sci:h m:SCI_GETEOLMODE w:0 l:0]],
        @"is_dirty": @([self sci:h m:SCI_GETMODIFY w:0 l:0] != 0),
        @"length_bytes": @([self sci:h m:SCI_GETLENGTH w:0 l:0]),
        @"line_count": @([self sci:h m:SCI_GETLINECOUNT w:0 l:0]),
        @"content_sha256": [self docSha256:h],
        @"caret": @{ @"line": @(line + 1), @"column": @(col + 1), @"position": @(caret) },
        @"selection": @{ @"start": @(selS), @"end": @(selE),
                         @"length_bytes": @(selE - selS), @"is_empty": @(selS == selE) }
    }];
}

- (NSString *)toolSelection:(BOOL *)err {
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    intptr_t selS = [self sci:h m:SCI_GETSELECTIONSTART w:0 l:0];
    intptr_t selE = [self sci:h m:SCI_GETSELECTIONEND w:0 l:0];
    NSString *text = (selE > selS) ? [self editorTextFrom:selS to:selE onSci:h] : @"";
    return [self jsonString:@{
        @"has_selection": @(selE > selS),
        @"start": @(selS), @"end": @(selE), @"length_bytes": @(selE - selS),
        @"text": text
    }];
}

- (NSString *)toolGetText:(NSDictionary *)a isError:(BOOL *)err {
    // Optional buffer_id → activate-first addressing (visible; the honest v1
    // policy for reading non-active tabs).
    NSString *selErr = nil;
    if (![self selectTargetBuffer:a error:&selErr]) return [self errText:selErr isError:err];
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    intptr_t lineCount = [self sci:h m:SCI_GETLINECOUNT w:0 l:0];
    intptr_t docLen    = [self sci:h m:SCI_GETLENGTH w:0 l:0];

    intptr_t startByte = 0, endByte = docLen;
    NSNumber *sl = [a[@"start_line"] isKindOfClass:[NSNumber class]] ? a[@"start_line"] : nil;
    NSNumber *el = [a[@"end_line"]   isKindOfClass:[NSNumber class]] ? a[@"end_line"]   : nil;
    if (sl || el) {
        intptr_t s = sl ? MAX(1, sl.integerValue) : 1;
        intptr_t e = el ? el.integerValue : lineCount;
        if (e < s) e = s;
        startByte = [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)(s - 1) l:0];
        endByte   = (e >= lineCount) ? docLen : [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)e l:0];
    }

    const NSUInteger kCap = 1024 * 1024;   // 1 MB safety cap
    BOOL truncated = NO;
    if ((NSUInteger)(endByte - startByte) > kCap) { endByte = startByte + kCap; truncated = YES; }

    NSString *text = [self editorTextFrom:startByte to:endByte onSci:h];
    NSMutableDictionary *r = [@{
        @"buffer_id": [NSString stringWithFormat:@"0x%lx",
                       (unsigned long)[self npp:NPPM_GETCURRENTBUFFERID w:0 l:0]],
        @"line_count": @(lineCount),
        @"start_line": @(sl || el ? [self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)startByte l:0] + 1 : 1),
        @"returned_bytes": @(text.length ? (endByte - startByte) : 0),
        @"truncated": @(truncated),
        @"content_sha256": [self docSha256:h],   // whole document, not the slice
        @"text": text
    } mutableCopy];
    return [self jsonString:r];
}

- (NSString *)toolCaretContext:(NSDictionary *)a isError:(BOOL *)err {
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    intptr_t before = [a[@"lines_before"] isKindOfClass:[NSNumber class]] ? MAX(0, [a[@"lines_before"] integerValue]) : 20;
    intptr_t after  = [a[@"lines_after"]  isKindOfClass:[NSNumber class]] ? MAX(0, [a[@"lines_after"]  integerValue]) : 20;
    intptr_t caret  = [self sci:h m:SCI_GETCURRENTPOS w:0 l:0];
    intptr_t cLine  = [self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)caret l:0];
    intptr_t lineCount = [self sci:h m:SCI_GETLINECOUNT w:0 l:0];
    intptr_t first  = MAX((intptr_t)0, cLine - before);
    intptr_t last   = MIN(lineCount - 1, cLine + after);
    intptr_t startByte = [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)first l:0];
    intptr_t endByte   = (last + 1 >= lineCount) ? [self sci:h m:SCI_GETLENGTH w:0 l:0]
                                                 : [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)(last + 1) l:0];
    return [self jsonString:@{
        @"caret_line": @(cLine + 1),
        @"start_line": @(first + 1),
        @"end_line": @(last + 1),
        @"text": [self editorTextFrom:startByte to:endByte onSci:h]
    }];
}

- (NSString *)toolListOpenDocuments:(BOOL *)err {
    // Phase 2: enumerate EVERY tab per view via NPPM_GETBUFFERIDFROMPOS —
    // untitled scratch tabs included (the Phase-1 GETOPENFILENAMES path only
    // saw file-backed tabs). View convention: 0 = main, 1 = combined sub.
    intptr_t activeId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    NSMutableArray *docs = [NSMutableArray array];
    intptr_t total = 0;
    for (int view = 0; view <= 1; view++) {
        // NPPM_GETNBOPENFILES filter: 1 = primary view, 2 = secondary.
        intptr_t n = [self npp:NPPM_GETNBOPENFILES w:0 l:(view == 0 ? PRIMARY_VIEW : SECOND_VIEW)];
        for (intptr_t i = 0; i < n; i++) {
            intptr_t bufId = [self npp:NPPM_GETBUFFERIDFROMPOS w:(uintptr_t)i l:view];
            if (!bufId) continue;
            total++;
            char pathBuf[2048]; pathBuf[0] = 0;
            [self npp:NPPM_GETFULLPATHFROMBUFFERID w:(uintptr_t)bufId l:(intptr_t)pathBuf];
            BOOL untitled = pathBuf[0] == 0;
            NSString *path = untitled ? nil : [NSString stringWithUTF8String:pathBuf];

            intptr_t langType = [self npp:NPPM_GETBUFFERLANGTYPE w:(uintptr_t)bufId l:0];
            char langBuf[1024]; langBuf[0] = 0;
            if (langType >= 0)
                [self npp:NPPM_GETLANGUAGENAME w:(uintptr_t)langType l:(intptr_t)langBuf];

            [docs addObject:@{
                @"buffer_id": [NSString stringWithFormat:@"0x%lx", (unsigned long)bufId],
                @"path": path ?: [NSNull null],
                @"filename": path ? path.lastPathComponent : [NSNull null],
                @"is_untitled": @(untitled),
                @"view": view == 0 ? @"main" : @"sub",
                @"tab_index": @(i + 1),   // 1-based, display metadata only
                @"language": langBuf[0] ? [NSString stringWithUTF8String:langBuf] : @"Normal text",
                @"is_active": @(bufId == activeId),
            }];
        }
    }
    return [self jsonString:@{
        @"open_document_count": @(total),
        @"documents": docs,
        @"note": @"Untitled tabs have no path; address them by buffer_id "
                 @"(get_text, apply_text_edits, activate_document all accept it)."
    }];
}

- (NSString *)toolFind:(NSDictionary *)a isError:(BOOL *)err {
    NSString *query = [a[@"query"] isKindOfClass:[NSString class]] ? a[@"query"] : nil;
    if (!query.length) return [self errText:@"Missing 'query'" isError:err];
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];

    int flags = 0;
    if ([a[@"match_case"] boolValue]) flags |= SCFIND_MATCHCASE;
    if ([a[@"whole_word"] boolValue]) flags |= SCFIND_WHOLEWORD;
    if ([a[@"regex"]      boolValue]) flags |= SCFIND_REGEXP;
    intptr_t maxResults = [a[@"max_results"] isKindOfClass:[NSNumber class]]
                          ? MAX(1, [a[@"max_results"] integerValue]) : 200;

    NSMutableArray *matches = [NSMutableArray array];
    BOOL truncated = [self collectMatchesOn:h query:query flags:flags
                                      limit:maxResults into:matches];
    return [self jsonString:@{
        @"query": query, @"match_count": @(matches.count), @"truncated": @(truncated),
        @"matches": matches
    }];
}

// Shared match-collection loop (find_in_document / find_in_documents).
// Appends up to `limit` match dicts to `out`; returns YES when the limit cut
// the scan short. Runs on the handle's CURRENT document.
- (BOOL)collectMatchesOn:(NppHandle)h query:(NSString *)query flags:(int)flags
                   limit:(intptr_t)limit into:(NSMutableArray *)out {
    const char *q = query.UTF8String;
    intptr_t qLen = (intptr_t)strlen(q);
    intptr_t docLen = [self sci:h m:SCI_GETLENGTH w:0 l:0];

    [self sci:h m:SCI_SETSEARCHFLAGS w:(uintptr_t)flags l:0];
    intptr_t from = 0;
    BOOL truncated = NO;
    while (from <= docLen) {
        [self sci:h m:SCI_SETTARGETSTART w:(uintptr_t)from l:0];
        [self sci:h m:SCI_SETTARGETEND   w:(uintptr_t)docLen l:0];
        intptr_t pos = [self sci:h m:SCI_SEARCHINTARGET w:(uintptr_t)qLen l:(intptr_t)q];
        if (pos < 0) break;
        intptr_t matchEnd = [self sci:h m:SCI_GETTARGETEND w:0 l:0];
        intptr_t line = [self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)pos l:0];
        intptr_t col  = [self sci:h m:SCI_GETCOLUMN w:(uintptr_t)pos l:0];
        intptr_t lineStart = [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)line l:0];
        intptr_t lineEnd   = [self sci:h m:SCI_GETLINEENDPOSITION w:(uintptr_t)line l:0];
        NSString *lineText = [self editorTextFrom:lineStart to:lineEnd onSci:h];
        if ((intptr_t)out.count >= limit) { truncated = YES; break; }
        [out addObject:@{ @"line": @(line + 1), @"column": @(col + 1),
                          @"position": @(pos), @"line_text": lineText }];
        from = (matchEnd > pos) ? matchEnd : pos + 1;   // avoid zero-length infinite loop
    }
    return truncated;
}

// find_in_documents — search EVERY open tab (both views, untitled included).
// The host gives plugins no background-document access, so this sweeps by
// activating each tab and searching the current pane, then re-activates the
// tab that was active before the call. Per-tab caret/scroll are untouched
// (each tab owns its ScintillaView).
- (NSString *)toolFindAll:(NSDictionary *)a isError:(BOOL *)err {
    NSString *query = [a[@"query"] isKindOfClass:[NSString class]] ? a[@"query"] : nil;
    if (!query.length) return [self errText:@"Missing 'query'" isError:err];

    int flags = 0;
    if ([a[@"match_case"] boolValue]) flags |= SCFIND_MATCHCASE;
    if ([a[@"whole_word"] boolValue]) flags |= SCFIND_WHOLEWORD;
    if ([a[@"regex"]      boolValue]) flags |= SCFIND_REGEXP;
    intptr_t maxResults = [a[@"max_results"] isKindOfClass:[NSNumber class]]
                          ? MAX(1, [a[@"max_results"] integerValue]) : 200;

    // Optional buffer_ids filter — restrict the sweep to those tabs.
    NSMutableSet *only = nil;
    NSArray *idsIn = [a[@"buffer_ids"] isKindOfClass:[NSArray class]] ? a[@"buffer_ids"] : nil;
    if (idsIn) {
        only = [NSMutableSet set];
        for (id bid in idsIn) {
            intptr_t v = nppParseBufferId(bid);
            if (!v) return [self errText:@"Invalid entry in 'buffer_ids'" isError:err];
            [only addObject:@(v)];
        }
        if (!only.count) return [self errText:@"'buffer_ids' must be non-empty when given" isError:err];
    }

    intptr_t originalId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    NSMutableArray *docs = [NSMutableArray array];
    intptr_t searched = 0, totalMatches = 0;
    BOOL truncated = NO;

    for (int view = 0; view <= 1 && !truncated; view++) {
        intptr_t n = [self npp:NPPM_GETNBOPENFILES w:0 l:(view == 0 ? PRIMARY_VIEW : SECOND_VIEW)];
        for (intptr_t i = 0; i < n && !truncated; i++) {
            intptr_t bufId = [self npp:NPPM_GETBUFFERIDFROMPOS w:(uintptr_t)i l:view];
            if (!bufId) continue;
            if (only && ![only containsObject:@(bufId)]) continue;
            if (![self activateBufferId:bufId]) continue;   // vanished mid-sweep
            searched++;

            NppHandle h = [self curSci];
            if (!h) continue;
            NSMutableArray *matches = [NSMutableArray array];
            truncated = [self collectMatchesOn:h query:query flags:flags
                                         limit:(maxResults - totalMatches) into:matches];
            if (!matches.count) continue;
            totalMatches += (intptr_t)matches.count;

            char pathBuf[2048]; pathBuf[0] = 0;
            [self npp:NPPM_GETFULLPATHFROMBUFFERID w:(uintptr_t)bufId l:(intptr_t)pathBuf];
            BOOL untitled = pathBuf[0] == 0;
            NSString *path = untitled ? nil : [NSString stringWithUTF8String:pathBuf];
            [docs addObject:@{
                @"buffer_id": [NSString stringWithFormat:@"0x%lx", (unsigned long)bufId],
                @"path": path ?: [NSNull null],
                @"filename": path ? path.lastPathComponent : [NSNull null],
                @"is_untitled": @(untitled),
                @"view": view == 0 ? @"main" : @"sub",
                @"match_count": @(matches.count),
                @"matches": matches,
                @"content_sha256": [self docSha256:h],
            }];
        }
    }

    // Put the user back on the tab they were on.
    if (originalId) [self activateBufferId:originalId];

    return [self jsonString:@{
        @"query": query,
        @"searched_document_count": @(searched),
        @"total_match_count": @(totalMatches),
        @"documents": docs,
        @"truncated": @(truncated),
        @"note": @"Tabs are briefly activated during the sweep; the previously "
                 @"active tab has been restored."
    }];
}

// Count matches without materializing them (dry-run path of replace).
- (intptr_t)countMatchesOn:(NppHandle)h query:(NSString *)query flags:(int)flags {
    const char *q = query.UTF8String;
    intptr_t qLen = (intptr_t)strlen(q);
    intptr_t docLen = [self sci:h m:SCI_GETLENGTH w:0 l:0];
    [self sci:h m:SCI_SETSEARCHFLAGS w:(uintptr_t)flags l:0];
    intptr_t from = 0, count = 0;
    while (from <= docLen) {
        [self sci:h m:SCI_SETTARGETSTART w:(uintptr_t)from l:0];
        [self sci:h m:SCI_SETTARGETEND   w:(uintptr_t)docLen l:0];
        intptr_t pos = [self sci:h m:SCI_SEARCHINTARGET w:(uintptr_t)qLen l:(intptr_t)q];
        if (pos < 0) break;
        count++;
        intptr_t matchEnd = [self sci:h m:SCI_GETTARGETEND w:0 l:0];
        from = (matchEnd > pos) ? matchEnd : pos + 1;   // zero-length safety
    }
    return count;
}

// Replace every match in the handle's current document. `repl` must already be
// EOL-normalized for this document. The document length is re-read every
// iteration (it changes as we replace); the from-advance guard keeps
// zero-length regex matches from looping forever.
- (intptr_t)replaceAllOn:(NppHandle)h query:(NSString *)query
             replacement:(NSString *)repl flags:(int)flags regex:(BOOL)isRegex {
    const char *q = query.UTF8String;
    intptr_t qLen = (intptr_t)strlen(q);
    const char *r = repl.UTF8String;
    [self sci:h m:SCI_SETSEARCHFLAGS w:(uintptr_t)flags l:0];
    intptr_t from = 0, count = 0;
    while (from <= [self sci:h m:SCI_GETLENGTH w:0 l:0]) {
        [self sci:h m:SCI_SETTARGETSTART w:(uintptr_t)from l:0];
        [self sci:h m:SCI_SETTARGETEND
              w:(uintptr_t)[self sci:h m:SCI_GETLENGTH w:0 l:0] l:0];
        intptr_t pos = [self sci:h m:SCI_SEARCHINTARGET w:(uintptr_t)qLen l:(intptr_t)q];
        if (pos < 0) break;
        [self sci:h m:(isRegex ? SCI_REPLACETARGETRE : SCI_REPLACETARGET)
              w:(uintptr_t)(intptr_t)-1 l:(intptr_t)r];
        count++;
        intptr_t newEnd = [self sci:h m:SCI_GETTARGETEND w:0 l:0];
        from = (newEnd > pos) ? newEnd : pos + 1;       // zero-length safety
    }
    return count;
}

// replace_in_documents — find-and-replace across every open tab (same
// activation sweep as find_in_documents). One undo unit PER DOCUMENT (Cmd+Z
// in a tab reverts that tab). Documents are modified but NOT saved.
- (NSString *)toolReplaceAll:(NSDictionary *)a isError:(BOOL *)err {
    NSString *query = [a[@"query"] isKindOfClass:[NSString class]] ? a[@"query"] : nil;
    if (!query.length) return [self errText:@"Missing 'query'" isError:err];
    NSString *replacement = [a[@"replacement"] isKindOfClass:[NSString class]] ? a[@"replacement"] : nil;
    if (!replacement) return [self errText:@"Missing 'replacement' (empty string deletes matches)" isError:err];

    BOOL isRegex = [a[@"regex"] boolValue];
    int flags = 0;
    if ([a[@"match_case"] boolValue]) flags |= SCFIND_MATCHCASE;
    if ([a[@"whole_word"] boolValue]) flags |= SCFIND_WHOLEWORD;
    if (isRegex)                      flags |= SCFIND_REGEXP;
    BOOL dryRun = [a[@"dry_run"] boolValue];

    NSMutableSet *only = nil;
    NSArray *idsIn = [a[@"buffer_ids"] isKindOfClass:[NSArray class]] ? a[@"buffer_ids"] : nil;
    if (idsIn) {
        only = [NSMutableSet set];
        for (id bid in idsIn) {
            intptr_t v = nppParseBufferId(bid);
            if (!v) return [self errText:@"Invalid entry in 'buffer_ids'" isError:err];
            [only addObject:@(v)];
        }
        if (!only.count) return [self errText:@"'buffer_ids' must be non-empty when given" isError:err];
    }
    NSDictionary *expectShas = [a[@"expected_sha256s"] isKindOfClass:[NSDictionary class]]
                               ? a[@"expected_sha256s"] : nil;

    intptr_t originalId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    NSMutableArray *docs = [NSMutableArray array];
    NSMutableArray *skipped = [NSMutableArray array];
    intptr_t searched = 0, total = 0;

    for (int view = 0; view <= 1; view++) {
        intptr_t n = [self npp:NPPM_GETNBOPENFILES w:0 l:(view == 0 ? PRIMARY_VIEW : SECOND_VIEW)];
        for (intptr_t i = 0; i < n; i++) {
            intptr_t bufId = [self npp:NPPM_GETBUFFERIDFROMPOS w:(uintptr_t)i l:view];
            if (!bufId) continue;
            if (only && ![only containsObject:@(bufId)]) continue;
            if (![self activateBufferId:bufId]) continue;   // vanished mid-sweep
            searched++;

            NppHandle h = [self curSci];
            if (!h) continue;
            NSString *idStr = [NSString stringWithFormat:@"0x%lx", (unsigned long)bufId];

            char pathBuf[2048]; pathBuf[0] = 0;
            [self npp:NPPM_GETFULLPATHFROMBUFFERID w:(uintptr_t)bufId l:(intptr_t)pathBuf];
            BOOL untitled = pathBuf[0] == 0;
            NSString *path = untitled ? nil : [NSString stringWithUTF8String:pathBuf];
            NSDictionary *meta = @{
                @"buffer_id": idStr,
                @"path": path ?: [NSNull null],
                @"filename": path ? path.lastPathComponent : [NSNull null],
                @"is_untitled": @(untitled),
                @"view": view == 0 ? @"main" : @"sub",
            };

            // Never write into a read-only document.
            if (!dryRun && [self sci:h m:SCI_GETREADONLY w:0 l:0]) {
                NSMutableDictionary *e = [meta mutableCopy];
                e[@"skipped"] = @"read_only";
                [skipped addObject:e];
                continue;
            }
            // Optimistic concurrency, per document: a stale sha skips the doc.
            NSString *expect = [expectShas[idStr] isKindOfClass:[NSString class]]
                               ? expectShas[idStr] : nil;
            if (!dryRun && expect.length) {
                NSString *now = [self docSha256:h];
                if ([now caseInsensitiveCompare:expect] != NSOrderedSame) {
                    NSMutableDictionary *e = [meta mutableCopy];
                    e[@"skipped"] = @"sha_mismatch";
                    e[@"current_sha256"] = now;
                    [skipped addObject:e];
                    continue;
                }
            }

            intptr_t count;
            if (dryRun) {
                count = [self countMatchesOn:h query:query flags:flags];
                if (!count) continue;
                NSMutableDictionary *e = [meta mutableCopy];
                e[@"would_replace_count"] = @(count);
                [docs addObject:e];
            } else {
                NSString *norm = [self normalizeEOLs:replacement forSci:h];
                [self sci:h m:SCI_BEGINUNDOACTION w:0 l:0];
                count = [self replaceAllOn:h query:query replacement:norm
                                     flags:flags regex:isRegex];
                [self sci:h m:SCI_ENDUNDOACTION w:0 l:0];
                if (!count) continue;
                NSMutableDictionary *e = [meta mutableCopy];
                e[@"replaced_count"] = @(count);
                e[@"content_sha256"] = [self docSha256:h];
                [docs addObject:e];
            }
            total += count;
        }
    }

    if (originalId) [self activateBufferId:originalId];

    return [self jsonString:@{
        @"query": query,
        @"replacement": replacement,
        @"dry_run": @(dryRun),
        @"searched_document_count": @(searched),
        dryRun ? @"total_would_replace" : @"total_replaced": @(total),
        @"documents": docs,
        @"skipped": skipped,
        @"note": dryRun
            ? @"Dry run: nothing was modified."
            : @"Documents were modified but NOT saved (use save_all / "
              @"save_document). Each document is one undo step (Cmd+Z in its "
              @"tab reverts it). The previously active tab has been restored."
    }];
}

// ═══════════════════════════════════════════════════════════════════════════
// Phase 2 — write tools
// Single-phase tools run on the MAIN thread (dispatched by mcpCallTool).
// ═══════════════════════════════════════════════════════════════════════════

- (NSString *)toolReplaceSelection:(NSDictionary *)a isError:(BOOL *)err {
    NSString *text = [a[@"text"] isKindOfClass:[NSString class]] ? a[@"text"] : nil;
    if (!text) return [self errText:@"Missing 'text'" isError:err];
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    const char *utf8 = [self normalizeEOLs:text forSci:h].UTF8String;
    [self sci:h m:SCI_REPLACESEL w:0 l:(intptr_t)utf8];   // one undo unit
    intptr_t caret = [self sci:h m:SCI_GETCURRENTPOS w:0 l:0];
    return [self jsonString:@{
        @"replaced": @YES,
        @"caret_line": @([self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)caret l:0] + 1),
        @"line_count": @([self sci:h m:SCI_GETLINECOUNT w:0 l:0]),
        @"content_sha256": [self docSha256:h]
    }];
}

- (NSString *)toolInsertAtCaret:(NSDictionary *)a isError:(BOOL *)err {
    NSString *text = [a[@"text"] isKindOfClass:[NSString class]] ? a[@"text"] : nil;
    if (!text) return [self errText:@"Missing 'text'" isError:err];
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    NSString *norm = [self normalizeEOLs:text forSci:h];
    const char *utf8 = norm.UTF8String;
    intptr_t pos = [self sci:h m:SCI_GETCURRENTPOS w:0 l:0];
    [self sci:h m:SCI_INSERTTEXT w:(uintptr_t)pos l:(intptr_t)utf8];
    [self sci:h m:SCI_GOTOPOS w:(uintptr_t)(pos + (intptr_t)strlen(utf8)) l:0];
    return [self jsonString:@{
        @"inserted_bytes": @((long)strlen(utf8)),
        @"line_count": @([self sci:h m:SCI_GETLINECOUNT w:0 l:0]),
        @"content_sha256": [self docSha256:h]
    }];
}

- (NSString *)toolApplyTextEdits:(NSDictionary *)a isError:(BOOL *)err {
    NSString *selErr = nil;
    if (![self selectTargetBuffer:a error:&selErr]) return [self errText:selErr isError:err];
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];

    NSArray *editsIn = [a[@"edits"] isKindOfClass:[NSArray class]] ? a[@"edits"] : nil;
    if (!editsIn.count) return [self errText:@"'edits' must be a non-empty array" isError:err];

    // Optimistic concurrency: refuse when the buffer no longer matches what
    // the agent last read — the guard that makes agent edits trustworthy.
    NSString *expect = [a[@"expected_sha256"] isKindOfClass:[NSString class]] ? a[@"expected_sha256"] : nil;
    if (expect.length) {
        NSString *now = [self docSha256:h];
        if ([now caseInsensitiveCompare:expect] != NSOrderedSame) {
            if (err) *err = YES;
            return [self jsonString:@{
                @"error": @"Buffer changed since it was read (sha256 mismatch). "
                          @"Re-read with get_text and re-apply.",
                @"current_sha256": now }];
        }
    }

    // Validate every edit up front — all-or-nothing, no partial application.
    intptr_t lineCount = [self sci:h m:SCI_GETLINECOUNT w:0 l:0];
    NSMutableArray<NSDictionary *> *edits = [NSMutableArray arrayWithCapacity:editsIn.count];
    for (id e in editsIn) {
        if (![e isKindOfClass:[NSDictionary class]] ||
            ![e[@"start_line"] isKindOfClass:[NSNumber class]] ||
            ![e[@"end_line"]   isKindOfClass:[NSNumber class]] ||
            ![e[@"text"]       isKindOfClass:[NSString class]])
            return [self errText:@"Each edit needs integer start_line/end_line and string text" isError:err];
        intptr_t s  = [e[@"start_line"] integerValue];
        intptr_t eL = [e[@"end_line"]   integerValue];
        BOOL isInsert = (eL == s - 1);
        if (isInsert) {
            if (s < 1 || s > lineCount + 1)
                return [self errText:[NSString stringWithFormat:
                    @"Insert line %ld out of range (1..%ld)", (long)s, (long)lineCount + 1] isError:err];
        } else {
            if (s < 1 || eL < s || eL > lineCount)
                return [self errText:[NSString stringWithFormat:
                    @"Bad line range %ld..%ld (document has %ld lines; end_line = start_line - 1 "
                    @"for inserts)", (long)s, (long)eL, (long)lineCount] isError:err];
        }
        [edits addObject:@{ @"s": @(s), @"e": @(eL), @"insert": @(isInsert), @"text": e[@"text"] }];
    }
    // Sort ascending by start (inserts before replaces at the same line so the
    // reversed application below lands insert text ABOVE the replacement).
    [edits sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        intptr_t sx = [x[@"s"] integerValue], sy = [y[@"s"] integerValue];
        if (sx != sy) return sx < sy ? NSOrderedAscending : NSOrderedDescending;
        BOOL ix = [x[@"insert"] boolValue], iy = [y[@"insert"] boolValue];
        if (ix != iy) return ix ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    intptr_t prevEnd = 0;   // last line consumed by the previous edit
    for (NSDictionary *e in edits) {
        intptr_t s = [e[@"s"] integerValue];
        intptr_t effEnd = [e[@"insert"] boolValue] ? s - 1 : [e[@"e"] integerValue];
        if (s <= prevEnd)
            return [self errText:@"Edits overlap — ranges must be disjoint" isError:err];
        prevEnd = MAX(prevEnd, effEnd);
    }

    // Apply bottom-up inside ONE undo action: earlier line numbers stay valid,
    // and ⌘Z reverts the whole agent edit in a single step.
    [self sci:h m:SCI_BEGINUNDOACTION w:0 l:0];
    for (NSDictionary *e in [[edits reverseObjectEnumerator] allObjects]) {
        intptr_t s  = [e[@"s"] integerValue];
        intptr_t eL = [e[@"e"] integerValue];
        BOOL isInsert = [e[@"insert"] boolValue];
        intptr_t curLines = [self sci:h m:SCI_GETLINECOUNT w:0 l:0];
        intptr_t curLen   = [self sci:h m:SCI_GETLENGTH w:0 l:0];
        intptr_t startByte, endByte;
        if (isInsert) {
            startByte = endByte = (s <= curLines)
                ? [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)(s - 1) l:0] : curLen;
        } else {
            startByte = [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)(s - 1) l:0];
            endByte   = (eL >= curLines) ? curLen
                        : [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)eL l:0];
        }
        const char *utf8 = [self normalizeEOLs:e[@"text"] forSci:h].UTF8String;
        [self sci:h m:SCI_SETTARGETSTART w:(uintptr_t)startByte l:0];
        [self sci:h m:SCI_SETTARGETEND   w:(uintptr_t)endByte l:0];
        [self sci:h m:SCI_REPLACETARGET  w:(uintptr_t)strlen(utf8) l:(intptr_t)utf8];
    }
    [self sci:h m:SCI_ENDUNDOACTION w:0 l:0];

    return [self jsonString:@{
        @"applied_edits": @(edits.count),
        @"line_count": @([self sci:h m:SCI_GETLINECOUNT w:0 l:0]),
        @"content_sha256": [self docSha256:h]
    }];
}

- (NSString *)toolSetSelection:(NSDictionary *)a isError:(BOOL *)err {
    NppHandle h = [self curSci];
    if (!h) return [self errText:@"No active editor" isError:err];
    if (![a[@"start_line"] isKindOfClass:[NSNumber class]])
        return [self errText:@"Missing 'start_line'" isError:err];
    intptr_t lineCount = [self sci:h m:SCI_GETLINECOUNT w:0 l:0];

    // 1-based line/column → byte position. Column advances CHARACTERS
    // (SCI_POSITIONRELATIVE — multibyte-safe), clamped to the line end.
    intptr_t (^posFor)(intptr_t, intptr_t) = ^intptr_t(intptr_t line1, intptr_t col1) {
        intptr_t line = MAX((intptr_t)1, MIN(line1, lineCount)) - 1;
        intptr_t pos  = [self sci:h m:SCI_POSITIONFROMLINE w:(uintptr_t)line l:0];
        intptr_t lineEnd = [self sci:h m:SCI_GETLINEENDPOSITION w:(uintptr_t)line l:0];
        if (col1 > 1) {
            intptr_t moved = [self sci:h m:SCI_POSITIONRELATIVE
                                      w:(uintptr_t)pos l:(intptr_t)(col1 - 1)];
            pos = (moved > 0) ? MIN(moved, lineEnd) : lineEnd;
        }
        return pos;
    };
    intptr_t sLine = [a[@"start_line"] integerValue];
    intptr_t sCol  = [a[@"start_column"] isKindOfClass:[NSNumber class]] ? [a[@"start_column"] integerValue] : 1;
    intptr_t start = posFor(sLine, sCol);
    intptr_t end   = start;
    if ([a[@"end_line"] isKindOfClass:[NSNumber class]]) {
        intptr_t eCol = [a[@"end_column"] isKindOfClass:[NSNumber class]]
                        ? [a[@"end_column"] integerValue]
                        : ([self sci:h m:SCI_GETLINEENDPOSITION
                                  w:(uintptr_t)(MIN([a[@"end_line"] integerValue], lineCount) - 1) l:0] + 1);
        end = posFor([a[@"end_line"] integerValue], eCol);
    }
    [self sci:h m:SCI_SETSEL w:(uintptr_t)start l:end];
    [self sci:h m:SCI_SCROLLCARET w:0 l:0];
    return [self jsonString:@{
        @"selection": @{ @"start": @(start), @"end": @(end) },
        @"caret_line": @([self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)end l:0] + 1)
    }];
}

- (NSString *)toolSetLanguage:(NSDictionary *)a isError:(BOOL *)err {
    NSString *lang = [[a[@"language"] isKindOfClass:[NSString class]] ? a[@"language"] : @"" lowercaseString];
    if (!lang.length) return [self errText:@"Missing 'language'" isError:err];
    NSNumber *lt = nppLangNameToType()[lang];
    if (!lt) return [self errText:[NSString stringWithFormat:
        @"Unknown language '%@' (use canonical names: python, cpp, json, xml, yaml, …)", lang] isError:err];
    intptr_t bufId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    if (![self npp:NPPM_SETBUFFERLANGTYPE w:(uintptr_t)bufId l:lt.intValue])
        return [self errText:@"Host refused the language change" isError:err];
    char langBuf[1024]; langBuf[0] = 0;
    [self npp:NPPM_GETLANGUAGENAME w:(uintptr_t)lt.intValue l:(intptr_t)langBuf];
    return [self jsonString:@{
        @"language": langBuf[0] ? [NSString stringWithUTF8String:langBuf] : lang,
        @"applied": @YES
    }];
}

- (NSString *)toolActivateDocument:(NSDictionary *)a isError:(BOOL *)err {
    if (a[@"buffer_id"]) {
        NSString *selErr = nil;
        if (![self selectTargetBuffer:a error:&selErr]) return [self errText:selErr isError:err];
    } else if ([a[@"path"] isKindOfClass:[NSString class]] && [a[@"path"] length]) {
        if (![self npp:NPPM_SWITCHTOFILE w:0 l:(intptr_t)[a[@"path"] UTF8String]])
            return [self errText:@"That path is not open in any tab (use open_file to open it)" isError:err];
    } else {
        return [self errText:@"Pass buffer_id or path" isError:err];
    }
    return [self toolActiveDocument:err];
}

- (NSString *)toolSaveDocument:(NSDictionary *)a isError:(BOOL *)err {
    NSString *selErr = nil;
    if (![self selectTargetBuffer:a error:&selErr]) return [self errText:selErr isError:err];
    char pathBuf[2048]; pathBuf[0] = 0;
    [self npp:NPPM_GETFULLCURRENTPATH w:0 l:(intptr_t)pathBuf];
    if (pathBuf[0] == 0)
        return [self errText:@"Untitled document — saving it needs the user's Save As dialog "
                             @"(they can do it, or you can copy the text elsewhere)" isError:err];
    if (![self npp:NPPM_SAVECURRENTFILE w:0 l:0])
        return [self errText:@"Save failed (write-protected path or disk error)" isError:err];
    return [self jsonString:@{ @"saved": @YES,
                               @"path": [NSString stringWithUTF8String:pathBuf] }];
}

- (NSString *)toolSaveAll:(NSDictionary *)a isError:(BOOL *)err {
    (void)a; (void)err;
    // Host-side NPPM_SAVEALLFILES saves NAMED modified files only — untitled
    // buffers are skipped by design (no agent-triggered Save As dialog storms).
    intptr_t any = [self npp:NPPM_SAVEALLFILES w:0 l:0];
    return [self jsonString:@{
        @"saved_any": @(any != 0),
        @"note": @"Named modified files saved; untitled documents (if any) were "
                 @"skipped — those need the user's own Save As."
    }];
}

- (NSString *)toolReloadDocument:(NSDictionary *)a isError:(BOOL *)err {
    NSString *path = [a[@"path"] isKindOfClass:[NSString class]] ? a[@"path"] : nil;
    if (!path.length && a[@"buffer_id"]) {
        intptr_t bufId = nppParseBufferId(a[@"buffer_id"]);
        char pathBuf[2048]; pathBuf[0] = 0;
        if (bufId) [self npp:NPPM_GETFULLPATHFROMBUFFERID w:(uintptr_t)bufId l:(intptr_t)pathBuf];
        if (pathBuf[0]) path = [NSString stringWithUTF8String:pathBuf];
    }
    if (!path.length)
        return [self errText:@"Pass path or the buffer_id of a saved document" isError:err];
    if (![self npp:NPPM_RELOADFILE w:0 l:(intptr_t)path.UTF8String])
        return [self errText:@"Reload failed — is that file open in a tab?" isError:err];
    NSDictionary *extra = @{};
    char cur[2048]; cur[0] = 0;
    [self npp:NPPM_GETFULLCURRENTPATH w:0 l:(intptr_t)cur];
    if (cur[0] && [path isEqualToString:[NSString stringWithUTF8String:cur]])
        extra = @{ @"content_sha256": [self docSha256:[self curSci]] };
    NSMutableDictionary *r = [@{ @"reloaded": @YES, @"path": path } mutableCopy];
    [r addEntriesFromDictionary:extra];
    return [self jsonString:r];
}

// ── two-phase tools (run on the SERVER thread; see mcpCallTool) ─────────────

- (NSString *)toolCreateDocumentTwoPhase:(NSDictionary *)a isError:(BOOL *)err {
    NSString *text = [a[@"text"] isKindOfClass:[NSString class]] ? a[@"text"] : nil;
    NSString *lang = [([a[@"language"] isKindOfClass:[NSString class]] ? a[@"language"] : @"") lowercaseString];

    __block intptr_t prevId = 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        prevId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
        [self npp:NPPM_MENUCOMMAND w:0 l:kIdmFileNew];   // host runs newDocument: async
    });
    // Main-queue FIFO: the host's async newDocument: block runs between hops.
    __block NSString *result = nil;
    __block BOOL failed = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        intptr_t newId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
        if (!newId || newId == prevId) {
            failed = YES;
            result = [self jsonString:@{ @"error": @"New tab did not open" }];
            return;
        }
        NppHandle h = [self curSci];
        if (text.length) {
            const char *utf8 = [self normalizeEOLs:text forSci:h].UTF8String;
            [self sci:h m:SCI_ADDTEXT w:(uintptr_t)strlen(utf8) l:(intptr_t)utf8];
        }
        NSString *appliedLang = nil;
        if (lang.length) {
            NSNumber *lt = nppLangNameToType()[lang];
            if (lt && [self npp:NPPM_SETBUFFERLANGTYPE w:(uintptr_t)newId l:lt.intValue])
                appliedLang = lang;
        }
        NSMutableDictionary *r = [@{
            @"buffer_id": [NSString stringWithFormat:@"0x%lx", (unsigned long)newId],
            @"line_count": @([self sci:h m:SCI_GETLINECOUNT w:0 l:0]),
            @"content_sha256": [self docSha256:h],
        } mutableCopy];
        if (appliedLang) r[@"language"] = appliedLang;
        else if (lang.length) r[@"language_note"] =
            @"Language not applied (unknown name — see set_language for canonical names).";
        result = [self jsonString:r];
    });
    if (failed && err) *err = YES;
    return result;
}

- (NSString *)toolOpenFileTwoPhase:(NSDictionary *)a isError:(BOOL *)err {
    NSString *path = [[a[@"path"] isKindOfClass:[NSString class]] ? a[@"path"] : @"" stringByStandardizingPath];
    if (!path.length || ![path hasPrefix:@"/"]) {
        if (err) *err = YES;
        return [self jsonString:@{ @"error": @"Pass an absolute file path" }];
    }
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] || isDir) {
        if (err) *err = YES;
        return [self jsonString:@{ @"error": [NSString stringWithFormat:
            @"No such file: %@", path] }];
    }

    dispatch_sync(dispatch_get_main_queue(), ^{
        [self npp:NPPM_DOOPEN w:0 l:(intptr_t)path.UTF8String];   // host opens async
    });
    __block NSString *result = nil;
    __block BOOL failed = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        char cur[2048]; cur[0] = 0;
        [self npp:NPPM_GETFULLCURRENTPATH w:0 l:(intptr_t)cur];
        NSString *active = cur[0] ? [[NSString stringWithUTF8String:cur] stringByStandardizingPath] : @"";
        if (![active isEqualToString:path]) {
            failed = YES;
            result = [self jsonString:@{ @"error": [NSString stringWithFormat:
                @"Host did not open %@ (encoding dialog pending, or open failed)", path] }];
            return;
        }
        result = [self toolActiveDocument:NULL];
    });
    if (failed && err) *err = YES;
    return result;
}

- (NSString *)toolCloseDocumentTwoPhase:(NSDictionary *)a isError:(BOOL *)err {
    BOOL discard = [a[@"discard"] isKindOfClass:[NSNumber class]] && [a[@"discard"] boolValue];

    __block intptr_t targetId = 0;
    __block NSString *earlyError = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSString *selErr = nil;
        if (![self selectTargetBuffer:a error:&selErr]) { earlyError = selErr; return; }
        targetId = [self npp:NPPM_GETCURRENTBUFFERID w:0 l:0];
        NppHandle h = [self curSci];
        if (!h || !targetId) { earlyError = @"No active editor"; return; }
        BOOL dirty = [self sci:h m:SCI_GETMODIFY w:0 l:0] != 0;
        if (dirty && !discard) {
            earlyError = @"Document has unsaved changes. Save it first (save_document) "
                         @"or pass discard:true to close anyway (loses the changes).";
            return;
        }
        // Discard: mark the buffer clean (SCN_SAVEPOINTREACHED clears the
        // host's modified flag) so the host's close path won't prompt.
        if (dirty) [self sci:h m:SCI_SETSAVEPOINT w:0 l:0];
        [self npp:NPPM_MENUCOMMAND w:0 l:kIdmFileClose];   // host closes async
    });
    if (earlyError) {
        if (err) *err = YES;
        return [self jsonString:@{ @"error": earlyError }];
    }
    __block NSString *result = nil;
    __block BOOL failed = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        // Success = the buffer id no longer resolves in any view. (Tab counts
        // can't be used: closing the last tab auto-opens a fresh untitled one.)
        BOOL closed = [self npp:NPPM_GETPOSFROMBUFFERID w:(uintptr_t)targetId l:0] < 0;
        if (!closed) {
            failed = YES;
            result = [self jsonString:@{ @"error":
                @"Close was refused by the editor (pinned tab?). The tab is still open." }];
            return;
        }
        result = [self jsonString:@{ @"closed": @YES }];
    });
    if (failed && err) *err = YES;
    return result;
}

@end
