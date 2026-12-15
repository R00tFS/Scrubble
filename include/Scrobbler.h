#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#if !TARGET_OS_OSX
#import <MediaRemote/MediaRemote.h>
#endif
#import "Constants.h"

#define ScrubbleTrackScrobbledNotification @"ScrubbleTrackScrobbledNotification"
#define ScrubbleNowPlayingChangedNotification @"ScrubbleNowPlayingChangedNotification"
#define ScrubbleScrobbleFailedNotification @"ScrubbleScrobbleFailedNotification"

BOOL SCRMediaRemoteSymbolsAvailable(void);

@interface Scrobbler : NSObject

@property (strong, atomic) NSString *token;
@property (strong, atomic) NSString *apiKey;
@property (strong, atomic) NSString *apiSecret;
@property (strong, atomic) NSString *username;
@property (strong, atomic) NSString *password;
@property (strong, atomic) NSArray<NSString *> *selectedApps;
@property (atomic) float scrobbleAfter;
@property (atomic) bool loggedIn;

-(void) registerObserver;
-(void) unregisterObserver;
#if !TARGET_OS_OSX
-(void) musicDidChange:(NSNotification*)notification;
#endif
-(void) loadToken;
-(void) scrobbleTrack:(NSString *)music withArtist:(NSString *)artist album:(NSString *)album atTimestamp:(NSString *)timestamp;
-(NSString *) lastScrobbledDisplayString;
-(NSString *) currentPlayingDisplayString;

@end
