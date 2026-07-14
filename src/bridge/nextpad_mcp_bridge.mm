// nextpad-mcp-bridge — stdio ↔ HTTP proxy for the Nextpad++ MCP server.
//
// Claude Desktop (and any stdio-only MCP client) can't reach a localhost HTTP
// MCP server directly. This tiny binary bridges the gap: Claude Desktop spawns
// it as a local "command" MCP server, and it forwards newline-delimited
// JSON-RPC between stdin/stdout and the NppMCP HTTP endpoint on 127.0.0.1,
// adding the bearer token.
//
//   nextpad-mcp-bridge --port 52700       (token via NEXTPAD_MCP_TOKEN env)
//
// The NppMCP server is stateless: every request is an independent POST to
// /mcp; a request (has "id") gets a 200 + JSON body, a notification gets a 202
// with an empty body, and transport errors (401/404/…) come back empty. So the
// rule is simply: forward each stdin line as a POST, and write the response
// body to stdout only when it's non-empty. No sessions, no SSE.
//
// stdout carries ONLY protocol messages; ALL diagnostics go to stderr (Claude
// Desktop surfaces stderr in its MCP logs).

#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void logErr(NSString *s) {
    fprintf(stderr, "[nextpad-mcp-bridge] %s\n", s.UTF8String ?: "");
    fflush(stderr);
}

// The JSON-RPC "id" of a message (nil for notifications / unparseable) — used
// to send a well-formed error reply when the server is unreachable.
static id parseRpcId(NSData *msg) {
    id obj = [NSJSONSerialization JSONObjectWithData:msg options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)obj)[@"id"] : nil;
}

static void writeLine(NSData *jsonLine) {
    if (!jsonLine.length) return;
    fwrite(jsonLine.bytes, 1, jsonLine.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);           // stdio transport: flush every framed message
}

static void writeRpcError(id rpcId, int code, NSString *message) {
    if (!rpcId) return;       // notifications get no reply
    NSDictionary *obj = @{ @"jsonrpc": @"2.0", @"id": rpcId,
        @"error": @{ @"code": @(code), @"message": message ?: @"bridge error" } };
    writeLine([NSJSONSerialization dataWithJSONObject:obj options:0 error:nil]);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        int port = 0;
        NSString *token = nil;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--port") == 0 && i + 1 < argc)      port = atoi(argv[++i]);
            else if (strncmp(argv[i], "--port=", 7) == 0)            port = atoi(argv[i] + 7);
            else if (strcmp(argv[i], "--token") == 0 && i + 1 < argc) token = @(argv[++i]);
        }
        NSDictionary *env = [NSProcessInfo processInfo].environment;
        if (port <= 0)      port = [env[@"NEXTPAD_MCP_PORT"] intValue];
        if (port <= 0)      port = 52700;
        if (!token.length)  token = env[@"NEXTPAD_MCP_TOKEN"];
        if (!token.length)  logErr(@"warning: no token (NEXTPAD_MCP_TOKEN) — server will 401");

        NSURL *url = [NSURL URLWithString:
            [NSString stringWithFormat:@"http://127.0.0.1:%d/mcp", port]];
        NSString *bearer = [@"Bearer " stringByAppendingString:(token ?: @"")];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 300;   // tool calls can be slow
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

        logErr([NSString stringWithFormat:@"proxying stdio <-> %@", url]);

        // Line-delimited JSON-RPC in; sequential request/response out.
        char *line = NULL; size_t cap = 0; ssize_t n;
        while ((n = getline(&line, &cap, stdin)) != -1) {
            while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
            if (n == 0) continue;
            NSData *reqData = [NSData dataWithBytes:line length:(NSUInteger)n];

            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
            req.HTTPMethod = @"POST";
            [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
            [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
            [req setValue:bearer forHTTPHeaderField:@"Authorization"];
            req.HTTPBody = reqData;

            __block NSData *respData = nil;
            __block NSInteger status = 0;
            __block NSError *reqErr = nil;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [[session dataTaskWithRequest:req completionHandler:
              ^(NSData *d, NSURLResponse *r, NSError *e) {
                respData = d; reqErr = e;
                status = [r isKindOfClass:[NSHTTPURLResponse class]]
                         ? [(NSHTTPURLResponse *)r statusCode] : 0;
                dispatch_semaphore_signal(sem);
            }] resume];
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

            if (reqErr) {
                writeRpcError(parseRpcId(reqData), -32001,
                    [NSString stringWithFormat:@"bridge: cannot reach Nextpad++ (%@)",
                     reqErr.localizedDescription]);
                logErr([NSString stringWithFormat:@"request failed: %@", reqErr.localizedDescription]);
                continue;
            }
            if (status == 202) continue;                          // notification ack
            if (status == 200 && respData.length) { writeLine(respData); continue; }
            // transport-level error (401/403/404/…): keep the client from hanging.
            writeRpcError(parseRpcId(reqData), -32002,
                [NSString stringWithFormat:@"bridge: server returned HTTP %ld", (long)status]);
            logErr([NSString stringWithFormat:@"HTTP %ld", (long)status]);
        }
        free(line);
        logErr(@"stdin closed — exiting");
    }
    return 0;
}
