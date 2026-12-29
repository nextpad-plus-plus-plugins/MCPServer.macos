// harness_main.mm — standalone transport/auth/JSON-RPC test for NppMcpServer.
// Links only NppMcpServer.mm + Foundation (no AppKit / no editor). A stub host
// supplies a fixed token + a couple of fake tools so we can curl the endpoint.
//
//   clang++ -fobjc-arc -std=c++17 -I ../src harness_main.mm ../src/NppMcpServer.mm \
//           -framework Foundation -o /tmp/mcp_harness

#import <Foundation/Foundation.h>
#import "NppMcpServer.h"

@interface StubHost : NSObject <NppMcpToolHost>
@end

@implementation StubHost
- (NSString *)mcpAuthToken { return @"testtoken123"; }
- (BOOL)mcpReadOnly        { return YES; }
- (NSString *)mcpServerVersion { return @"9.9.9-test"; }
- (NSString *)mcpInstructions  { return @"stub instructions"; }
- (void)mcpClientConnected:(NSString *)clientName { NSLog(@"[client] %@", clientName); }
- (NSArray<NSDictionary *> *)mcpToolDefinitions {
    return @[ @{ @"name": @"get_status",
                 @"description": @"stub",
                 @"inputSchema": @{ @"type": @"object", @"properties": @{} } } ];
}
- (NSString *)mcpCallTool:(NSString *)name arguments:(NSDictionary *)arguments isError:(BOOL *)isError {
    if ([name isEqualToString:@"boom"]) { if (isError) *isError = YES; return @"{\"error\":\"stub failure\"}"; }
    return [NSString stringWithFormat:@"{\"ok\":true,\"tool\":\"%@\"}", name];
}
- (NSArray<NSDictionary *> *)mcpResourceDefinitions {
    return @[ @{ @"uri": @"nextpad://active-document", @"name": @"Active document",
                 @"mimeType": @"application/json" },
              @{ @"uri": @"nextpad://workspace", @"name": @"Workspace",
                 @"mimeType": @"application/json" } ];
}
- (NSString *)mcpReadResource:(NSString *)uri mimeType:(NSString **)mime {
    if (mime) *mime = @"application/json";
    if ([uri isEqualToString:@"nextpad://active-document"]) return @"{\"stub\":\"active\"}";
    if ([uri isEqualToString:@"nextpad://workspace"])       return @"{\"stub\":\"workspace\"}";
    return nil;
}
- (NSArray<NSDictionary *> *)mcpPromptDefinitions {
    return @[ @{ @"name": @"stub_prompt", @"description": @"stub", @"arguments": @[] } ];
}
- (NSDictionary *)mcpGetPrompt:(NSString *)name arguments:(NSDictionary *)args {
    if (![name isEqualToString:@"stub_prompt"]) return nil;
    return @{ @"description": @"stub",
              @"messages": @[ @{ @"role": @"user",
                                 @"content": @{ @"type": @"text", @"text": @"hello" } } ] };
}
- (void)mcpLog:(NSString *)line { NSLog(@"[log] %@", line); }
@end

// stdin commands (one per line) let the transport test trigger server-side
// notifications: "update <uri>", "toolschanged", "quit".
static void runStdinLoop(NppMcpServer *server) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        char line[512];
        while (fgets(line, sizeof line, stdin)) {
            NSString *s = [[NSString stringWithUTF8String:line]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([s hasPrefix:@"update "])
                [server notifyResourceUpdated:[s substringFromIndex:7]];
            else if ([s isEqualToString:@"toolschanged"])
                [server notifyToolListChanged];
            else if ([s isEqualToString:@"quit"])
                exit(0);
        }
    });
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        int port = (argc > 1) ? atoi(argv[1]) : 52799;
        StubHost *host = [[StubHost alloc] init];
        NppMcpServer *server = [[NppMcpServer alloc] init];
        server.host = host;
        if (![server startOnPort:port]) { NSLog(@"start failed"); return 1; }
        NSLog(@"harness up on %d", port);
        runStdinLoop(server);
        [[NSRunLoop currentRunLoop] run];   // keep process alive for the accept queue
    }
    return 0;
}
