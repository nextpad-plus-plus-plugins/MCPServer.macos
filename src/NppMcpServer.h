// NppMcpServer.h — the transport + protocol layer of NppMCP.
//
// A minimal, self-contained MCP (Model Context Protocol) server over a local
// HTTP/1.1 listener. Phase 1 supports the "Streamable HTTP" request/response
// shape used by coding-agent clients (Claude Code, Cursor, Windsurf, VS Code):
//   POST /mcp   — a single JSON-RPC 2.0 message; the server replies with one
//                 application/json response (no SSE stream needed for the
//                 request/response tools we expose).
//   GET  /mcp   — 405 (we don't offer server-initiated streams in Phase 1).
//   DELETE /mcp — 200 (session teardown, best-effort).
//
// Security: binds 127.0.0.1 only, requires "Authorization: Bearer <token>" on
// every request, and rejects browser Origin headers (DNS-rebinding guard).
//
// Threading: the accept loop runs on a background queue and handles one
// connection at a time (agents call serially). Editor work is NOT done here —
// tools/call is forwarded to the host object, whose implementation marshals to
// the main thread.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The host (controller) supplies auth/config, the tool catalog, the tool
// dispatcher, and a log sink. All methods may be called from the server's
// background queue; implementations are responsible for their own thread
// safety (the tool dispatcher marshals editor access to the main thread).
@protocol NppMcpToolHost <NSObject>
- (NSString *)mcpAuthToken;                 // required Bearer token (non-empty)
- (BOOL)mcpReadOnly;                        // whether write/automation tools are blocked
- (NSArray<NSDictionary *> *)mcpToolDefinitions;  // JSON-schema tool list for tools/list
// Execute a tool. Returns the result text (usually a JSON document). On failure
// returns an error message and sets *isError = YES. Never returns nil.
- (NSString *)mcpCallTool:(NSString *)name
                arguments:(nullable NSDictionary *)arguments
                  isError:(BOOL *)isError;
- (void)mcpLog:(NSString *)line;           // append one line to the panel log
@end

@interface NppMcpServer : NSObject

@property (nonatomic, weak) id<NppMcpToolHost> host;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) int port;

// Start listening on 127.0.0.1:port. Returns NO (and logs) if bind/listen fails
// (e.g. port in use). Idempotent: starting an already-running server is a no-op
// that returns YES.
- (BOOL)startOnPort:(int)port;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
