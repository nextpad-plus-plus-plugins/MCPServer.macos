// NppMcpApi.h — inter-plugin API for the Nextpad++ MCP Server plugin ("NppMCP").
//
// Another plugin (e.g. Parakeet) asks NppMCP for its live connection details so
// it can register an AI client and nudge it, without the user touching a
// terminal. Transport is the host's NPPM_MSGTOPLUGIN:
//
//   NppMcpStatus st = {0};
//   st.abiVersion = NPPMCP_ABI_VERSION;
//   struct CommunicationInfo ci = {
//       .internalMsg = kNppMcpQueryStatus,
//       .srcModuleName = "Parakeet",
//       .info = &st };
//   intptr_t ok = SendMessage(nppHandle, NPPM_MSGTOPLUGIN,
//                             (uintptr_t)NPPMCP_MODULE_NAME, (intptr_t)&ci);
//   // ok == 1  → NppMCP is installed + loaded and filled `st`
//   // ok == 0  → NppMCP absent (or too old to answer) — st is untouched
//
// This header is the single source of truth; consumers vendor a byte-identical
// copy. Keep the struct APPEND-ONLY across ABI bumps so old readers stay valid.

#ifndef NPP_MCP_API_H
#define NPP_MCP_API_H

// The host routes NPPM_MSGTOPLUGIN by the plugin's FOLDER name, which is the
// installed dir "plugins/NppMCP" — not the display name ("MCP Server").
#define NPPMCP_MODULE_NAME "NppMCP"
#define NPPMCP_ABI_VERSION 1

enum NppMcpQuery {
    kNppMcpQueryStatus = 1,   // info -> NppMcpStatus*  (NppMCP fills it)
    kNppMcpStartServer = 2,   // info -> NULL (optional): start the server + show
                              // the panel; returns 1 if the server is running
                              // after the call. Does NOT grant any write scope
                              // (that stays the user's deliberate act).
};

typedef struct NppMcpStatus {
    int  abiVersion;       // NppMCP sets this to its NPPMCP_ABI_VERSION on reply
    int  running;          // 1 = HTTP server is listening
    int  port;             // listening (or configured) port
    int  createGranted;    // 1 = "create new tabs" write scope granted
    int  editGranted;      // 1 = "edit documents" write scope granted
    int  filesGranted;     // 1 = "file operations" write scope granted
    char endpoint[256];    // e.g. "http://127.0.0.1:52700/mcp"
    char token[128];       // bearer token, raw (no "Bearer " prefix)
} NppMcpStatus;

#endif // NPP_MCP_API_H
