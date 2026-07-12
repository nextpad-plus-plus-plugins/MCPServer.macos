// NppMcpController.h — the brains of NppMCP.
//
// A singleton that owns the MCP server, the dockable panel, and the config, and
// implements the Phase-1 read-only tools against the live editor (all editor
// access marshaled to the main thread). Also handles menu commands and host
// notifications (NPPN_READY / NPPN_SHUTDOWN).

#import <Foundation/Foundation.h>
#import "NppMcpServer.h"
#include "NppPluginInterfaceMac.h"

NS_ASSUME_NONNULL_BEGIN

@interface NppMcpController : NSObject <NppMcpToolHost>

+ (instancetype)shared;

// Called from setInfo(): store host handles + the FuncItem menu slots.
- (void)setInfo:(NppData)data
      funcItems:(FuncItem *)items
          count:(int)count
   showPanelSlot:(int)showPanelSlot
    startStopSlot:(int)startStopSlot;

- (void)beNotified:(SCNotification *)n;
- (intptr_t)messageProc:(uint32_t)msg wParam:(uintptr_t)wParam lParam:(intptr_t)lParam;

// ── menu command entry points ──
- (void)cmdToggleShowPanel;
- (void)cmdToggleServer;
- (void)cmdCopyClaudeCodeSetup;
- (void)cmdAbout;

// ── panel → controller actions ──
- (void)panelDidClose;                    // panel closed via its X — clear check
- (void)setServerEnabled:(BOOL)enabled;   // start/stop + persist
- (BOOL)serverRunning;
- (int)serverPort;
- (void)setServerPort:(int)port;          // persist; restarts if running
- (NSString *)authToken;
- (void)regenerateToken;                   // new token, persist, restart if running
- (BOOL)isReadOnly;
- (void)setReadOnly:(BOOL)ro;              // persist
- (BOOL)autoStart;
- (void)setAutoStart:(BOOL)a;              // persist
- (NSString *)setupSnippetForClient:(NSString *)client;  // "claude" | "cursor" | "desktop"

@end

NS_ASSUME_NONNULL_END
