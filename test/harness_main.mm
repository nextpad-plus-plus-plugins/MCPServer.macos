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
- (NSArray<NSDictionary *> *)mcpToolDefinitions {
    return @[ @{ @"name": @"get_status",
                 @"description": @"stub",
                 @"inputSchema": @{ @"type": @"object", @"properties": @{} } } ];
}
- (NSString *)mcpCallTool:(NSString *)name arguments:(NSDictionary *)arguments isError:(BOOL *)isError {
    if ([name isEqualToString:@"boom"]) { if (isError) *isError = YES; return @"{\"error\":\"stub failure\"}"; }
    return [NSString stringWithFormat:@"{\"ok\":true,\"tool\":\"%@\"}", name];
}
- (void)mcpLog:(NSString *)line { NSLog(@"[log] %@", line); }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        int port = (argc > 1) ? atoi(argv[1]) : 52799;
        StubHost *host = [[StubHost alloc] init];
        NppMcpServer *server = [[NppMcpServer alloc] init];
        server.host = host;
        if (![server startOnPort:port]) { NSLog(@"start failed"); return 1; }
        NSLog(@"harness up on %d", port);
        [[NSRunLoop currentRunLoop] run];   // keep process alive for the accept queue
    }
    return 0;
}
