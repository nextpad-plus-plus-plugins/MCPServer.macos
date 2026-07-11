// NppMcpPanel.h — the dockable side panel (settings on top, request log below),
// styled after the Analyse Plugin panel. All controls drive NppMcpController.

#import <Cocoa/Cocoa.h>

@class NppMcpController;

@interface NppMcpPanel : NSView

- (instancetype)initWithController:(NppMcpController *)controller;

// Reflect current controller state into the controls (called on show / change).
- (void)refreshFromController;

// Append one line to the log (thread-safe; marshals to main).
- (void)appendLog:(NSString *)line;

@end
