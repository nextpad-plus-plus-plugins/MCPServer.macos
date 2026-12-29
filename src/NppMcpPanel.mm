// NppMcpPanel.mm — see NppMcpPanel.h.
//
// Layout: a settings block pinned to the top, then a floating rounded log card
// filling the rest. Styling mirrors the Parakeet panel — a noise-grain textured
// background, a quiet rounded "card" for the log, and a capsule pill button for
// Start/Stop.

#import "NppMcpController.h"
#import "NppMcpPanel.h"

static const CGFloat kMcpPillH = 30;

static BOOL nppMcpDark(NSView *v) {
    return [[v.effectiveAppearance bestMatchFromAppearancesWithNames:
             @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]]
            isEqual:NSAppearanceNameDarkAqua];
}

// A scroll view that never shows a scroller but stays wheel/trackpad scrollable.
@interface _NppMcpQuietScrollView : NSScrollView
@end
@implementation _NppMcpQuietScrollView
- (BOOL)hasVerticalScroller { return NO; }
- (BOOL)hasHorizontalScroller { return NO; }
@end

// White/dark capsule "pill" button with hover + press feedback + colored SF
// Symbol (matches Parakeet's action pills).
@interface _NppMcpPillButton : NSButton
- (void)setPillTitle:(NSString *)title symbol:(NSString *)symbol tint:(NSColor *)tint;
@end
@implementation _NppMcpPillButton {
    NSString *_title;
    NSColor  *_tint;
    BOOL      _hover;
    BOOL      _pressed;
}
- (void)setPillTitle:(NSString *)title symbol:(NSString *)symbol tint:(NSColor *)tint {
    _title = [title copy];
    _tint = tint;
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightSemibold];
    self.image = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title]
                     imageWithSymbolConfiguration:cfg];
    self.contentTintColor = tint;
    [self applyColors];
}
- (void)applyColors {
    BOOL dark = nppMcpDark(self);
    NSColor *base, *hover, *pressed, *text;
    if (dark) {
        base = [NSColor colorWithWhite:0.24 alpha:1.0]; hover = [NSColor colorWithWhite:0.32 alpha:1.0];
        pressed = [NSColor colorWithWhite:0.18 alpha:1.0]; text = [NSColor colorWithWhite:0.96 alpha:1.0];
    } else {
        base = [NSColor whiteColor]; hover = [NSColor colorWithWhite:0.94 alpha:1.0];
        pressed = [NSColor colorWithWhite:0.88 alpha:1.0]; text = [NSColor colorWithWhite:0.12 alpha:1.0];
    }
    NSColor *bg = _pressed ? pressed : (_hover ? hover : base);
    self.wantsLayer = YES;
    self.layer.backgroundColor = bg.CGColor;
    self.layer.cornerRadius = kMcpPillH / 2;
    self.layer.shadowColor = [[NSColor blackColor] CGColor];
    self.layer.shadowOpacity = _hover ? (dark ? 0.55f : 0.28f) : (dark ? 0.40f : 0.18f);
    self.layer.shadowRadius = _hover ? 4.0 : 3.0;
    self.layer.shadowOffset = CGSizeMake(0, -1);
    if (_title)
        self.attributedTitle = [[NSAttributedString alloc] initWithString:_title attributes:@{
            NSForegroundColorAttributeName: text,
            NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium] }];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) [self removeTrackingArea:ta];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect
          owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self applyColors]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self applyColors]; }
- (void)mouseDown:(NSEvent *)e { _pressed = YES; [self applyColors]; [super mouseDown:e]; _pressed = NO; [self applyColors]; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self applyColors]; }
@end

