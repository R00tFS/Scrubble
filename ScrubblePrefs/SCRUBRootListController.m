#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <notify.h>
#include <spawn.h>
#include <sys/wait.h>
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#import <roothide.h>
#define SCR_JBROOT(path) jbroot(path)
#else
#import <libroot.h>
#define SCR_JBROOT(path) JBROOT_PATH_NSSTRING(path)
#endif
#import "Preferences/PSSpecifier.h"
#import "SCRUBRootListController.h"
#import "ScrubbleUtils.h"
#import "Constants.h"

#define DAEMON_PING_TIMEOUT 1.0
#define DAEMON_START_GRACE 1.5

extern char **environ;

@implementation SCRUBRootListController

- (NSArray *)specifiers {
	if (!_specifiers) {
		_specifiers = [self loadSpecifiersFromPlistName:[self plistName] target:self];
		[self updateAuthorizationFooter];
	}

	return _specifiers;
}

- (NSString *)plistName {
	return @"Root";
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	if ([self updateAuthorizationFooter]) [self reloadSpecifiers];
	[self checkDaemonStatus];
}

- (NSString *)resolvedAPIKey {
	return ScrubbleResolvedCredential([[self prefs] objectForKey:@"apiKey"], LASTFM_API_KEY);
}

- (NSString *)resolvedAPISecret {
	return ScrubbleResolvedCredential([[self prefs] objectForKey:@"apiSecret"], LASTFM_API_SECRET);
}

- (BOOL)updateAuthorizationFooter {
	PSSpecifier *group = nil;
	for (PSSpecifier *spec in _specifiers) {
		if ([spec.identifier isEqualToString:@"authGroup"]) { group = spec; break; }
	}
	if (!group) return NO;

	NSString *text = ([self resolvedAPIKey].length && [self resolvedAPISecret].length)
		? @"Click Authorize first, then complete."
		: @"No API key/secret detected. Add them (or override them) in Manual login.";
	if ([[group propertyForKey:@"footerText"] isEqualToString:text]) return NO;

	[group setProperty:text forKey:@"footerText"];
	return YES;
}

- (void)open:(PSSpecifier *)btn {
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:[btn propertyForKey:@"url"]] options:@{} completionHandler:nil];
}

static void daemonPong(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
	SCRUBRootListController *controller = (__bridge SCRUBRootListController *)observer;
	dispatch_async(dispatch_get_main_queue(), ^{ [controller daemonDidPong]; });
}

- (NSString *)daemonStatus:(PSSpecifier *)sender {
	return _daemonStatus ?: @"Checking…";
}

- (void)daemonDidPong {
	if (!_pingPending) return;
	_pingPending = NO;
	int token = NOTIFY_TOKEN_INVALID;
	uint64_t state = 0;
	if (notify_register_check(DAEMON_PONG_NOTIFICATION, &token) == NOTIFY_STATUS_OK) {
		notify_get_state(token, &state);
		notify_cancel(token);
	}
	[self setDaemonRunning:YES status:state == DAEMON_STATE_SCROBBLING ? @"Running" : @"Running, scrobbling is off"];
}

- (void)setDaemonRunning:(BOOL)running status:(NSString *)status {
	_daemonRunning = running;
	_daemonStatus = status;
	PSSpecifier *toggle = [self specifierForID:@"daemonToggle"];
	toggle.name = running ? @"Stop Scrubble" : @"Start Scrubble";
	if (toggle) [self reloadSpecifier:toggle];
	PSSpecifier *statusSpec = [self specifierForID:@"daemonStatus"];
	if (statusSpec) [self reloadSpecifier:statusSpec];
}

