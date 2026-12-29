// NppMcpCatalog.h — pure-Foundation data tables and parsers for NppMCP.
//
// Everything here is editor-independent (no NppData, no Scintilla handles) so
// it can be unit-tested offline (test/catalog_test.mm):
//   • the curated run_menu_command whitelist (name → IDM id + description)
//   • encoding / EOL display-name maps (NPPM_GETBUFFERENCODING / *FORMAT values)
//   • the shortcuts.xml macro parser (list_macros)

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ── run_menu_command whitelist ───────────────────────────────────────────────
// Curated subset of the host's NPPM_MENUCOMMAND map (src/NppCommandDispatch.mm).
// Inclusion rules: editor-state transforms and non-modal view/panel toggles
// only. Deliberately EXCLUDED: anything that can open a blocking dialog
// (save-as, print, find dialogs, run-macro-×N, View ▸ Summary, and the
// encoding REINTERPRET family 45004-45008/45020-45068 — host ≥ fd0def8 can
// warn before a reinterpret wipes a clean buffer's undo), file ops already
// covered by scoped tools, and clipboard/undo primitives agents don't need.
typedef struct {
    const char *name;         // stable snake_case tool-facing name
    int         idm;          // host IDM id (NPPM_MENUCOMMAND lParam)
    const char *description;  // one line for list_menu_commands
} NppMcpMenuCommand;

// Returns the static whitelist; *outCount receives the entry count.
const NppMcpMenuCommand *NppMcpMenuCommands(size_t *outCount);

// Lookup by tool-facing name (case-sensitive). Returns NULL when absent.
const NppMcpMenuCommand *_Nullable NppMcpMenuCommandNamed(NSString *name);

// ── encoding / EOL names ─────────────────────────────────────────────────────
// NPPM_GETBUFFERENCODING returns Windows' UniMode (0..7, -1 unknown).
NSString *_Nullable NppMcpEncodingName(intptr_t uniMode);
// NPPM_GETBUFFERFORMAT returns EolType: 0 = CRLF (windows), 1 = CR (macos),
// 2 = LF (unix); -1 unknown.
NSString *_Nullable NppMcpEolFormatName(intptr_t eolType);

// ── shortcuts.xml macros ─────────────────────────────────────────────────────
// Parses <NotepadPlus><Macros><Macro name=…> out of a shortcuts.xml blob.
// Returns [{ "name": NSString, "steps": NSNumber }] in file order; invalid or
// macro-less XML yields an empty array (never nil). Macro names are USER DATA —
// returned verbatim, never translated or trimmed.
NSArray<NSDictionary *> *NppMcpParseMacrosXML(NSData *_Nullable xmlData);

NS_ASSUME_NONNULL_END
