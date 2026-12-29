// NppMcpServer.mm — see NppMcpServer.h.

#import "NppMcpServer.h"

#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#include <atomic>

static const NSUInteger kMaxRequestBytes = 16 * 1024 * 1024;   // 16 MB hard cap
static const int        kMaxConnections  = 32;

// Protocol versions we actually implement. The last entry is our preferred
// (newest) version, used when a client asks for something we don't know.
static NSArray<NSString *> *supportedProtocolVersions(void) {
    return @[ @"2024-11-05", @"2025-03-26", @"2025-06-18" ];
}

// ── socket write helper ──────────────────────────────────────────────────────
static BOOL sendAll(int fd, const void *data, size_t len) {
    const char *p = (const char *)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        sent += (size_t)n;
    }
    return YES;
}

// One live SSE stream (GET /mcp). Writes are serialized on the server's notify
// queue; the connection's own thread only reads (to detect the client closing).
@interface _NppMcpStream : NSObject
@property (nonatomic) int fd;
@property (nonatomic, copy, nullable) NSString *sessionId;
@end
@implementation _NppMcpStream
@end

@implementation NppMcpServer {
    int                  _listenFd;
    int                  _port;
    volatile BOOL        _running;
    dispatch_queue_t     _acceptQueue;    // serial: the accept() loop
    dispatch_queue_t     _connQueue;      // concurrent: one task per connection
    dispatch_queue_t     _notifyQueue;    // serial: all SSE writes
    std::atomic<int>     _openConnections;

    NSLock              *_stateLock;      // guards _sessions + _streams
    // session id → set of subscribed resource URIs
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *_sessions;
    NSMutableArray<_NppMcpStream *> *_streams;
}

- (instancetype)init {
    if ((self = [super init])) {
        _listenFd = -1;
        _port = 0;
        _running = NO;
        _acceptQueue = dispatch_queue_create("org.nextpad.mcp.accept", DISPATCH_QUEUE_SERIAL);
        _connQueue   = dispatch_queue_create("org.nextpad.mcp.conn", DISPATCH_QUEUE_CONCURRENT);
        _notifyQueue = dispatch_queue_create("org.nextpad.mcp.notify", DISPATCH_QUEUE_SERIAL);
        _stateLock = [[NSLock alloc] init];
        _sessions = [NSMutableDictionary dictionary];
        _streams  = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc { [self stop]; }

- (BOOL)running { return _running; }
- (int)port { return _port; }
- (int)streamCount {
    [_stateLock lock];
    int n = (int)_streams.count;
    [_stateLock unlock];
    return n;
}

// ── lifecycle ────────────────────────────────────────────────────────────────
- (BOOL)startOnPort:(int)port {
    if (_running) return YES;
    if (port <= 0 || port > 65535) port = 52700;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { [self.host mcpLog:[NSString stringWithFormat:@"⚠︎ socket() failed: %s", strerror(errno)]]; return NO; }

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_port   = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);   // 127.0.0.1 ONLY

    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        [self.host mcpLog:[NSString stringWithFormat:@"⚠︎ port %d unavailable (%s) — pick another port", port, strerror(errno)]];
        close(fd);
        return NO;
    }
    if (listen(fd, 16) != 0) {
        [self.host mcpLog:[NSString stringWithFormat:@"⚠︎ listen() failed: %s", strerror(errno)]];
        close(fd);
        return NO;
    }

    _listenFd = fd;
    _port = port;
    _running = YES;
    [self.host mcpLog:[NSString stringWithFormat:@"● Server listening on http://127.0.0.1:%d/mcp", port]];

    dispatch_async(_acceptQueue, ^{ [self acceptLoop]; });
    return YES;
}

- (void)stop {
    if (!_running && _listenFd < 0) return;
    _running = NO;
    int fd = _listenFd;
    _listenFd = -1;
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);   // unblock accept()
        close(fd);
    }
    // Close every live stream (their read loops unblock and unregister).
    [_stateLock lock];
    NSArray *streams = [_streams copy];
    [_streams removeAllObjects];
    [_sessions removeAllObjects];
    [_stateLock unlock];
    for (_NppMcpStream *s in streams) {
        shutdown(s.fd, SHUT_RDWR);
        close(s.fd);
    }
    [self.host mcpLog:@"○ Server stopped"];
}

