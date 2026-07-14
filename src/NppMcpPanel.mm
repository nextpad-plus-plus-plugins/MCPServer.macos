// NppMcpPanel.mm — see NppMcpPanel.h.
//
// Layout (mirrors the Analyse Plugin panel): a settings block pinned to the top,
// a thin divider, then a scrollable request/activity log filling the rest.

#import "NppMcpPanel.h"
#import "NppMcpController.h"

@implementation NppMcpPanel {
    __weak NppMcpController *_c;

    NSTextField   *_statusDot;
    NSTextField   *_statusLabel;
    NSButton      *_startStopBtn;
    NSTextField   *_portField;
    NSSecureTextField *_tokenField;
    NSButton      *_allowCreateCheck;   // write scope: create new tabs
    NSButton      *_allowEditCheck;     // write scope: edit buffers
    NSButton      *_allowFilesCheck;    // write scope: file/tab operations
    NSButton      *_autoStartCheck;

    NSTextView    *_logView;
    NSScrollView  *_logScroll;
    NSDateFormatter *_stamp;
}

- (instancetype)initWithController:(NppMcpController *)controller {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, 340, 460)])) {
        _c = controller;
        _stamp = [[NSDateFormatter alloc] init];
        _stamp.dateFormat = @"HH:mm:ss";
        [self buildUI];
        [self refreshFromController];
    }
    return self;
}

// ── helpers ─────────────────────────────────────────────────────────────────
- (NSTextField *)label:(NSString *)s {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = [NSFont systemFontOfSize:11];
    t.textColor = [NSColor secondaryLabelColor];
    return t;
}
- (NSButton *)button:(NSString *)title action:(SEL)sel {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:sel];
    b.bezelStyle = NSBezelStyleRounded;
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:11];
    return b;
}
- (NSButton *)check:(NSString *)title action:(SEL)sel {
    NSButton *b = [NSButton checkboxWithTitle:title target:self action:sel];
    b.font = [NSFont systemFontOfSize:11];
    return b;
}
- (NSStackView *)hrow:(NSArray<NSView *> *)views {
    NSStackView *h = [NSStackView stackViewWithViews:views];
    h.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    h.spacing = 6;
    h.alignment = NSLayoutAttributeCenterY;
    return h;
}

