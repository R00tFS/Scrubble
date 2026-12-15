#if TARGET_OS_OSX

#import <Cocoa/Cocoa.h>
#import "CredentialStore.h"

@interface ScrubbleMacSettings : NSWindowController <NSWindowDelegate>

@property (copy) void (^onSettingsChanged)(void);

- (void)showWindow;

@end

#endif
