// NppMcpController.mm — see NppMcpController.h.

#import "NppMcpController.h"
#import "NppMcpPanel.h"
#include "Scintilla.h"

// The global the SendMessage(...) compat macro binds to (declared in PluginEntry.mm).
extern NppData nppData;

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
    BOOL           _cfgReadOnly;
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
        _cfgReadOnly = YES;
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
    } else if (code == NPPN_SHUTDOWN || code == NPPN_BEFORESHUTDOWN) {
        [_server stop];
        if (_panelHandle) { [self npp:NPPM_DMM_UNREGISTERPANEL w:(uintptr_t)_panelHandle l:0]; _panelHandle = 0; }
    }
}

- (intptr_t)messageProc:(uint32_t)msg wParam:(uintptr_t)wParam lParam:(intptr_t)lParam {
    return 0;   // no inter-plugin messages in Phase 1
}

// ── config ──────────────────────────────────────────────────────────────────
- (NSString *)configPath {
    char buf[2048]; buf[0] = 0;
    [self npp:NPPM_GETPLUGINSCONFIGDIR w:sizeof(buf) l:(intptr_t)buf];
    NSString *dir = buf[0] ? [NSString stringWithUTF8String:buf] : NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"NppMcpServer.ini"];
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
        else if ([k isEqualToString:@"readonly"])  _cfgReadOnly = v.intValue != 0;
    }
    if (_cfgToken.length == 0) { _cfgToken = [self generateToken]; [self saveConfig]; }
}

- (void)saveConfig {
    NSString *text = [NSString stringWithFormat:
        @"# Nextpad++ MCP Server config\nport=%d\ntoken=%@\nautostart=%d\nreadonly=%d\n",
        _cfgPort, _cfgToken, _cfgAutoStart ? 1 : 0, _cfgReadOnly ? 1 : 0];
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
        a.informativeText = @"Exposes the live editor (active document, selection, open files, "
                            @"in-document search) to AI agents over the Model Context Protocol.\n\n"
                            @"Local only (127.0.0.1), Bearer-token authenticated. Phase 1 — read-only.\n\n"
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
- (BOOL)isReadOnly     { return _cfgReadOnly; }
- (void)setReadOnly:(BOOL)ro { _cfgReadOnly = ro; [self saveConfig]; }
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
- (BOOL)mcpReadOnly        { return _cfgReadOnly; }

- (void)mcpLog:(NSString *)line {
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_panel appendLog:line]; });
}

- (NSArray<NSDictionary *> *)mcpToolDefinitions { return [self toolDefinitions]; }

- (NSString *)mcpCallTool:(NSString *)name arguments:(NSDictionary *)arguments isError:(BOOL *)isError {
    __block NSString *out = nil;
    __block BOOL err = NO;
    void (^work)(void) = ^{ out = [self runTool:name args:arguments isError:&err]; };
    if ([NSThread isMainThread]) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
    if (isError) *isError = err;
    return out ?: @"{}";
}

