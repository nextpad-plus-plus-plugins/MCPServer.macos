// NppMcpController.h — the brains of NppMCP.
//
// A singleton that owns the MCP server, the dockable panel, and the config, and
// implements the tool surface against the live editor (all editor access
// marshaled to the main thread). Also handles menu commands and host
// notifications (NPPN_READY / NPPN_SHUTDOWN).
//
// Phase 2 (host ≥ 1.1.0): read tools are always available; write tools are
// split into three separately-granted scopes, all OFF by default:
//   • create — create_document (new tabs only; can't touch existing ones)
//   • edit   — replace_selection / insert_at_caret / apply_text_edits /
//              set_selection / set_language (current or addressed buffer)
//   • files  — open/activate/save/close/reload documents
// Ungranted tools are hidden from tools/list AND refused in tools/call.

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
- (BOOL)isReadOnly;                        // derived: no write scope granted
- (BOOL)allowCreate;                       // create_document (new tabs)
- (void)setAllowCreate:(BOOL)v;            // persist
- (BOOL)allowEdit;                         // buffer-editing tools
- (void)setAllowEdit:(BOOL)v;              // persist
- (BOOL)allowFiles;                        // open/save/close/activate/reload + sessions
- (void)setAllowFiles:(BOOL)v;             // persist
- (BOOL)allowAutomation;                   // run_menu_command / run_macro / plugin_message
- (void)setAllowAutomation:(BOOL)v;        // persist
- (nullable NSString *)lastClientName;     // last MCP client that initialized
- (int)streamCount;                        // live SSE streams (presence line)
- (BOOL)autoStart;
- (void)setAutoStart:(BOOL)a;              // persist
- (NSString *)setupSnippetForClient:(NSString *)client;  // "claude" | "cursor" | "desktop"
- (NSString *)pluginDir;   // installed plugins/NppMCP dir (for bundled resources)

@end

NS_ASSUME_NONNULL_END
