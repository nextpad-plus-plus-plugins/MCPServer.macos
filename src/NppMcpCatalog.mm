// NppMcpCatalog.mm — see NppMcpCatalog.h.

#import "NppMcpCatalog.h"

// Every IDM below exists in the host's NPPM_MENUCOMMAND map
// (src/NppCommandDispatch.mm, verified 2026-12-28). Names are stable API —
// never rename an entry, only add.
static const NppMcpMenuCommand kCommands[] = {
    // ── case transforms (selection, or word at caret per host rules) ──
    { "uppercase",                 42016, "Convert the selection to UPPERCASE" },
    { "lowercase",                 42017, "Convert the selection to lowercase" },
    { "proper_case",               42068, "Convert the selection to Proper Case (blend)" },
    { "sentence_case",             42070, "Convert the selection to Sentence case (blend)" },
    { "invert_case",               42071, "Invert the case of the selection" },
    { "random_case",               42072, "Randomize the case of the selection" },
    // ── line operations ──
    { "duplicate_line",            42010, "Duplicate the current line or selection" },
    { "split_lines",               42012, "Split long lines at the edge of the view" },
    { "join_lines",                42013, "Join the selected lines into one" },
    { "move_line_up",              42014, "Move the current line or selection up" },
    { "move_line_down",            42015, "Move the current line or selection down" },
    { "indent",                    42008, "Indent the current line or selection" },
    { "unindent",                  42009, "Unindent the current line or selection" },
    { "insert_blank_line_above",   42057, "Insert a blank line above the caret" },
    { "insert_blank_line_below",   42058, "Insert a blank line below the caret" },
    { "remove_consecutive_duplicate_lines", 42077, "Remove consecutive duplicate lines" },
    { "remove_duplicate_lines",    42079, "Remove all duplicate lines in the document" },
    // ── comments ──
    { "toggle_line_comment",       42022, "Toggle the line comment on the selection" },
    { "add_line_comment",          42035, "Comment the selected lines (single-line style)" },
    { "remove_line_comment",       42036, "Uncomment the selected lines (single-line style)" },
    { "add_block_comment",         42023, "Wrap the selection in a block comment" },
    { "remove_block_comment",      42047, "Remove the block comment around the selection" },
    // ── whitespace ──
    { "trim_trailing_whitespace",  42024, "Remove trailing whitespace from every line" },
    { "trim_leading_whitespace",   42042, "Remove leading whitespace from every line" },
    { "trim_leading_and_trailing", 42043, "Remove leading and trailing whitespace" },
    { "eol_to_space",              42044, "Replace line endings with spaces (unwrap)" },
    { "trim_and_eol_to_space",     42045, "Trim whitespace and replace line endings with spaces" },
    { "tabs_to_spaces",            42046, "Convert tabs to spaces in the document" },
    { "spaces_to_tabs_leading",    42053, "Convert leading spaces to tabs" },
    { "spaces_to_tabs_all",        42054, "Convert all spaces to tabs" },
    // ── text direction ──
    { "text_direction_rtl",        42026, "Display the document right-to-left" },
    { "text_direction_ltr",        42027, "Display the document left-to-right" },
    // ── EOL conversion (rewrites existing line endings) ──
    { "convert_eol_to_crlf",       45001, "Convert all line endings to CRLF (Windows)" },
    { "convert_eol_to_lf",         45002, "Convert all line endings to LF (Unix/macOS)" },
    { "convert_eol_to_cr",         45003, "Convert all line endings to CR (classic Mac)" },
    // ── encoding CONVERSION (re-encodes content; never a reinterpret prompt) ──
    { "convert_to_ansi",           45009, "Convert the document content to ANSI (Windows-1252)" },
    { "convert_to_utf8",           45010, "Convert the document content to UTF-8" },
    { "convert_to_utf8_bom",       45011, "Convert the document content to UTF-8 with BOM" },
    { "convert_to_utf16_be",       45012, "Convert the document content to UTF-16 BE with BOM" },
    { "convert_to_utf16_le",       45013, "Convert the document content to UTF-16 LE with BOM" },
    // ── bookmarked-line operations (pair with the bookmark tools) ──
    { "toggle_bookmark",           43005, "Toggle a bookmark on the current line" },
    { "clear_all_bookmarks",       43008, "Remove every bookmark in the document" },
    { "cut_bookmarked_lines",      43018, "Cut all bookmarked lines to the clipboard" },
    { "copy_bookmarked_lines",     43019, "Copy all bookmarked lines to the clipboard" },
    { "paste_to_bookmarked_lines", 43020, "Replace each bookmarked line with the clipboard text" },
    { "remove_bookmarked_lines",   43021, "Delete all bookmarked lines" },
    { "remove_non_bookmarked_lines", 43051, "Delete every line that is NOT bookmarked" },
    // ── folding ──
    { "fold_all",                  44010, "Collapse all folds" },
    { "unfold_all",                44029, "Expand all folds" },
    { "fold_current_level",        44030, "Collapse folds at the current level" },
    { "unfold_current_level",      44031, "Expand folds at the current level" },
    // ── view / workspace (non-modal) ──
    { "move_to_other_view",        10001, "Move the active tab to the other editor view" },
    { "clone_to_other_view",       10002, "Clone the active tab into the other editor view" },
    { "focus_other_view",          44072, "Move keyboard focus to the other editor view" },
    { "toggle_word_wrap",          44022, "Toggle word wrap" },
    { "toggle_whitespace_display", 44019, "Toggle visible whitespace and EOL characters" },
    { "zoom_in",                   44023, "Zoom the editor in one step" },
    { "zoom_out",                  44024, "Zoom the editor out one step" },
    { "zoom_reset",                44033, "Reset the editor zoom" },
    // ── panels (non-modal; good for 'show the user') ──
    { "show_document_map",         44080, "Show the Document Map panel" },
    { "show_function_list",        44084, "Show the Function List panel" },
    { "show_document_list",        44070, "Show the Document List panel" },
    { "show_clipboard_history",    42052, "Show the Clipboard History panel" },
    { "show_character_panel",      42051, "Show the ASCII character panel" },
};