@implementation NppMcpPanel {
    __weak NppMcpController *_c;

    NSTextField   *_statusDot;
    NSTextField   *_statusLabel;
    _NppMcpPillButton *_startStopBtn;
    NSTextField   *_portField;
    NSTextField   *_tokenField;   // token shown in full (2 lines, char-wrapped)
    NSButton      *_allowCreateCheck;   // write scope: create new tabs
    NSButton      *_allowEditCheck;     // write scope: edit buffers
    NSButton      *_allowFilesCheck;    // write scope: file/tab/session operations
    NSButton      *_allowAutomationCheck; // write scope: menu commands / macros / plugin msgs
    NSButton      *_autoStartCheck;
    NSTextField   *_clientLabel;        // presence: last client + live streams

    NSTextView    *_logView;
    _NppMcpQuietScrollView *_logScroll;
    NSDateFormatter *_stamp;

    NSImage       *_texture;   // noise-grain overlay, matches Parakeet
}

- (instancetype)initWithController:(NppMcpController *)controller {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, 340, 460)])) {
        _c = controller;
        _stamp = [[NSDateFormatter alloc] init];
        _stamp.dateFormat = @"HH:mm:ss";
        _texture = [[NSImage alloc] initWithContentsOfFile:
            [[_c pluginDir] stringByAppendingPathComponent:@"noisy-texture.webp"]];
        [self buildUI];
        [self refreshFromController];
    }
    return self;
}

// ── textured background (grey base + noise grain), appearance-aware ──────────
- (void)drawRect:(NSRect)dirtyRect {
    NSGraphicsContext *gc = [NSGraphicsContext currentContext];
    CGContextRef ctx = gc.CGContext;
    BOOL dark = nppMcpDark(self);

    [(dark ? [NSColor colorWithWhite:0.13 alpha:1.0]
           : [NSColor colorWithWhite:0.96 alpha:1.0]) set];
    NSRectFill(self.bounds);

    CGImageRef tex = [_texture CGImageForProposedRect:NULL context:gc hints:nil];
    if (tex) {
        CGContextSaveGState(ctx);
        CGContextSetBlendMode(ctx, dark ? kCGBlendModeScreen : kCGBlendModeMultiply);
        CGContextSetAlpha(ctx, dark ? 0.06 : 0.55);
        CGFloat tw = _texture.size.width  > 0 ? _texture.size.width  : 100;
        CGFloat th = _texture.size.height > 0 ? _texture.size.height : 100;
        for (CGFloat y = 0; y < self.bounds.size.height; y += th)
            for (CGFloat x = 0; x < self.bounds.size.width; x += tw)
                CGContextDrawImage(ctx, CGRectMake(x, y, tw, th), tex);
        CGContextRestoreGState(ctx);
    }
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self->_logScroll.layer.borderColor = [NSColor separatorColor].CGColor;
    }];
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
- (_NppMcpPillButton *)pill:(NSString *)title symbol:(NSString *)sym
                       tint:(NSColor *)tint selector:(SEL)sel {
    _NppMcpPillButton *b = [_NppMcpPillButton buttonWithTitle:@"" target:self action:sel];
    b.bordered = NO;
    b.imagePosition = NSImageLeft;
    b.imageHugsTitle = YES;
    [b setPillTitle:title symbol:sym tint:tint];
    [b.heightAnchor constraintEqualToConstant:kMcpPillH].active = YES;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
    return b;
}
// Rounded-card Tahoe look (subtle hairline, no bezel).
- (void)roundifyPane:(NSScrollView *)sv {
    sv.borderType = NSNoBorder;
    sv.wantsLayer = YES;
    sv.layer.cornerRadius = 10;
    sv.layer.masksToBounds = YES;
    sv.layer.borderWidth = 1.0;
    sv.layer.borderColor = [[NSColor separatorColor] CGColor];
}

