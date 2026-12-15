#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import "Scrobbler.h"
#import "CredentialStore.h"
#import "ScrubbleUtils.h"
#import "Constants.h"

#if TARGET_OS_OSX

#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UserNotifications/UserNotifications.h>
#import "ScrubbleMacSettings.h"

#else

#include <notify.h>
#include <spawn.h>
#include <sys/wait.h>
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#include <roothide.h>
#define JBROOT(path) jbroot(path)
#else
#include <libroot.h>
#define JBROOT(path) JBROOT_PATH_CSTRING(path)
#endif

#endif

static BOOL enabled;
#if !TARGET_OS_OSX
static BOOL mediaRemoteAvailable = YES;
#endif
static Scrobbler *scrobbler;

void initScrobbler(NSString *apiKey, NSString *apiSecret, NSString *username, NSString *password, float scrobbleAfter, NSArray *apps) {
#if !TARGET_OS_OSX
	if (!mediaRemoteAvailable) return;
#endif
	if (!scrobbler) scrobbler = [[Scrobbler alloc] init];
	scrobbler.apiKey = apiKey;
	scrobbler.apiSecret = apiSecret;
	scrobbler.username = username;
	scrobbler.password = password;
	scrobbler.loggedIn = false;
	scrobbler.scrobbleAfter = scrobbleAfter;
	scrobbler.selectedApps = apps;
	[scrobbler loadToken];
}

static void stopScrobbler(void) {
	[scrobbler unregisterObserver];
}

void updatePrefs() {
#if TARGET_OS_OSX
	CredentialStore *store = [CredentialStore sharedStore];
	enabled = [store isEnabled];

	NSString *apiKey = [store apiKey];
	NSString *apiSecret = [store apiSecret];
	NSString *username = [store username];
	NSString *password = nil;
	BOOL hasPassword = [store hasPassword];
	float scrobbleAfter = [store scrobbleAfter];
	NSArray *apps = [store enabledApps];
#else

	NSUserDefaults *const prefs = [[NSUserDefaults alloc] initWithSuiteName:PREFS_BUNDLE_ID];
	enabled = (prefs && [prefs objectForKey:@"enabled"]) ? [[prefs valueForKey:@"enabled"] boolValue] : YES;

	NSString *apiKey = ScrubbleResolvedCredential([prefs objectForKey:@"apiKey"], LASTFM_API_KEY);
	NSString *apiSecret = ScrubbleResolvedCredential([prefs objectForKey:@"apiSecret"], LASTFM_API_SECRET);
	NSString *username = [prefs objectForKey:@"username"];
	NSString *password = [prefs objectForKey:@"password"];
	BOOL hasPassword = password != nil;
	float scrobbleAfter = [prefs objectForKey:@"scrobbleAfter"] ? [[prefs objectForKey:@"scrobbleAfter"] floatValue] : 0.7;
	NSArray *apps = [prefs objectForKey:@"enabledApplications"];

	NSString *oauthToken = [prefs objectForKey:@"token"];
	if (oauthToken) {
		[[CredentialStore sharedStore] setToken:oauthToken];
	}
	id metadataFilterPref = [prefs objectForKey:@"metadataFilterEnabled"];
	[[CredentialStore sharedStore] setMetadataFilterEnabled:metadataFilterPref ? [metadataFilterPref boolValue] : YES];
	id scrobbleOnStartupPref = [prefs objectForKey:@"scrobbleOnStartup"];
	[[CredentialStore sharedStore] setScrobbleOnStartup:scrobbleOnStartupPref ? [scrobbleOnStartupPref boolValue] : NO];
#endif

	if (!apiKey.length || !apiSecret.length || !enabled) { enabled = NO; stopScrobbler(); return; }
	NSString *existingToken = [[CredentialStore sharedStore] token];
	if (!existingToken && (!username || !hasPassword)) { enabled = NO; stopScrobbler(); return; }
	initScrobbler(apiKey, apiSecret, username ?: @"", password ?: @"", scrobbleAfter, apps);
}

#if TARGET_OS_OSX

static NSString *launchAgentPlistPath(void) {
	return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/fr.rootfs.scrubble.plist"];
}

static BOOL isLaunchAgentInstalled(void) {
	return [[NSFileManager defaultManager] fileExistsAtPath:launchAgentPlistPath()];
}