const NppMcpMenuCommand *NppMcpMenuCommands(size_t *outCount) {
    if (outCount) *outCount = sizeof(kCommands) / sizeof(kCommands[0]);
    return kCommands;
}

const NppMcpMenuCommand *NppMcpMenuCommandNamed(NSString *name) {
    if (!name.length) return NULL;
    const char *n = name.UTF8String;
    if (!n) return NULL;
    for (size_t i = 0; i < sizeof(kCommands) / sizeof(kCommands[0]); i++)
        if (strcmp(kCommands[i].name, n) == 0) return &kCommands[i];
    return NULL;
}

// ── encoding / EOL names ─────────────────────────────────────────────────────
// Windows UniMode (host nppUniModeForEditor): uni8Bit=0 ANSI, uniUTF8=1 (BOM),
// uni16BE=2, uni16LE=3, uniUTF8_NoBOM=4, uni7Bit=5, uni16BE_NoBOM=6,
// uni16LE_NoBOM=7. The host never reports 5 (folds 7-bit to 0/4 as Windows does).
NSString *NppMcpEncodingName(intptr_t uniMode) {
    switch (uniMode) {
        case 0: return @"ansi";
        case 1: return @"utf8-bom";
        case 2: return @"utf16-be-bom";
        case 3: return @"utf16-le-bom";
        case 4: return @"utf8";
        case 5: return @"ascii";
        case 6: return @"utf16-be";
        case 7: return @"utf16-le";
        default: return nil;
    }
}

NSString *NppMcpEolFormatName(intptr_t eolType) {
    switch (eolType) {
        case 0: return @"crlf";
        case 1: return @"cr";
        case 2: return @"lf";
        default: return nil;
    }
}

// ── shortcuts.xml macros ─────────────────────────────────────────────────────
NSArray<NSDictionary *> *NppMcpParseMacrosXML(NSData *xmlData) {
    if (!xmlData.length) return @[];
    NSError *e = nil;
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:xmlData
                                                     options:NSXMLNodeOptionsNone
                                                       error:&e];
    if (!doc) return @[];
    NSArray *nodes = [doc nodesForXPath:@"/NotepadPlus/Macros/Macro" error:&e];
    if (!nodes.count) return @[];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:nodes.count];
    for (NSXMLElement *m in nodes) {
        if (![m isKindOfClass:[NSXMLElement class]]) continue;
        NSString *name = [[m attributeForName:@"name"] stringValue];
        if (!name.length) continue;
        NSUInteger steps = [m elementsForName:@"Action"].count;
        [out addObject:@{ @"name": name, @"steps": @(steps) }];
    }
    return out;
}
