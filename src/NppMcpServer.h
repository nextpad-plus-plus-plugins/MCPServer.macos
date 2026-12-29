// NppMcpServer.h — the transport + protocol layer of NppMCP.
//
// A minimal, self-contained MCP (Model Context Protocol) server over a local
// HTTP/1.1 listener, speaking Streamable HTTP:
//   POST   /mcp — one JSON-RPC 2.0 message → one application/json response.
//   GET    /mcp — with Accept: text/event-stream, opens the server→client SSE
//                 stream that carries notifications (resources/updated,
//                 tools/list_changed, …). Without it: 405.
//   DELETE /mcp — ends the session named by Mcp-Session-Id (best-effort 200).
//
// Sessions: initialize issues an Mcp-Session-Id response header; later requests
// that echo it attach to that session (resource subscriptions are tracked per
// session). Requests without a session id are served leniently — a sessionless
// SSE stream receives every notification.
//
// Protocol versions: 2024-11-05 / 2025-03-26 / 2025-06-18 are accepted; an
// unknown client version is answered with 2025-06-18 (spec: server replies with
// its preferred version).
//
// Security: binds 127.0.0.1 only, requires "Authorization: Bearer <token>" on
// EVERY request (streams included), and rejects non-local browser Origin
// headers (DNS-rebinding guard).
//
// Threading: the accept loop runs on a serial queue and hands each connection
// to a concurrent queue (an open SSE stream would otherwise wedge the loop).
// Notification writes are serialized on their own queue and never run on the
// caller's thread. Editor work is NOT done here — tools/resources/prompts are
// forwarded to the host object, which marshals to the main thread itself.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The host (controller) supplies auth/config, the tool/resource/prompt
// catalogs, the dispatchers, and a log sink. All methods may be called from
// server background queues; implementations are responsible for their own
// thread safety.
@protocol NppMcpToolHost <NSObject>
- (NSString *)mcpAuthToken;                 // required Bearer token (non-empty)
- (BOOL)mcpReadOnly;                        // whether write/automation tools are blocked
- (NSString *)mcpServerVersion;             // plugin version for serverInfo
- (NSString *)mcpInstructions;              // initialize.instructions text
- (void)mcpClientConnected:(NSString *)clientName;   // an initialize handshake happened
- (NSArray<NSDictionary *> *)mcpToolDefinitions;     // JSON-schema tool list for tools/list
// Execute a tool. Returns the result text (usually a JSON document). On failure
// returns an error message and sets *isError = YES. Never returns nil.
- (NSString *)mcpCallTool:(NSString *)name
                arguments:(nullable NSDictionary *)arguments
                  isError:(BOOL *)isError;
- (NSArray<NSDictionary *> *)mcpResourceDefinitions;  // resources/list entries
// Read one resource. Returns the text payload and sets *mime (e.g.
// "application/json"), or nil for an unknown URI.
- (nullable NSString *)mcpReadResource:(NSString *)uri mimeType:(NSString *_Nonnull *_Nonnull)mime;
- (NSArray<NSDictionary *> *)mcpPromptDefinitions;    // prompts/list entries
// Build one prompt (prompts/get result: {description, messages:[…]}), or nil
// for an unknown name.
- (nullable NSDictionary *)mcpGetPrompt:(NSString *)name arguments:(nullable NSDictionary *)args;
- (void)mcpLog:(NSString *)line;           // append one line to the panel log
@end

@interface NppMcpServer : NSObject

@property (nonatomic, weak) id<NppMcpToolHost> host;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) int port;
// Live SSE stream count (for the panel's presence line).
@property (nonatomic, readonly) int streamCount;

// Start listening on 127.0.0.1:port. Returns NO (and logs) if bind/listen fails
// (e.g. port in use). Idempotent: starting an already-running server is a no-op
// that returns YES.
- (BOOL)startOnPort:(int)port;
- (void)stop;

// ── server-initiated notifications (safe from any thread; async) ────────────
// notifications/resources/updated {uri} to streams subscribed to that uri
// (sessionless streams always receive it).
- (void)notifyResourceUpdated:(NSString *)uri;
// notifications/tools/list_changed to every stream (scope toggles).
- (void)notifyToolListChanged;
// Arbitrary notification to every stream.
- (void)broadcastNotification:(NSString *)method params:(nullable NSDictionary *)params;

@end

NS_ASSUME_NONNULL_END