- (void)checkDaemonStatus {
	CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
	if (!_observingPong) {
		CFNotificationCenterAddObserver(darwin, (__bridge const void *)self, daemonPong, CFSTR(DAEMON_PONG_NOTIFICATION), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
		_observingPong = YES;
	}
	_pingPending = YES;
	CFNotificationCenterPostNotification(darwin, CFSTR(DAEMON_PING_NOTIFICATION), NULL, NULL, YES);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(DAEMON_PING_TIMEOUT * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (!_pingPending) return;
		_pingPending = NO;
		[self setDaemonRunning:NO status:@"Stopped"];
	});
}

- (void)dealloc {
	if (_observingPong) CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, CFSTR(DAEMON_PONG_NOTIFICATION), NULL);
}

- (void)runManager:(NSString *)action {
	[self setDaemonRunning:_daemonRunning status:@"Working…"];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		const char *path = SCR_JBROOT(@"/usr/local/libexec/Scrubble").fileSystemRepresentation;
		char *const args[] = { (char *)path, (char *)action.UTF8String, NULL };
		pid_t pid;
		int status = 0;
		BOOL ok = posix_spawn(&pid, path, NULL, NULL, args, environ) == 0 && waitpid(pid, &status, 0) >= 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!ok) NSLog(@"[Scrubble] daemon %@ failed (status %d)", action, status);
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(DAEMON_START_GRACE * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self checkDaemonStatus]; });
		});
	});
}

- (void)toggleDaemon {
	[self runManager:_daemonRunning ? @"stop" : @"start"];
}

- (void)restartDaemon {
	[self runManager:@"restart"];
}

- (NSUserDefaults *)prefs {
    return [[NSUserDefaults alloc] initWithSuiteName:@"fr.rootfs.scrubbleprefs"];
}

- (void)authorizeWithLastfm {
    NSString *apiKey = [self resolvedAPIKey];
    NSString *apiSecret = [self resolvedAPISecret];

    if (!apiKey.length || !apiSecret.length) {
        [self showAlert:@"Error" message:@"No API key/secret detected. Add them in Manual login."];
        return;
    }

    NSString *sigContent = [NSString stringWithFormat:@"api_key%@methodauth.getToken%@", apiKey, apiSecret];

    NSDictionary *params = @{
        @"method": @"auth.getToken",
        @"api_key": apiKey,
        @"api_sig": ScrubbleMD5(sigContent),
        @"format": @"json"
    };

    NSMutableURLRequest *req = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:LASTFM_API_URL]];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setHTTPBody:[ScrubbleQueryString(params) dataUsingEncoding:NSUTF8StringEncoding]];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
            if (resp.statusCode != 200 || !data) {
                [self showAlert:@"Error" message:@"Failed to get token"];
                return;
            }

            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *token = dict[@"token"];
            if (!token) {
                [self showAlert:@"Error" message:dict[@"message"] ?: @"Failed to get token"];
                return;
            }

            [[self prefs] setObject:token forKey:@"pendingAuthToken"];
            [[self prefs] synchronize];

            NSString *authURL = [NSString stringWithFormat:@"https://www.last.fm/api/auth/?api_key=%@&token=%@", apiKey, token];
            [[UIApplication sharedApplication] openURL:[NSURL URLWithString:authURL] options:@{} completionHandler:nil];

            [self showAlert:@"Authorize" message:@"Authorize in browser, then come back and tap Complete Authorization"];
        });
    }] resume];
}