static void setLaunchAgentEnabled(BOOL enable) {
	NSString *path = launchAgentPlistPath();
	if (enable) {
		NSDictionary *plist = @{
			@"Label": BUNDLE_ID,
			@"ProgramArguments": @[@"/usr/bin/open", [[NSBundle mainBundle] bundlePath]],
			@"RunAtLoad": @YES,
		};
		[plist writeToFile:path atomically:YES];
	} else {
		[[NSFileManager defaultManager] removeItemAtPath:path error:nil];
	}
}

@interface ScrubbleMenuBarController : NSObject <NSMenuDelegate, UNUserNotificationCenterDelegate>

@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenu *statusMenu;
@property (strong) NSMenuItem *lastScrobbledItem;
@property (strong) NSMenuItem *nowPlayingItem;
@property (strong) NSMenuItem *enabledItem;
@property (strong) NSMenuItem *launchAtLoginItem;
@property (strong) NSMenuItem *notificationsItem;
@property (strong) ScrubbleMacSettings *settingsWindow;

+ (instancetype)sharedController;
- (void)setupMenuBar;
- (void)updateMenuItems;

@end

@implementation ScrubbleMenuBarController

+ (instancetype)sharedController {
    static ScrubbleMenuBarController *sharedController = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedController = [[ScrubbleMenuBarController alloc] init];
    });
    return sharedController;
}

- (BOOL)isLaunchAtLoginEnabled {
    if (@available(macOS 13.0, *)) {
        return SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    }
    return isLaunchAgentInstalled();
}

- (void)setupMenuBar {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];

    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageNamed:@"StatusBarIcon"];
        if (!img) img = [[NSImage alloc] initWithContentsOfFile:[[NSBundle mainBundle] pathForResource:@"StatusBarIcon" ofType:@"png"]];
        [img setTemplate:YES];
        _statusItem.button.image = img;
    } else {
        _statusItem.button.title = @"Scrubble";
    }

    _statusItem.button.toolTip = @"Scrubble - Last.fm Scrobbler";

    _statusMenu = [[NSMenu alloc] init];
    _statusMenu.delegate = self;

    _nowPlayingItem = [[NSMenuItem alloc] initWithTitle:@"Now Playing: Nothing" action:nil keyEquivalent:@""];
    _nowPlayingItem.enabled = NO;
    [_statusMenu addItem:_nowPlayingItem];

    _lastScrobbledItem = [[NSMenuItem alloc] initWithTitle:@"Last Scrobbled: None" action:nil keyEquivalent:@""];
    _lastScrobbledItem.enabled = NO;
    [_statusMenu addItem:_lastScrobbledItem];

    NSMenuItem *openLibraryItem = [[NSMenuItem alloc] initWithTitle:@"Open Library" action:@selector(openLibrary:) keyEquivalent:@"l"];
    openLibraryItem.target = self;
    [_statusMenu addItem:openLibraryItem];

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    _enabledItem = [[NSMenuItem alloc] initWithTitle:@"Scrobbling Enabled" action:@selector(toggleEnabled:) keyEquivalent:@"e"];
    _enabledItem.target = self;
    _enabledItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:_enabledItem];

    _launchAtLoginItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(toggleLaunchAtLogin:) keyEquivalent:@""];
    _launchAtLoginItem.target = self;
    _launchAtLoginItem.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:_launchAtLoginItem];

    _notificationsItem = [[NSMenuItem alloc] initWithTitle:@"Show Notifications" action:@selector(toggleNotifications:) keyEquivalent:@""];
    _notificationsItem.target = self;
    _notificationsItem.state = [[CredentialStore sharedStore] isNotificationsEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [_statusMenu addItem:_notificationsItem];

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings..." action:@selector(openSettings:) keyEquivalent:@","];
    settingsItem.target = self;
    [_statusMenu addItem:settingsItem];

    [_statusMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Scrubble" action:@selector(quitApp:) keyEquivalent:@"q"];
    quitItem.target = self;
    [_statusMenu addItem:quitItem];

    _statusItem.menu = _statusMenu;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(trackScrobbled:)
                                                 name:ScrubbleTrackScrobbledNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(nowPlayingChanged:)
                                                 name:ScrubbleNowPlayingChangedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(scrobbleFailed:)
                                                 name:ScrubbleScrobbleFailedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appWillTerminate:)
                                                 name:NSApplicationWillTerminateNotification
                                               object:nil];

    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    center.delegate = self;

    UNNotificationAction *retry = [UNNotificationAction actionWithIdentifier:@"RETRY"
                                                                       title:@"Retry"
                                                                     options:UNNotificationActionOptionNone];
    UNNotificationAction *copy = [UNNotificationAction actionWithIdentifier:@"COPY_REASON"
                                                                      title:@"Copy reason"
                                                                    options:UNNotificationActionOptionNone];
    UNNotificationCategory *failedCategory = [UNNotificationCategory categoryWithIdentifier:@"SCROBBLE_FAILED"
                                                                                    actions:@[retry, copy]
                                                                          intentIdentifiers:@[]
                                                                                    options:UNNotificationCategoryOptionNone];
    [center setNotificationCategories:[NSSet setWithObject:failedCategory]];

    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                          completionHandler:^(BOOL granted, NSError *error) {
        if (!granted) NSLog(@"[Scrubble] Notification permission denied");
    }];
}