- (void)buildUI {
    // ── settings block ──
    _statusDot   = [NSTextField labelWithString:@"●"];
    _statusDot.font = [NSFont systemFontOfSize:13];
    _statusLabel = [NSTextField labelWithString:@"Stopped"];
    _statusLabel.font = [NSFont boldSystemFontOfSize:12];
    _startStopBtn = [self button:@"Start" action:@selector(onStartStop:)];

    _portField = [[NSTextField alloc] init];
    _portField.font = [NSFont systemFontOfSize:11];
    _portField.controlSize = NSControlSizeSmall;
    _portField.target = self;
    _portField.action = @selector(onPort:);
    [_portField.widthAnchor constraintEqualToConstant:64].active = YES;

    _tokenField = [[NSSecureTextField alloc] init];
    _tokenField.font = [NSFont systemFontOfSize:11];
    _tokenField.controlSize = NSControlSizeSmall;
    _tokenField.editable = NO;
    _tokenField.selectable = YES;
    [_tokenField.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;

    // Write scopes — read tools are always on; each write category is a
    // separate, deliberate grant (all default OFF = read-only server).
    _allowCreateCheck = [self check:@"Allow creating new tabs"  action:@selector(onScope:)];
    _allowEditCheck   = [self check:@"Allow editing documents"  action:@selector(onScope:)];
    _allowFilesCheck  = [self check:@"Allow file operations (open/save/close)" action:@selector(onScope:)];
    _autoStartCheck   = [self check:@"Start server when Nextpad++ launches" action:@selector(onAutoStart:)];

    NSStackView *settings = [NSStackView stackViewWithViews:@[
        [self hrow:@[ _statusDot, _statusLabel, [NSView new], _startStopBtn ]],
        [self hrow:@[ [self label:@"Port"], _portField,
                      [self button:@"Apply" action:@selector(onPort:)] ]],
        [self hrow:@[ [self label:@"Token"], _tokenField,
                      [self button:@"Copy" action:@selector(onCopyToken:)],
                      [self button:@"Regenerate" action:@selector(onRegen:)] ]],
        [self label:@"Agent write access (off = read-only):"],
        _allowCreateCheck,
        _allowEditCheck,
        _allowFilesCheck,
        _autoStartCheck,
        [self label:@"Copy client setup:"],
        [self hrow:@[ [self button:@"Claude Code" action:@selector(onCopyClaude:)],
                      [self button:@"Cursor / VS Code" action:@selector(onCopyCursor:)],
                      [self button:@"Claude Desktop" action:@selector(onCopyDesktop:)] ]],
    ]];
    settings.orientation = NSUserInterfaceLayoutOrientationVertical;
    settings.alignment = NSLayoutAttributeLeading;
    settings.spacing = 7;
    settings.edgeInsets = NSEdgeInsetsMake(10, 10, 8, 10);
    settings.translatesAutoresizingMaskIntoConstraints = NO;
    // Stretch the port/token rows to the panel width.
    [settings setHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSBox *divider = [[NSBox alloc] init];
    divider.boxType = NSBoxSeparator;
    divider.translatesAutoresizingMaskIntoConstraints = NO;

    // ── log block ──
    _logScroll = [[NSScrollView alloc] init];
    _logScroll.hasVerticalScroller = YES;
    _logScroll.borderType = NSNoBorder;
    _logScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _logView = [[NSTextView alloc] init];
    _logView.editable = NO;
    _logView.richText = NO;
    _logView.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
    _logView.textColor = [NSColor labelColor];
    _logView.minSize = NSMakeSize(0, 0);
    _logView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    _logView.verticallyResizable = YES;
    _logView.horizontallyResizable = NO;
    _logView.autoresizingMask = NSViewWidthSizable;
    _logView.textContainer.widthTracksTextView = YES;
    _logScroll.documentView = _logView;

    [self addSubview:settings];
    [self addSubview:divider];
    [self addSubview:_logScroll];

    [NSLayoutConstraint activateConstraints:@[
        [settings.topAnchor constraintEqualToAnchor:self.topAnchor],
        [settings.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [settings.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [divider.topAnchor constraintEqualToAnchor:settings.bottomAnchor constant:2],
        [divider.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [_logScroll.topAnchor constraintEqualToAnchor:divider.bottomAnchor],
        [_logScroll.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_logScroll.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_logScroll.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];

    [self appendLog:@"MCP Server panel ready. Read tools always on; grant write access above."];
}

// ── control actions ─────────────────────────────────────────────────────────
- (void)onStartStop:(id)s { [_c setServerEnabled:![_c serverRunning]]; }
- (void)onPort:(id)s {
    int p = _portField.intValue;
    if (p > 0 && p <= 65535) [_c setServerPort:p];
    else [self refreshFromController];
}
- (void)onCopyToken:(id)s {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:[_c authToken] forType:NSPasteboardTypeString];
    [self appendLog:@"⧉ Token copied to clipboard"];
}
- (void)onRegen:(id)s { [_c regenerateToken]; }
- (void)onScope:(id)s {
    if (s == _allowCreateCheck)     [_c setAllowCreate:(_allowCreateCheck.state == NSControlStateValueOn)];
    else if (s == _allowEditCheck)  [_c setAllowEdit:(_allowEditCheck.state  == NSControlStateValueOn)];
    else if (s == _allowFilesCheck) [_c setAllowFiles:(_allowFilesCheck.state == NSControlStateValueOn)];
}
- (void)onAutoStart:(id)s { [_c setAutoStart:(_autoStartCheck.state == NSControlStateValueOn)]; }

- (void)copySnippet:(NSString *)client name:(NSString *)name {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:[_c setupSnippetForClient:client] forType:NSPasteboardTypeString];
    [self appendLog:[NSString stringWithFormat:@"⧉ Copied %@ setup to clipboard", name]];
}
- (void)onCopyClaude:(id)s  { [self copySnippet:@"claude"  name:@"Claude Code"]; }
- (void)onCopyCursor:(id)s  { [self copySnippet:@"cursor"  name:@"Cursor / VS Code"]; }
- (void)onCopyDesktop:(id)s { [self copySnippet:@"desktop" name:@"Claude Desktop"]; }

// Informal host protocol: -panelWillClose is invoked whenever the host hides
// this panel — including a click on the PanelFrame X. Tell the controller so it
// clears the "Show MCP Server Panel" menu check.
- (void)panelWillClose {
    [_c panelDidClose];
}

// ── state sync ──────────────────────────────────────────────────────────────
- (void)refreshFromController {
    if (!_c) return;
    BOOL running = [_c serverRunning];
    _statusDot.textColor = running ? [NSColor systemGreenColor] : [NSColor systemGrayColor];
    _statusLabel.stringValue = running
        ? [NSString stringWithFormat:@"Running · 127.0.0.1:%d", [_c serverPort]]
        : @"Stopped";
    _startStopBtn.title = running ? @"Stop" : @"Start";
    if (![_portField.stringValue isEqualToString:[NSString stringWithFormat:@"%d", [_c serverPort]]])
        _portField.stringValue = [NSString stringWithFormat:@"%d", [_c serverPort]];
    _tokenField.stringValue = [_c authToken] ?: @"";
    _allowCreateCheck.state = [_c allowCreate] ? NSControlStateValueOn : NSControlStateValueOff;
    _allowEditCheck.state   = [_c allowEdit]   ? NSControlStateValueOn : NSControlStateValueOff;
    _allowFilesCheck.state  = [_c allowFiles]  ? NSControlStateValueOn : NSControlStateValueOff;
    _autoStartCheck.state   = [_c autoStart]   ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)appendLog:(NSString *)line {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appendLog:line]; });
        return;
    }
    NSString *entry = [NSString stringWithFormat:@"%@  %@\n", [_stamp stringFromDate:[NSDate date]], line];
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:entry attributes:@{
        NSFontAttributeName: _logView.font,
        NSForegroundColorAttributeName: [NSColor labelColor]
    }];
    [_logView.textStorage appendAttributedString:as];
    [_logView scrollRangeToVisible:NSMakeRange(_logView.string.length, 0)];
}

@end