- (void)completeAuthorization {
    NSString *pendingToken = [[self prefs] objectForKey:@"pendingAuthToken"];
    if (!pendingToken) {
        [self showAlert:@"Error" message:@"No pending authorization. Tap 'Authorize with Last.fm' first."];
        return;
    }

    NSString *apiKey = [self resolvedAPIKey];
    NSString *apiSecret = [self resolvedAPISecret];
    if (!apiKey.length || !apiSecret.length) {
        [self showAlert:@"Error" message:@"No API key/secret detected. Add them in Manual login."];
        return;
    }

    NSString *sigContent = [NSString stringWithFormat:@"api_key%@methodauth.getSessiontoken%@%@", apiKey, pendingToken, apiSecret];

    NSDictionary *params = @{
        @"method": @"auth.getSession",
        @"api_key": apiKey,
        @"token": pendingToken,
        @"api_sig": ScrubbleMD5(sigContent),
        @"format": @"json"
    };

    NSMutableURLRequest *req = [[NSMutableURLRequest alloc] initWithURL:[NSURL URLWithString:LASTFM_API_URL]];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setHTTPBody:[ScrubbleQueryString(params) dataUsingEncoding:NSUTF8StringEncoding]];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
            if (resp.statusCode != 200 || !data) {
                [self showAlert:@"Error" message:@"Authorization failed"];
                return;
            }

            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSDictionary *session = dict[@"session"];
            if (!session) {
                [self showAlert:@"Error" message:dict[@"message"] ?: @"Authorization failed"];
                return;
            }

            NSString *sessionKey = session[@"key"];
            NSString *username = session[@"name"];

            NSUserDefaults *defaults = [self prefs];
            [defaults setObject:sessionKey forKey:@"token"];
            if (username) [defaults setObject:username forKey:@"username"];
            [defaults removeObjectForKey:@"pendingAuthToken"];
            [defaults synchronize];

            if (username) {
                PSSpecifier *usernameSpec = [self specifierForID:@"username"];
                if (usernameSpec) [self setPreferenceValue:username specifier:usernameSpec];
            }

            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFSTR("fr.rootfs.scrubbleprefs-updated"),
                                                 NULL, NULL, true);

            [self showAlert:@"Success" message:[NSString stringWithFormat:@"Authorized as %@!", username ?: @"unknown"]];
        });
    }] resume];
}

- (void)openLibrary {
    NSString *username = [[self prefs] stringForKey:@"username"];
    NSString *url = (username.length > 0)
        ? [NSString stringWithFormat:@"https://www.last.fm/user/%@/library", username]
        : @"https://www.last.fm/";
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:url] options:@{} completionHandler:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

-(void) testLogin {
    NSString *username = [self readPreferenceValue:[self specifierForID:@"username"]];
    NSString *password = [self readPreferenceValue:[self specifierForID:@"password"]];
    NSString *apiKey = [self resolvedAPIKey];
    NSString *apiSecret = [self resolvedAPISecret];

    if (!username.length || !password.length || !apiKey.length || !apiSecret.length) {
        [self showAlert:@"Error" message:@"Username, password, API key and API secret are all required."];
        return;
    }

    NSString *sigContent = [NSString stringWithFormat:@"api_key%@method%@password%@username%@%@", apiKey, @"auth.getMobileSession", password, username, apiSecret];
	NSString *sig = ScrubbleMD5(sigContent);

	NSString *query = ScrubbleQueryString(@{@"method": @"auth.getMobileSession", @"username": username, @"password": password, @"api_key": apiKey, @"api_sig": sig, @"format": @"json"});

	NSURL *url = [NSURL URLWithString:LASTFM_API_URL];

	NSMutableURLRequest *req = [[NSMutableURLRequest alloc] initWithURL:url];
	[req setHTTPMethod:@"POST"];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setHTTPBody:[query dataUsingEncoding:NSUTF8StringEncoding]];

	[[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
		NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
		BOOL success = [resp statusCode] == 200;

        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *controller = [UIAlertController alertControllerWithTitle:(success ? @"Login succeeded" : @"Login failed") message:(success ? nil : [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) preferredStyle:UIAlertControllerStyleAlert];
            UIAlertAction *action = [UIAlertAction actionWithTitle:@"Ok" style:UIAlertActionStyleDefault handler:nil];

            [controller addAction:action];
            [self presentViewController:controller animated:YES completion:nil];
        });

	}] resume];
}

@end

@implementation SCRUBManualLoginListController

- (NSString *)plistName {
	return @"ManualLogin";
}

@end