- (void)updateMenuItems {
    _enabledItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;

    if (scrobbler) {
        _nowPlayingItem.title = [NSString stringWithFormat:@"Now Playing: %@", [scrobbler currentPlayingDisplayString]];
        _lastScrobbledItem.title = [NSString stringWithFormat:@"Last Scrobbled: %@", [scrobbler lastScrobbledDisplayString]];
    }
}

- (void)trackScrobbled:(NSNotification *)notification {
    [self updateMenuItems];

    if ([[CredentialStore sharedStore] isNotificationsEnabled]) {
        NSDictionary *info = notification.userInfo;
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = @"Scrobbled";
        content.body = [NSString stringWithFormat:@"%@ - %@", info[@"artist"] ?: @"Unknown Artist", info[@"track"] ?: @"Unknown Track"];

        NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"Scrubble" ofType:@"icns"];
        if (iconPath) {
            UNNotificationAttachment *icon = [UNNotificationAttachment attachmentWithIdentifier:@"icon"
                                                                                            URL:[NSURL fileURLWithPath:iconPath]
                                                                                        options:nil
                                                                                          error:nil];
            if (icon) content.attachments = @[icon];
        }

        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString]
                                                                              content:content
                                                                              trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
    }
}

- (void)nowPlayingChanged:(NSNotification *)notification {
    [self updateMenuItems];
}

- (void)appWillTerminate:(NSNotification *)notification {
    [scrobbler unregisterObserver];
}

- (void)scrobbleFailed:(NSNotification *)notification {
    if (![[CredentialStore sharedStore] isNotificationsEnabled]) return;
    NSDictionary *info = notification.userInfo;
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = @"Scrobble failed";
    content.body = [NSString stringWithFormat:@"%@ - %@",
        info[@"artist"] ?: @"Unknown Artist",
        info[@"track"] ?: @"Unknown Track"];
    content.categoryIdentifier = @"SCROBBLE_FAILED";
    content.userInfo = info;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString]
                                                                          content:content
                                                                          trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:nil];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
    NSDictionary *info = response.notification.request.content.userInfo;
    if ([response.actionIdentifier isEqualToString:@"COPY_REASON"]) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:info[@"reason"] ?: @"" forType:NSPasteboardTypeString];
    } else if ([response.actionIdentifier isEqualToString:@"RETRY"]) {
        [scrobbler scrobbleTrack:info[@"track"]
                      withArtist:info[@"artist"]
                           album:info[@"album"]
                     atTimestamp:info[@"timestamp"]];
    }
    completionHandler();
}

- (void)toggleEnabled:(id)sender {
    enabled = !enabled;
    [[CredentialStore sharedStore] setEnabled:enabled];
    _enabledItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;

    if (enabled) {
        updatePrefs();
    } else {
        [scrobbler unregisterObserver];
    }
    [self updateMenuItems];
}

- (void)toggleLaunchAtLogin:(id)sender {
    if (@available(macOS 13.0, *)) {
        NSError *error = nil;
        if (SMAppService.mainAppService.status == SMAppServiceStatusEnabled) {
            [SMAppService.mainAppService unregisterAndReturnError:&error];
        } else {
            [SMAppService.mainAppService registerAndReturnError:&error];
        }
        if (error) NSLog(@"[Scrubble] Launch at login error: %@", error);
    } else {
        setLaunchAgentEnabled(!isLaunchAgentInstalled());
    }
    _launchAtLoginItem.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)openLibrary:(id)sender {
    NSString *username = [[CredentialStore sharedStore] username];
    NSString *url = (username.length > 0)
        ? [NSString stringWithFormat:@"https://www.last.fm/user/%@/library", username]
        : @"https://www.last.fm/";
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
}

