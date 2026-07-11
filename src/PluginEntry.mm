// PluginEntry.mm — the 5 C entry points the host loads via dlsym.
//
// Menu layout:
//
//   ✓ Show MCP Server Panel      (checkable — tracks panel visibility)
//   ─────────
//   ✓ Start / Stop Server        (checkable — tracks server running)
//     Copy Claude Code Setup
//   ─────────
//     About MCP Server…
//
// All real work lives in NppMcpController.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Foundation/Foundation.h>

#import "NppMcpController.h"

// Global NppData so the SendMessage(...) compat macro in NppPluginInterfaceMac.h
// resolves for every translation unit that declares `extern NppData nppData;`.
NppData nppData = {};

// ── Menu slots ──────────────────────────────────────────────────────────────
enum {
    MNU_SHOW_PANEL = 0,   // checkable
    MNU_SEP1,
    MNU_TOGGLE_SERVER,    // checkable
    MNU_COPY_CLAUDE,
    MNU_SEP2,
    MNU_ABOUT,
    MNU_TOTAL
};

static FuncItem _items[MNU_TOTAL];

// ── Command thunks ──────────────────────────────────────────────────────────
static void cbShowPanel(void)    { [[NppMcpController shared] cmdToggleShowPanel]; }
static void cbToggleServer(void) { [[NppMcpController shared] cmdToggleServer]; }
static void cbCopyClaude(void)   { [[NppMcpController shared] cmdCopyClaudeCodeSetup]; }
static void cbAbout(void)        { [[NppMcpController shared] cmdAbout]; }

static void setName(FuncItem *fi, NSString *s) {
    memset(fi->_itemName, 0, NPP_MENU_ITEM_SIZE);
    if (s) strlcpy(fi->_itemName, s.UTF8String ?: "", NPP_MENU_ITEM_SIZE);
}

static void buildFuncItems(void) {
    memset(_items, 0, sizeof _items);

    setName(&_items[MNU_SHOW_PANEL], @"Show MCP Server Panel");
    _items[MNU_SHOW_PANEL]._pFunc = cbShowPanel;
    _items[MNU_SHOW_PANEL]._init2Check = false;   // updated on NPPN_READY

    // MNU_SEP1: separator (NULL func + empty name)

    setName(&_items[MNU_TOGGLE_SERVER], @"Start / Stop Server");
    _items[MNU_TOGGLE_SERVER]._pFunc = cbToggleServer;
    _items[MNU_TOGGLE_SERVER]._init2Check = false;

    setName(&_items[MNU_COPY_CLAUDE], @"Copy Claude Code Setup");
    _items[MNU_COPY_CLAUDE]._pFunc = cbCopyClaude;

    // MNU_SEP2: separator

    setName(&_items[MNU_ABOUT], @"About MCP Server…");
    _items[MNU_ABOUT]._pFunc = cbAbout;
}

// ── C exports ────────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    buildFuncItems();
    [[NppMcpController shared] setInfo:data funcItems:_items count:MNU_TOTAL
                        showPanelSlot:MNU_SHOW_PANEL startStopSlot:MNU_TOGGLE_SERVER];
}

extern "C" NPP_EXPORT const char *getName(void) {
    return "MCP Server";
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    if (nbF) *nbF = MNU_TOTAL;
    return _items;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    [[NppMcpController shared] beNotified:n];
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t msg, uintptr_t wParam, intptr_t lParam) {
    return [[NppMcpController shared] messageProc:msg wParam:wParam lParam:lParam];
}