// ── tool catalog (JSON-schema for tools/list) ───────────────────────────────
- (NSArray<NSDictionary *> *)toolDefinitions {
    NSDictionary *emptyObj = @{ @"type": @"object", @"properties": @{} };
    return @[
      @{ @"name": @"get_status",
         @"description": @"Server, host, and plugin status (version, port, read-only mode, tool count).",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_active_document",
         @"description": @"Metadata for the document the user is currently editing: path (or untitled), "
                         @"buffer id, language, EOL, dirty flag, length, line count, caret line/column, "
                         @"and the current selection range.",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_selection",
         @"description": @"The text currently selected in the active document (empty if nothing is selected).",
         @"inputSchema": emptyObj },
      @{ @"name": @"get_text",
         @"description": @"The LIVE text of the active document, including unsaved edits. Optionally limit to "
                         @"a 1-based inclusive line range.",
         @"inputSchema": @{ @"type": @"object", @"properties": @{
             @"start_line": @{ @"type": @"integer", @"description": @"1-based first line (optional)" },
             @"end_line":   @{ @"type": @"integer", @"description": @"1-based last line, inclusive (optional)" } } } },
      @{ @"name": @"get_caret_context",
         @"description": @"The lines around the caret in the active document — for 'look at what I'm on'.",
         @"inputSchema": @{ @"type": @"object", @"properties": @{
             @"lines_before": @{ @"type": @"integer", @"description": @"lines above caret (default 20)" },
             @"lines_after":  @{ @"type": @"integer", @"description": @"lines below caret (default 20)" } } } },
      @{ @"name": @"list_open_documents",
         @"description": @"The open, SAVED files across both editor views, with which one is active. "
                         @"(Untitled tabs aren't listed in this phase — use get_active_document for the current one.)",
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
    ];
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
    return [self errText:[NSString stringWithFormat:@"Unknown tool: %@", name] isError:err];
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
                      @"bind": @"127.0.0.1", @"auth": @"bearer-token", @"read_only": @(_cfgReadOnly) },
        @"host":   @{ @"app": @"Nextpad++", @"version": ver,
                      @"npp_api_compat": [NSString stringWithFormat:@"%ld.%ld", (long)(v >> 16), (long)(v & 0xFFFF)] },
        @"plugin": @{ @"name": @"nextpad-mcp", @"version": @"1.0.0", @"phase": @1 },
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
        @"line_count": @(lineCount),
        @"start_line": @(sl || el ? [self sci:h m:SCI_LINEFROMPOSITION w:(uintptr_t)startByte l:0] + 1 : 1),
        @"returned_bytes": @(text.length ? (endByte - startByte) : 0),
        @"truncated": @(truncated),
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
    intptr_t n = [self npp:NPPM_GETNBOPENFILES w:0 l:ALL_OPEN_FILES];
    NSMutableArray *files = [NSMutableArray array];
    if (n > 0) {
        char **arr = (char **)calloc((size_t)n, sizeof(char *));
        for (intptr_t i = 0; i < n; i++) arr[i] = (char *)calloc(2048, 1);
        intptr_t written = [self npp:NPPM_GETOPENFILENAMES w:(uintptr_t)arr l:(intptr_t)n];

        char cur[2048]; cur[0] = 0;
        [self npp:NPPM_GETFULLCURRENTPATH w:0 l:(intptr_t)cur];
        NSString *active = cur[0] ? [NSString stringWithUTF8String:cur] : nil;

        for (intptr_t i = 0; i < written; i++) {
            if (!arr[i] || arr[i][0] == 0) continue;
            NSString *p = [NSString stringWithUTF8String:arr[i]];
            [files addObject:@{ @"path": p, @"filename": p.lastPathComponent,
                                @"is_active": @(active && [active isEqualToString:p]) }];
        }
        for (intptr_t i = 0; i < n; i++) free(arr[i]);
        free(arr);
    }
    return [self jsonString:@{
        @"open_file_count_total": @(n),
        @"named_files": files,
        @"note": @"Untitled (unsaved 'new N') tabs are not enumerable in this phase; "
                 @"call get_active_document for the current one."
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

    const char *q = query.UTF8String;
    intptr_t qLen = (intptr_t)strlen(q);
    intptr_t docLen = [self sci:h m:SCI_GETLENGTH w:0 l:0];

    [self sci:h m:SCI_SETSEARCHFLAGS w:(uintptr_t)flags l:0];
    NSMutableArray *matches = [NSMutableArray array];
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
        if ((intptr_t)matches.count >= maxResults) { truncated = YES; break; }
        [matches addObject:@{ @"line": @(line + 1), @"column": @(col + 1),
                              @"position": @(pos), @"line_text": lineText }];
        from = (matchEnd > pos) ? matchEnd : pos + 1;   // avoid zero-length infinite loop
    }
    return [self jsonString:@{
        @"query": query, @"match_count": @(matches.count), @"truncated": @(truncated),
        @"matches": matches
    }];
}

@end
