// NppMcpServer.mm — see NppMcpServer.h.

#import "NppMcpServer.h"

#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>

static const NSUInteger kMaxRequestBytes = 16 * 1024 * 1024;   // 16 MB hard cap

@implementation NppMcpServer {
    int                  _listenFd;
    int                  _port;
    volatile BOOL        _running;
    dispatch_queue_t     _acceptQueue;
}

- (instancetype)init {
    if ((self = [super init])) {
        _listenFd = -1;
        _port = 0;
        _running = NO;
        _acceptQueue = dispatch_queue_create("org.nextpad.mcp.accept", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc { [self stop]; }

- (BOOL)running { return _running; }
- (int)port { return _port; }

// ── lifecycle ────────────────────────────────────────────────────────────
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
        // Read timeout so a stalled client can't wedge the single-threaded loop.
        struct timeval tv = { .tv_sec = 15, .tv_usec = 0 };
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        @autoreleasepool {
            [self handleConnection:cfd];
        }
        close(cfd);
    }
}

// ── socket read/write helpers ──────────────────────────────────────────────
static BOOL sendAll(int fd, const void *data, size_t len) {
    const char *p = (const char *)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

- (void)writeResponseTo:(int)fd status:(int)status reason:(const char *)reason
                   json:(nullable NSData *)body {
    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %s\r\n", status, reason];
    [head appendString:@"Content-Type: application/json\r\n"];
    [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)(body ? body.length : 0)];
    if (status == 401)
        [head appendString:@"WWW-Authenticate: Bearer\r\n"];
    [head appendString:@"Connection: close\r\n\r\n"];
    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    if (!sendAll(fd, headData.bytes, headData.length)) return;
    if (body.length) sendAll(fd, body.bytes, body.length);
}

// Send a JSON-RPC error object wrapped in an HTTP 200 (transport ok, RPC error).
- (void)writeRpcError:(int)fd id:(nullable id)rpcId code:(int)code message:(NSString *)message {
    NSMutableDictionary *err = [@{ @"code": @(code), @"message": message } mutableCopy];
    NSDictionary *resp = @{ @"jsonrpc": @"2.0", @"id": rpcId ?: [NSNull null], @"error": err };
    NSData *body = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    [self writeResponseTo:fd status:200 reason:"OK" json:body];
}

- (void)writeRpcResult:(int)fd id:(id)rpcId result:(NSDictionary *)result {
    NSDictionary *resp = @{ @"jsonrpc": @"2.0", @"id": rpcId, @"result": result };
    NSData *body = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    [self writeResponseTo:fd status:200 reason:"OK" json:body];
}

// ── one HTTP request ────────────────────────────────────────────────────────
- (void)handleConnection:(int)fd {
    // 1. Read headers (until CRLFCRLF), then the Content-Length body.
    NSMutableData *buf = [NSMutableData data];
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange sepRange = { NSNotFound, 0 };
    char tmp[8192];
    while (1) {
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n <= 0) return;                                  // client closed / timeout
        [buf appendBytes:tmp length:(NSUInteger)n];
        sepRange = [buf rangeOfData:sep options:0 range:NSMakeRange(0, buf.length)];
        if (sepRange.location != NSNotFound) break;
        if (buf.length > 64 * 1024) { [self writeResponseTo:fd status:431 reason:"Request Header Fields Too Large" json:nil]; return; }
    }

    NSUInteger headerEnd = sepRange.location;
    NSString *headerStr = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, headerEnd)]
                                                encoding:NSUTF8StringEncoding] ?: @"";
    NSArray<NSString *> *lines = [headerStr componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) { [self writeResponseTo:fd status:400 reason:"Bad Request" json:nil]; return; }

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
        return;
    }

    // 3. Only /mcp is served.
    NSString *cleanPath = [[path componentsSeparatedByString:@"?"] firstObject] ?: path;
    if (![cleanPath isEqualToString:@"/mcp"] && ![cleanPath isEqualToString:@"/mcp/"]) {
        [self writeResponseTo:fd status:404 reason:"Not Found" json:nil];
        return;
    }

    // 4. Auth — required on every request, including initialize.
    NSString *token = [self.host mcpAuthToken] ?: @"";
    NSString *auth  = headers[@"authorization"] ?: @"";
    NSString *expected = [@"Bearer " stringByAppendingString:token];
    if (token.length == 0 || ![self constantTimeEqual:auth to:expected]) {
        [self writeResponseTo:fd status:401 reason:"Unauthorized" json:nil];
        [self.host mcpLog:@"✗ 401 unauthorized (bad or missing Bearer token)"];
        return;
    }

    // 5. Method routing. Server-initiated SSE (GET) and teardown (DELETE).
    if ([method isEqualToString:@"GET"]) {
        [self writeResponseTo:fd status:405 reason:"Method Not Allowed" json:nil];
        return;
    }
    if ([method isEqualToString:@"DELETE"]) {
        [self writeResponseTo:fd status:200 reason:"OK" json:nil];
        return;
    }
    if (![method isEqualToString:@"POST"]) {
        [self writeResponseTo:fd status:405 reason:"Method Not Allowed" json:nil];
        return;
    }

    // 6. Read the Content-Length body (some bytes may already be buffered).
    NSUInteger contentLen = (NSUInteger)[headers[@"content-length"] integerValue];
    if (contentLen > kMaxRequestBytes) { [self writeResponseTo:fd status:413 reason:"Payload Too Large" json:nil]; return; }
    NSUInteger bodyStart = headerEnd + sep.length;
    NSMutableData *body = [[buf subdataWithRange:NSMakeRange(bodyStart, buf.length - bodyStart)] mutableCopy];
    while (body.length < contentLen) {
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n <= 0) return;
        [body appendBytes:tmp length:(NSUInteger)n];
    }
    if (body.length > contentLen) [body setLength:contentLen];

    [self dispatchJsonRpc:body toConnection:fd];
}

- (void)dispatchJsonRpc:(NSData *)body toConnection:(int)fd {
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
        NSString *pv = [params[@"protocolVersion"] isKindOfClass:[NSString class]]
                       ? params[@"protocolVersion"] : @"2025-06-18";
        NSDictionary *result = @{
            @"protocolVersion": pv,
            @"capabilities": @{ @"tools": @{ @"listChanged": @NO } },
            @"serverInfo": @{ @"name": @"nextpad-mcp", @"version": @"1.0.0" },
            @"instructions": @"Nextpad++ editor. Tools read the live editor state — the active "
                             @"document (including unsaved edits), the current selection/caret, "
                             @"the list of open files, and in-document search. Use these to see "
                             @"what the user is actually looking at, not just files on disk."
        };
        [self writeRpcResult:fd id:rpcId result:result];
        NSString *ci = [params[@"clientInfo"] isKindOfClass:[NSDictionary class]]
                       ? (params[@"clientInfo"][@"name"] ?: @"client") : @"client";
        [self.host mcpLog:[NSString stringWithFormat:@"→ initialize (client: %@)", ci]];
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
        [self.host mcpLog:[NSString stringWithFormat:@"%@ tools/call %@", isErr ? @"✗" : @"✓", name]];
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