- (void)acceptLoop {
    while (_running) {
        int cfd = accept(_listenFd, NULL, NULL);
        if (cfd < 0) {
            if (!_running) break;            // stopped: listenFd closed under us
            if (errno == EINTR) continue;
            break;
        }
        // Don't let a client disconnect mid-write raise SIGPIPE (would crash host).
        int one = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        // Read timeout so a stalled client can't hold a connection slot forever
        // (cleared again for accepted SSE streams, which legitimately idle).
        struct timeval tv = { .tv_sec = 15, .tv_usec = 0 };
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        // A write timeout so one dead client can't wedge the notify queue.
        struct timeval wtv = { .tv_sec = 5, .tv_usec = 0 };
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &wtv, sizeof wtv);

        if (++_openConnections > kMaxConnections) {
            const char *busy = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            sendAll(cfd, busy, strlen(busy));
            close(cfd);
            --_openConnections;
            continue;
        }
        dispatch_async(_connQueue, ^{
            @autoreleasepool {
                BOOL keptOpen = [self handleConnection:cfd];
                if (!keptOpen) close(cfd);
            }
            --self->_openConnections;
        });
    }
}

// ── HTTP response helpers ────────────────────────────────────────────────────
- (void)writeResponseTo:(int)fd status:(int)status reason:(const char *)reason
                   json:(nullable NSData *)body
           extraHeaders:(nullable NSDictionary<NSString *, NSString *> *)extra {
    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %s\r\n", status, reason];
    [head appendString:@"Content-Type: application/json\r\n"];
    [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)(body ? body.length : 0)];
    if (status == 401)
        [head appendString:@"WWW-Authenticate: Bearer\r\n"];
    for (NSString *k in extra)
        [head appendFormat:@"%@: %@\r\n", k, extra[k]];
    [head appendString:@"Connection: close\r\n\r\n"];
    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    if (!sendAll(fd, headData.bytes, headData.length)) return;
    if (body.length) sendAll(fd, body.bytes, body.length);
}

- (void)writeResponseTo:(int)fd status:(int)status reason:(const char *)reason
                   json:(nullable NSData *)body {
    [self writeResponseTo:fd status:status reason:reason json:body extraHeaders:nil];
}

// Send a JSON-RPC error object wrapped in an HTTP 200 (transport ok, RPC error).
- (void)writeRpcError:(int)fd id:(nullable id)rpcId code:(int)code message:(NSString *)message {
    NSDictionary *resp = @{ @"jsonrpc": @"2.0", @"id": rpcId ?: [NSNull null],
                            @"error": @{ @"code": @(code), @"message": message } };
    NSData *body = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    [self writeResponseTo:fd status:200 reason:"OK" json:body];
}

- (void)writeRpcResult:(int)fd id:(id)rpcId result:(NSDictionary *)result
          extraHeaders:(nullable NSDictionary<NSString *, NSString *> *)extra {
    NSDictionary *resp = @{ @"jsonrpc": @"2.0", @"id": rpcId, @"result": result };
    NSData *body = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    [self writeResponseTo:fd status:200 reason:"OK" json:body extraHeaders:extra];
}

- (void)writeRpcResult:(int)fd id:(id)rpcId result:(NSDictionary *)result {
    [self writeRpcResult:fd id:rpcId result:result extraHeaders:nil];
}