- (void)toggleNotifications:(id)sender {
    BOOL current = [[CredentialStore sharedStore] isNotificationsEnabled];
    [[CredentialStore sharedStore] setNotificationsEnabled:!current];
    _notificationsItem.state = !current ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)openSettings:(id)sender {
    if (!_settingsWindow) {
        _settingsWindow = [[ScrubbleMacSettings alloc] init];
        __weak typeof(self) weakSelf = self;
        _settingsWindow.onSettingsChanged = ^{
            updatePrefs();
            [weakSelf updateMenuItems];
        };
    }
    [_settingsWindow showWindow];
}

- (void)quitApp:(id)sender {
    [[NSApplication sharedApplication] terminate:nil];
}

- (void)menuWillOpen:(NSMenu *)menu {
    [self updateMenuItems];
    _launchAtLoginItem.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
}

@end

void setupMainMenu(void) {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"Quit Scrubble" action:@selector(terminate:) keyEquivalent:@"q"];
    [appMenuItem setSubmenu:appMenu];

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenuItem setSubmenu:editMenu];

    [NSApp setMainMenu:mainMenu];
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        NSLog(@"[Scrubble] Scrubble macOS started!");

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        setupMainMenu();

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        (CFNotificationCallback)updatePrefs,
                                        CFSTR("fr.rootfs.scrubbleprefs-updated"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        updatePrefs();
        [[ScrubbleMenuBarController sharedController] setupMenuBar];
        [app run];
    }
    return 0;
}

#else

static void answerPing(void) {
	static int token = NOTIFY_TOKEN_INVALID;
	if (token == NOTIFY_TOKEN_INVALID) notify_register_check(DAEMON_PONG_NOTIFICATION, &token);
	notify_set_state(token, enabled ? DAEMON_STATE_SCROBBLING : DAEMON_STATE_IDLE);
	notify_post(DAEMON_PONG_NOTIFICATION);
}

#define LAUNCHCTL_PATH "/usr/bin/launchctl"
#define DAEMON_PLIST_PATH "/Library/LaunchDaemons/fr.rootfs.scrubble.plist"
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1

extern char **environ;
int posix_spawnattr_set_persona_np(const posix_spawnattr_t *__restrict, uid_t, uint32_t);
int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t *__restrict, uid_t);
int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t *__restrict, uid_t);

static int launchctl(const char *verb) {
	posix_spawnattr_t attr;
	posix_spawnattr_init(&attr);
	posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
	posix_spawnattr_set_persona_uid_np(&attr, 0);
	posix_spawnattr_set_persona_gid_np(&attr, 0);

	const char *path = JBROOT(LAUNCHCTL_PATH);
	char *const args[] = { (char *)path, (char *)verb, (char *)JBROOT(DAEMON_PLIST_PATH), NULL };

	pid_t pid;
	int err = posix_spawn(&pid, path, NULL, &attr, args, environ);
	posix_spawnattr_destroy(&attr);
	if (err) {
		fprintf(stderr, "Scrubble: cannot run %s: %s\n", path, strerror(err));
		return -1;
	}
	int status = 0;
	if (waitpid(pid, &status, 0) < 0) return -1;
	return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static int manageDaemon(const char *action) {
	if (!strcmp(action, "start")) return launchctl("load") != 0;
	if (!strcmp(action, "stop")) return launchctl("unload") != 0;
	if (!strcmp(action, "restart")) {
		launchctl("unload");
		return launchctl("load") != 0;
	}
	fprintf(stderr, "usage: Scrubble [start|stop|restart]\n");
	return 2;
}

int main(int argc, char *argv[], char *envp[]) {
	if (argc > 1) return manageDaemon(argv[1]);

	@autoreleasepool {
		NSLog(@"[Scrubble] Scrubble started!");

		mediaRemoteAvailable = SCRMediaRemoteSymbolsAvailable();
		if (!mediaRemoteAvailable) NSLog(@"[Scrubble] MediaRemote symbols missing — scrobbling disabled");

		CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
		CFNotificationCenterAddObserver(darwin, NULL, (CFNotificationCallback)updatePrefs, CFSTR(PREFS_UPDATED_NOTIFICATION), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
		CFNotificationCenterAddObserver(darwin, NULL, (CFNotificationCallback)answerPing, CFSTR(DAEMON_PING_NOTIFICATION), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
		updatePrefs();
		CFRunLoopRun();
		return 0;
	}
}

#endif
