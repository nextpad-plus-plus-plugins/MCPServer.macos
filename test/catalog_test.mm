// catalog_test.mm — offline checks for NppMcpCatalog (table hygiene + macro parser).
//
//   clang++ -fobjc-arc -std=c++17 -I src test/catalog_test.mm src/NppMcpCatalog.mm \
//           -framework Foundation -o /tmp/mcp_catalog_test && /tmp/mcp_catalog_test

#import <Foundation/Foundation.h>
#import "NppMcpCatalog.h"

static int passed = 0, failed = 0;
#define CHECK(name, cond) do { \
    if (cond) { passed++; printf("[PASS] %s\n", name); } \
    else      { failed++; printf("[FAIL] %s\n", name); } } while (0)

int main(void) {
    @autoreleasepool {
        size_t count = 0;
        const NppMcpMenuCommand *cmds = NppMcpMenuCommands(&count);
        CHECK("catalog non-empty", count >= 50);

        NSMutableSet *names = [NSMutableSet set];
        NSMutableSet *idms = [NSMutableSet set];
        BOOL descOk = YES, idmRangeOk = YES;
        for (size_t i = 0; i < count; i++) {
            [names addObject:@(cmds[i].name)];
            [idms addObject:@(cmds[i].idm)];
            if (!cmds[i].description || !strlen(cmds[i].description)) descOk = NO;
            // Everything we whitelist lives in the known host map ranges.
            int idm = cmds[i].idm;
            if (!((idm >= 10001 && idm <= 10002) || (idm >= 42008 && idm <= 45013)))
                idmRangeOk = NO;
        }
        CHECK("names unique", names.count == count);
        CHECK("idms unique", idms.count == count);
        CHECK("every entry described", descOk);
        CHECK("idms inside known map ranges", idmRangeOk);

        // Deliberate exclusions: blocking dialogs + the reinterpret family.
        const char *banned[] = { "41008", "41010", "42032", "44049" };
        BOOL noBanned = YES;
        for (size_t i = 0; i < count; i++) {
            char b[16]; snprintf(b, sizeof b, "%d", cmds[i].idm);
            for (size_t j = 0; j < sizeof(banned)/sizeof(*banned); j++)
                if (!strcmp(b, banned[j])) noBanned = NO;
            if (cmds[i].idm >= 45004 && cmds[i].idm <= 45008) noBanned = NO;  // reinterpret
            if (cmds[i].idm >= 45020 && cmds[i].idm <= 45068) noBanned = NO;  // charsets
        }
        CHECK("no dialog/reinterpret commands", noBanned);

        CHECK("lookup hit", NppMcpMenuCommandNamed(@"uppercase") != NULL &&
                            NppMcpMenuCommandNamed(@"uppercase")->idm == 42016);
        CHECK("lookup miss", NppMcpMenuCommandNamed(@"nope") == NULL);
        CHECK("lookup nil-safe", NppMcpMenuCommandNamed(@"") == NULL);

        CHECK("encoding names", [NppMcpEncodingName(0) isEqualToString:@"ansi"] &&
                                [NppMcpEncodingName(1) isEqualToString:@"utf8-bom"] &&
                                [NppMcpEncodingName(4) isEqualToString:@"utf8"] &&
                                [NppMcpEncodingName(7) isEqualToString:@"utf16-le"] &&
                                NppMcpEncodingName(-1) == nil && NppMcpEncodingName(8) == nil);
        CHECK("eol names", [NppMcpEolFormatName(0) isEqualToString:@"crlf"] &&
                           [NppMcpEolFormatName(1) isEqualToString:@"cr"] &&
                           [NppMcpEolFormatName(2) isEqualToString:@"lf"] &&
                           NppMcpEolFormatName(-1) == nil && NppMcpEolFormatName(3) == nil);

        // Macro parser — the Windows-compatible shortcuts.xml shape, with a
        // comment and a macro-less sibling section.
        NSString *xml =
            @"<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n"
            @"<NotepadPlus>\n"
            @"  <!-- example: <Macro name=\"Fake\"/> inside a comment -->\n"
            @"  <InternalCommands/>\n"
            @"  <Macros>\n"
            @"    <Macro name=\"Clean Pages\" Ctrl=\"no\" Alt=\"no\" Shift=\"no\" Key=\"0\">\n"
            @"      <Action type=\"0\" message=\"2170\" wParam=\"0\" lParam=\"0\" sParam=\"x\" />\n"
            @"      <Action type=\"1\" message=\"2300\" wParam=\"0\" lParam=\"0\" sParam=\"\" />\n"
            @"    </Macro>\n"
            @"    <Macro name=\"Unicode — названия verbatim\" Ctrl=\"no\" Alt=\"no\" Shift=\"no\" Key=\"0\">\n"
            @"      <Action type=\"2\" message=\"0\" wParam=\"42024\" lParam=\"0\" sParam=\"\" />\n"
            @"    </Macro>\n"
            @"  </Macros>\n"
            @"</NotepadPlus>\n";
        NSArray *macros = NppMcpParseMacrosXML([xml dataUsingEncoding:NSUTF8StringEncoding]);
        CHECK("macro parse count", macros.count == 2);
        CHECK("macro names+steps", [macros[0][@"name"] isEqualToString:@"Clean Pages"] &&
                                   [macros[0][@"steps"] intValue] == 2 &&
                                   [macros[1][@"name"] isEqualToString:@"Unicode — названия verbatim"] &&
                                   [macros[1][@"steps"] intValue] == 1);
        CHECK("macro parse: nil data", NppMcpParseMacrosXML(nil).count == 0);
        CHECK("macro parse: garbage", NppMcpParseMacrosXML([@"not xml" dataUsingEncoding:NSUTF8StringEncoding]).count == 0);
        CHECK("macro parse: no Macros node",
              NppMcpParseMacrosXML([@"<NotepadPlus/>" dataUsingEncoding:NSUTF8StringEncoding]).count == 0);
    }
    printf("\n%d passed, %d failed\n", passed, failed);
    return failed ? 1 : 0;
}