// ── one HTTP connection. Returns YES when the fd was adopted (SSE stream). ───
- (BOOL)handleConnection:(int)fd {
    // 1. Read headers (until CRLFCRLF), then the Content-Length body.
    NSMutableData *buf = [NSMutableData data];
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange sepRange = { NSNotFound, 0 };
    char tmp[8192];
    while (1) {
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n <= 0) return NO;                               // client closed / timeout
        [buf appendBytes:tmp length:(NSUInteger)n];
        sepRange = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
        if (sepRange.location != NSNotFound) break;
        if (buf.length > 64 * 1024) { [self writeResponseTo:fd status:431 reason:"Request Header Fields Too Large" json:nil]; return NO; }
    }

    NSUInteger headerEnd = sepRange.location;
    NSString *headerStr = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, headerEnd)]
                                                encoding:NSUTF8StringEncoding] ?: @"";
    NSArray<NSString *> *lines = [headerStr componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) { [self writeResponseTo:fd status:400 reason:"Bad Request" json:nil]; return NO; }

    // Request line: METHOD PATH HTTP/1.1
    NSArray<NSString *> *rl = [lines[0] componentsSeparatedByString:@" "];
    NSString *method = rl.count > 0 ? rl[0] : @"";
    NSString *path   = rl.count > 1 ? rl[1] : @"";

    // Parse headers (case-insensitive keys).
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange c = [line rangeOfString:@":"];
        if (c.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:c.location] lowercaseString];
        NSString *v = [[line substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceCharacterSet]];
        headers[k] = v;
    }

    // 2. DNS-rebinding guard: reject browser Origins that aren't localhost.
    NSString *origin = headers[@"origin"];
    if (origin.length && ![self originIsLocal:origin]) {
        [self writeResponseTo:fd status:403 reason:"Forbidden" json:nil];
        [self.host mcpLog:[NSString stringWithFormat:@"✗ 403 rejected cross-origin request (Origin: %@)", origin]];
        return NO;
    }

    // 3. Only /mcp is served.
    NSString *cleanPath = [[path componentsSeparatedByString:@"?"] firstObject] ?: path;
    if (![cleanPath isEqualToString:@"/mcp"] && ![cleanPath isEqualToString:@"/mcp/"]) {
        [self writeResponseTo:fd status:404 reason:"Not Found" json:nil];
        return NO;
    }

    // 4. Auth — required on every request, streams included.
    NSString *token = [self.host mcpAuthToken] ?: @"";
    NSString *auth  = headers[@"authorization"] ?: @"";
    NSString *expected = [@"Bearer " stringByAppendingString:token];
    if (token.length == 0 || ![self constantTimeEqual:auth to:expected]) {
        [self writeResponseTo:fd status:401 reason:"Unauthorized" json:nil];
        [self.host mcpLog:@"✗ 401 unauthorized (bad or missing Bearer token)"];
        return NO;
    }

    NSString *sessionId = headers[@"mcp-session-id"];

    // 5. Method routing.
    if ([method isEqualToString:@"GET"]) {
        NSString *accept = headers[@"accept"] ?: @"";
        if ([accept rangeOfString:@"text/event-stream"].location == NSNotFound) {
            [self writeResponseTo:fd status:405 reason:"Method Not Allowed" json:nil];
            return NO;
        }
        return [self openStreamOn:fd sessionId:sessionId];
    }
    if ([method isEqualToString:@"DELETE"]) {
        if (sessionId.length) [self endSession:sessionId];
        [self writeResponseTo:fd status:200 reason:"OK" json:nil];
        return NO;
    }
    if (![method isEqualToString:@"POST"]) {
        [self writeResponseTo:fd status:405 reason:"Method Not Allowed" json:nil];
        return NO;
    }

    // 6. Read the Content-Length body (some bytes may already be buffered).
    NSUInteger contentLen = (NSUInteger)[headers[@"content-length"] integerValue];
    if (contentLen > kMaxRequestBytes) { [self writeResponseTo:fd status:413 reason:"Payload Too Large" json:nil]; return NO; }
    NSUInteger bodyStart = headerEnd + sep.length;
    NSMutableData *body = [[buf subdataWithRange:NSMakeRange(bodyStart, buf.length - bodyStart)] mutableCopy];
    while (body.length < contentLen) {
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n <= 0) return NO;
        [body appendBytes:tmp length:(NSUInteger)n];
    }
    if (body.length > contentLen) [body setLength:contentLen];

    [self dispatchJsonRpc:body toConnection:fd sessionId:sessionId];
    return NO;
}