- (void)buildUI {
    // ── settings block ──
    _statusDot   = [NSTextField labelWithString:@"●"];
    _statusDot.font = [NSFont systemFontOfSize:13];
    _statusLabel = [NSTextField labelWithString:@"Stopped"];
    _statusLabel.font = [NSFont boldSystemFontOfSize:12];
    _startStopBtn = [self pill:@"Start" symbol:@"play.fill"
                          tint:[NSColor systemGreenColor] selector:@selector(onStartStop:)];

    _portField = [[NSTextField alloc] init];
    _portField.font = [NSFont systemFontOfSize:11];
    _portField.controlSize = NSControlSizeSmall;
    _portField.target = self;
    _portField.action = @selector(onPort:);
    [_portField.widthAnchor constraintEqualToConstant:64].active = YES;

    // Compact token box: ~half the old width, two lines tall, character-wrapped
    // so the whole 48-char token is visible at once (read-only + selectable).
    // Shown in the clear — the panel is opened deliberately and there's a Copy
    // button; masking a value the user explicitly wants to read added nothing.
    _tokenField = [[NSTextField alloc] init];
    _tokenField.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
    _tokenField.editable = NO;
    _tokenField.selectable = YES;
    _tokenField.bezeled = YES;
    _tokenField.bezelStyle = NSTextFieldSquareBezel;
    _tokenField.drawsBackground = YES;
    _tokenField.usesSingleLineMode = NO;
    _tokenField.maximumNumberOfLines = 2;
    _tokenField.lineBreakMode = NSLineBreakByCharWrapping;   // hex has no spaces to word-wrap on
    _tokenField.cell.wraps = YES;
    _tokenField.cell.scrollable = NO;
    _tokenField.preferredMaxLayoutWidth = 230;   // wrap point → drives the 2-line intrinsic height
    [_tokenField.widthAnchor constraintEqualToConstant:230].active = YES;   // ≈50% shorter; fits 48 chars in 2 lines
    [_tokenField setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                 forOrientation:NSLayoutConstraintOrientationVertical];

    // Write scopes — read tools are always on; each write category is a
    // separate, deliberate grant (all default OFF = read-only server). Short
    // labels + full-text tooltips so two fit per column.
    _allowCreateCheck = [self check:@"Allow creating tabs" action:@selector(onScope:)];
    _allowCreateCheck.toolTip = @"Let agents open new tabs (create_document)";
    _allowEditCheck   = [self check:@"Allow editing docs" action:@selector(onScope:)];
    _allowEditCheck.toolTip = @"Let agents edit document text (replace/insert/apply edits, "
                              @"bookmarks, highlights, renaming untitled tabs)";
    _allowFilesCheck  = [self check:@"Allow file operations" action:@selector(onScope:)];
    _allowFilesCheck.toolTip = @"Let agents open / save / close documents and save/load sessions";
    _allowAutomationCheck = [self check:@"Allow automation" action:@selector(onScope:)];
    _allowAutomationCheck.toolTip = @"Let agents run menu commands (text transforms, EOL/encoding "
                                    @"conversion), your saved macros, and whitelisted "
                                    @"plugin-to-plugin messages";
    _autoStartCheck   = [self check:@"Start on launch" action:@selector(onAutoStart:)];
    _autoStartCheck.toolTip = @"Start the MCP server automatically when Nextpad++ launches";

    _clientLabel = [self label:@""];

    // Grid so the five checkboxes never squish when the panel is short.
    NSGridView *scopeGrid = [NSGridView gridViewWithViews:@[
        @[ _allowCreateCheck, _allowEditCheck ],
        @[ _allowFilesCheck,  _allowAutomationCheck ],
        @[ _autoStartCheck,   [NSView new] ],
    ]];
    scopeGrid.columnSpacing = 18;
    scopeGrid.rowSpacing = 5;
    scopeGrid.translatesAutoresizingMaskIntoConstraints = NO;
    [scopeGrid setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                        forOrientation:NSLayoutConstraintOrientationVertical];

    NSStackView *settings = [NSStackView stackViewWithViews:@[
        [self hrow:@[ _statusDot, _statusLabel, [NSView new], _startStopBtn ]],
        _clientLabel,
        [self hrow:@[ [self label:@"Port"], _portField,
                      [self button:@"Apply" action:@selector(onPort:)] ]],
        [self hrow:@[ [self label:@"Token"], _tokenField,
                      [self button:@"Copy" action:@selector(onCopyToken:)],
                      [self button:@"Regenerate" action:@selector(onRegen:)] ]],
        [self label:@"Agent write access (off = read-only):"],
        scopeGrid,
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
    // Keep the settings block at its natural height — never let a short panel
    // squish the rows together; the log card below absorbs the resize instead.
    [settings setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                       forOrientation:NSLayoutConstraintOrientationVertical];
    [settings setHuggingPriority:NSLayoutPriorityRequired
                  forOrientation:NSLayoutConstraintOrientationVertical];

    // ── log block: a floating rounded card over the textured background ──
    _logScroll = [[_NppMcpQuietScrollView alloc] init];
    _logScroll.drawsBackground = YES;
    _logScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self roundifyPane:_logScroll];
    _logView = [[NSTextView alloc] init];
    _logView.editable = NO;
    _logView.richText = NO;
    _logView.drawsBackground = YES;
    _logView.backgroundColor = [NSColor textBackgroundColor];
    _logView.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];
    _logView.textColor = [NSColor secondaryLabelColor];
    _logView.minSize = NSMakeSize(0, 0);
    _logView.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    _logView.verticallyResizable = YES;
    _logView.horizontallyResizable = NO;
    _logView.autoresizingMask = NSViewWidthSizable;
    _logView.textContainer.widthTracksTextView = YES;
    _logView.textContainerInset = NSMakeSize(6, 6);
    _logScroll.documentView = _logView;

    [self addSubview:settings];
    [self addSubview:_logScroll];

    // The log fills to the bottom, but that constraint YIELDS on a short panel
    // (low priority) so the log shrinks — the fixed-height settings block never
    // compresses. The log keeps a small non-negative height.
    NSLayoutConstraint *logBottom =
        [_logScroll.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10];
    logBottom.priority = NSLayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        [settings.topAnchor constraintEqualToAnchor:self.topAnchor],
        [settings.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [settings.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [_logScroll.topAnchor constraintEqualToAnchor:settings.bottomAnchor constant:4],
        [_logScroll.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
        [_logScroll.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
        [_logScroll.heightAnchor constraintGreaterThanOrEqualToConstant:0],
        [_logScroll.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-10],
        logBottom,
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
    else if (s == _allowAutomationCheck) [_c setAllowAutomation:(_allowAutomationCheck.state == NSControlStateValueOn)];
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
    [_startStopBtn setPillTitle:(running ? @"Stop" : @"Start")
                         symbol:(running ? @"stop.fill" : @"play.fill")
                           tint:(running ? [NSColor systemRedColor] : [NSColor systemGreenColor])];
    if (![_portField.stringValue isEqualToString:[NSString stringWithFormat:@"%d", [_c serverPort]]])
        _portField.stringValue = [NSString stringWithFormat:@"%d", [_c serverPort]];
    _tokenField.stringValue = [_c authToken] ?: @"";
    _allowCreateCheck.state = [_c allowCreate] ? NSControlStateValueOn : NSControlStateValueOff;
    _allowEditCheck.state   = [_c allowEdit]   ? NSControlStateValueOn : NSControlStateValueOff;
    _allowFilesCheck.state  = [_c allowFiles]  ? NSControlStateValueOn : NSControlStateValueOff;
    _allowAutomationCheck.state = [_c allowAutomation] ? NSControlStateValueOn : NSControlStateValueOff;
    _autoStartCheck.state   = [_c autoStart]   ? NSControlStateValueOn : NSControlStateValueOff;

    NSString *client = [_c lastClientName];
    int streams = [_c streamCount];
    if (running && client.length)
        _clientLabel.stringValue = [NSString stringWithFormat:@"Client: %@%@", client,
            streams ? [NSString stringWithFormat:@" · %d live stream%s", streams, streams == 1 ? "" : "s"] : @""];
    else if (running)
        _clientLabel.stringValue = @"No client connected yet";
    else
        _clientLabel.stringValue = @"";
}

- (void)appendLog:(NSString *)line {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appendLog:line]; });
        return;
    }
    NSString *entry = [NSString stringWithFormat:@"%@  %@\n", [_stamp stringFromDate:[NSDate date]], line];
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:entry attributes:@{
        NSFontAttributeName: _logView.font,
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
    }];
    [_logView.textStorage appendAttributedString:as];
    [_logView scrollRangeToVisible:NSMakeRange(_logView.string.length, 0)];
}

@end
