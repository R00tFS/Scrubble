#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface SCRUBRootListController : PSListController {
	NSString *_daemonStatus;
	BOOL _pingPending;
	BOOL _daemonRunning;
	BOOL _observingPong;
}
- (void)daemonDidPong;
@end

@interface SCRUBManualLoginListController : SCRUBRootListController
@end