// ── SSE stream ───────────────────────────────────────────────────────────────
- (BOOL)openStreamOn:(int)fd sessionId:(nullable NSString *)sessionId {
    const char *head =
        "HTTP/1.1 200 OK\r\n"
        "Content-Type: text/event-stream\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: keep-alive\r\n\r\n";
    if (!sendAll(fd, head, strlen(head))) return NO;
    // A comment line proves the stream is live to eager clients.
    const char *hello = ": nextpad-mcp stream open\n\n";
    sendAll(fd, hello, strlen(hello));

    // Streams idle legitimately — drop the accept-time read timeout.
    struct timeval tv = { .tv_sec = 0, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

    _NppMcpStream *stream = [[_NppMcpStream alloc] init];
    stream.fd = fd;
    stream.sessionId = sessionId;
    [_stateLock lock];
    [_streams addObject:stream];
    NSUInteger n = _streams.count;
    [_stateLock unlock];
    [self.host mcpLog:[NSString stringWithFormat:@"⇆ SSE stream opened (%lu live)", (unsigned long)n]];

    // Block HERE reading until the client closes; anything it sends on the GET
    // stream is ignored (per spec clients don't send on it). The connection
    // slot stays occupied — that's what the concurrent queue is for.
    char sink[4096];
    while (_running) {
        ssize_t r = recv(fd, sink, sizeof sink, 0);
        if (r > 0) continue;
        if (r < 0 && errno == EINTR) continue;
        break;
    }
    [self removeStream:stream];
    close(fd);
    return YES;   // fd already closed here; tell the caller not to double-close
}

- (void)removeStream:(_NppMcpStream *)stream {
    [_stateLock lock];
    BOOL was = [_streams containsObject:stream];
    [_streams removeObject:stream];
    NSUInteger n = _streams.count;
    [_stateLock unlock];
    if (was)
        [self.host mcpLog:[NSString stringWithFormat:@"⇆ SSE stream closed (%lu live)", (unsigned long)n]];
}

- (void)endSession:(NSString *)sessionId {
    [_stateLock lock];
    [_sessions removeObjectForKey:sessionId];
    NSArray *streams = [_streams copy];
    [_stateLock unlock];
    for (_NppMcpStream *s in streams) {
        if ([s.sessionId isEqualToString:sessionId]) {
            shutdown(s.fd, SHUT_RDWR);   // its read loop unregisters + closes
        }
    }
}

// ── notifications ────────────────────────────────────────────────────────────
- (void)broadcastNotification:(NSString *)method params:(nullable NSDictionary *)params {
    [self sendNotification:method params:params onlyToSubscribersOf:nil];
}

- (void)notifyToolListChanged {
    [self sendNotification:@"notifications/tools/list_changed" params:nil onlyToSubscribersOf:nil];
}

- (void)notifyResourceUpdated:(NSString *)uri {
    if (!uri.length) return;
    [self sendNotification:@"notifications/resources/updated"
                    params:@{ @"uri": uri }
       onlyToSubscribersOf:uri];
}

- (void)sendNotification:(NSString *)method params:(nullable NSDictionary *)params
     onlyToSubscribersOf:(nullable NSString *)uri {
    if (!_running) return;
    dispatch_async(_notifyQueue, ^{
        [self->_stateLock lock];
        NSArray<_NppMcpStream *> *streams = [self->_streams copy];
        NSDictionary *sessions = [self->_sessions copy];
        [self->_stateLock unlock];
        if (!streams.count) return;

        NSMutableDictionary *msg = [@{ @"jsonrpc": @"2.0", @"method": method } mutableCopy];
        if (params) msg[@"params"] = params;
        NSData *json = [NSJSONSerialization dataWithJSONObject:msg options:0 error:nil];
        if (!json) return;
        NSMutableData *frame = [NSMutableData data];
        [frame appendBytes:"data: " length:6];
        [frame appendData:json];
        [frame appendBytes:"\n\n" length:2];

        for (_NppMcpStream *s in streams) {
            if (uri && s.sessionId) {
                NSSet *subs = sessions[s.sessionId];
                if (subs && ![subs containsObject:uri]) continue;
                // A session that never subscribed to anything receives nothing
                // for subscription-scoped notifications once it exists with an
                // empty set — but sessionless streams receive everything.
                if (!subs) continue;
            }
            if (!sendAll(s.fd, frame.bytes, frame.length)) {
                shutdown(s.fd, SHUT_RDWR);   // its read loop unregisters + closes
            }
        }
    });
}

// ── JSON-RPC dispatch ────────────────────────────────────────────────────────
- (void)dispatchJsonRpc:(NSData *)body toConnection:(int)fd sessionId:(nullable NSString *)sessionId {
    id msg = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    if (![msg isKindOfClass:[NSDictionary class]]) {
        [self writeRpcError:fd id:nil code:-32700 message:@"Parse error"];
        return;
    }
    NSDictionary *req = (NSDictionary *)msg;
    id rpcId = req[@"id"];                          // absent → notification
    NSString *rpcMethod = [req[@"method"] isKindOfClass:[NSString class]] ? req[@"method"] : nil;
    NSDictionary *params = [req[@"params"] isKindOfClass:[NSDictionary class]] ? req[@"params"] : @{};

    // Notifications (no id): acknowledge with 202, no JSON-RPC body.
    if (rpcId == nil) {
        [self writeResponseTo:fd status:202 reason:"Accepted" json:nil];
        return;
    }

    if ([rpcMethod isEqualToString:@"initialize"]) {
        NSString *clientPv = [params[@"protocolVersion"] isKindOfClass:[NSString class]]
                             ? params[@"protocolVersion"] : @"";
        NSArray *supported = supportedProtocolVersions();
        NSString *pv = [supported containsObject:clientPv] ? clientPv : supported.lastObject;

        // A fresh session per initialize.
        NSString *newSession = [[[NSUUID UUID] UUIDString]
                                stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
        [_stateLock lock];
        _sessions[newSession] = [NSMutableSet set];
        [_stateLock unlock];

        NSDictionary *result = @{
            @"protocolVersion": pv,
            @"capabilities": @{
                @"tools":     @{ @"listChanged": @YES },
                @"resources": @{ @"subscribe": @YES, @"listChanged": @YES },
                @"prompts":   @{ @"listChanged": @NO },
            },
            @"serverInfo": @{ @"name": @"nextpad-mcp",
                              @"version": [self.host mcpServerVersion] ?: @"0" },
            @"instructions": [self.host mcpInstructions] ?: @""
        };
        [self writeRpcResult:fd id:rpcId result:result
                extraHeaders:@{ @"Mcp-Session-Id": newSession }];
        NSString *ci = [params[@"clientInfo"] isKindOfClass:[NSDictionary class]]
                       ? (params[@"clientInfo"][@"name"] ?: @"client") : @"client";
        [self.host mcpLog:[NSString stringWithFormat:@"→ initialize (client: %@, protocol %@)", ci, pv]];
        [self.host mcpClientConnected:ci];
        return;
    }

    if ([rpcMethod isEqualToString:@"ping"]) {
        [self writeRpcResult:fd id:rpcId result:@{}];
        return;
    }

    if ([rpcMethod isEqualToString:@"tools/list"]) {
        NSArray *tools = [self.host mcpToolDefinitions] ?: @[];
        [self writeRpcResult:fd id:rpcId result:@{ @"tools": tools }];
        return;
    }

    if ([rpcMethod isEqualToString:@"tools/call"]) {
        NSString *name = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
        NSDictionary *args = [params[@"arguments"] isKindOfClass:[NSDictionary class]] ? params[@"arguments"] : @{};
        if (!name.length) { [self writeRpcError:fd id:rpcId code:-32602 message:@"Missing tool name"]; return; }
        BOOL isErr = NO;
        NSString *text = [self.host mcpCallTool:name arguments:args isError:&isErr] ?: @"";
        NSDictionary *result = @{
            @"content": @[ @{ @"type": @"text", @"text": text } ],
            @"isError": @(isErr)
        };
        [self writeRpcResult:fd id:rpcId result:result];
        // Compact argument summary — visibility is a security feature.
        NSString *argSummary = @"";
        if (args.count) {
            NSData *aj = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil];
            NSString *as = aj ? [[NSString alloc] initWithData:aj encoding:NSUTF8StringEncoding] : @"";
            if (as.length > 120) as = [[as substringToIndex:119] stringByAppendingString:@"…"];
            argSummary = [@" " stringByAppendingString:as ?: @""];
        }
        [self.host mcpLog:[NSString stringWithFormat:@"%@ tools/call %@%@", isErr ? @"✗" : @"✓", name, argSummary]];
        return;
    }

    if ([rpcMethod isEqualToString:@"resources/list"]) {
        NSArray *res = [self.host mcpResourceDefinitions] ?: @[];
        [self writeRpcResult:fd id:rpcId result:@{ @"resources": res }];
        return;
    }

    if ([rpcMethod isEqualToString:@"resources/read"]) {
        NSString *uri = [params[@"uri"] isKindOfClass:[NSString class]] ? params[@"uri"] : nil;
        if (!uri.length) { [self writeRpcError:fd id:rpcId code:-32602 message:@"Missing uri"]; return; }
        NSString *mime = @"application/json";
        NSString *text = [self.host mcpReadResource:uri mimeType:&mime];
        if (!text) { [self writeRpcError:fd id:rpcId code:-32002 message:[NSString stringWithFormat:@"Unknown resource: %@", uri]]; return; }
        [self writeRpcResult:fd id:rpcId result:@{
            @"contents": @[ @{ @"uri": uri, @"mimeType": mime, @"text": text } ] }];
        return;
    }

    if ([rpcMethod isEqualToString:@"resources/subscribe"] ||
        [rpcMethod isEqualToString:@"resources/unsubscribe"]) {
        NSString *uri = [params[@"uri"] isKindOfClass:[NSString class]] ? params[@"uri"] : nil;
        if (!uri.length) { [self writeRpcError:fd id:rpcId code:-32602 message:@"Missing uri"]; return; }
        BOOL subscribe = [rpcMethod isEqualToString:@"resources/subscribe"];
        if (sessionId.length) {
            [_stateLock lock];
            NSMutableSet *subs = _sessions[sessionId];
            if (!subs) { subs = [NSMutableSet set]; _sessions[sessionId] = subs; }
            if (subscribe) [subs addObject:uri]; else [subs removeObject:uri];
            [_stateLock unlock];
        }
        // Sessionless clients get every notification anyway — succeed either way.
        [self writeRpcResult:fd id:rpcId result:@{}];
        return;
    }

    if ([rpcMethod isEqualToString:@"prompts/list"]) {
        NSArray *prompts = [self.host mcpPromptDefinitions] ?: @[];
        [self writeRpcResult:fd id:rpcId result:@{ @"prompts": prompts }];
        return;
    }

    if ([rpcMethod isEqualToString:@"prompts/get"]) {
        NSString *name = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
        NSDictionary *args = [params[@"arguments"] isKindOfClass:[NSDictionary class]] ? params[@"arguments"] : nil;
        if (!name.length) { [self writeRpcError:fd id:rpcId code:-32602 message:@"Missing prompt name"]; return; }
        NSDictionary *prompt = [self.host mcpGetPrompt:name arguments:args];
        if (!prompt) { [self writeRpcError:fd id:rpcId code:-32602 message:[NSString stringWithFormat:@"Unknown prompt: %@", name]]; return; }
        [self writeRpcResult:fd id:rpcId result:prompt];
        return;
    }

    [self writeRpcError:fd id:rpcId code:-32601 message:[NSString stringWithFormat:@"Method not found: %@", rpcMethod ?: @"(null)"]];
}

// ── small helpers ───────────────────────────────────────────────────────────
- (BOOL)originIsLocal:(NSString *)origin {
    NSString *o = [origin lowercaseString];
    return [o isEqualToString:@"null"] ||
           [o hasPrefix:@"http://127.0.0.1"] || [o hasPrefix:@"https://127.0.0.1"] ||
           [o hasPrefix:@"http://localhost"] || [o hasPrefix:@"https://localhost"] ||
           [o hasPrefix:@"http://[::1]"]     || [o hasPrefix:@"https://[::1]"];
}

// Length-independent constant-time compare to avoid leaking the token via timing.
- (BOOL)constantTimeEqual:(NSString *)a to:(NSString *)b {
    NSData *da = [a dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *db = [b dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (da.length != db.length) return NO;
    const unsigned char *pa = (const unsigned char *)da.bytes;
    const unsigned char *pb = (const unsigned char *)db.bytes;
    unsigned char diff = 0;
    for (NSUInteger i = 0; i < da.length; i++) diff |= (unsigned char)(pa[i] ^ pb[i]);
    return diff == 0;
}

@end
