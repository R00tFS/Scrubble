#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#endif
#import "Scrobbler.h"
#import "CredentialStore.h"
#import "ScrubbleUtils.h"
#import "MetadataFilter.h"

#define TRACK_CHANGE_DEBOUNCE 1.0
#define TRACK_INFO_DELAY 5.0
#define MIN_SCROBBLE_DURATION 30.0
#define REPEAT_DETECTION_SLACK 5.0
#define ADAPTER_SNAPSHOT_WINDOW 1.5

#if !TARGET_OS_OSX
typedef void (*MRUnregisterFn)(void);
static MRUnregisterFn SCRGetUnregisterFn(void) {
	static MRUnregisterFn fn = NULL;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		fn = (MRUnregisterFn)dlsym(RTLD_DEFAULT, "MRMediaRemoteUnregisterForNowPlayingNotifications");
	});
	return fn;
}
#endif

BOOL SCRMediaRemoteSymbolsAvailable(void) {
#if TARGET_OS_OSX
	return YES;
#else
	return dlsym(RTLD_DEFAULT, "MRMediaRemoteGetNowPlayingInfo")
		&& dlsym(RTLD_DEFAULT, "MRMediaRemoteRegisterForNowPlayingNotifications");
#endif
}

static NSString *ScrobblerTrackKey(NSString *track, NSString *artist, NSString *album) {
	return [NSString stringWithFormat:@"%@\x1f%@\x1f%@", track, artist, album];
}

static void ScrobblerFilterMetadata(NSString *rawTrack, NSString *rawArtist, NSString *rawAlbum,
                                    NSString **track, NSString **artist, NSString **album) {
	*track = rawTrack;
	*artist = rawArtist;
	*album = rawAlbum;
	if ([[CredentialStore sharedStore] isMetadataFilterEnabled]) {
		MetadataFilter *filter = [MetadataFilter defaultFilter];
		*track = [filter filterTrack:rawTrack];
		*artist = [filter filterArtist:rawArtist];
		*album = [filter filterAlbum:rawAlbum];
	}
}

#if TARGET_OS_OSX
#define SCR_PERL_PATH @"/usr/bin/perl"

static NSString *ScrobblerAdapterScriptPath(void) {
	return [[NSBundle mainBundle] pathForResource:@"mediaremote-adapter" ofType:@"pl"];
}

static NSString *ScrobblerAdapterFrameworkPath(void) {
	return [[NSBundle mainBundle] pathForResource:@"MediaRemoteAdapter" ofType:@"framework"];
}

static NSDate *ScrobblerParseAdapterTimestamp(id value) {
	if (![value isKindOfClass:NSString.class]) return nil;
	static NSISO8601DateFormatter *formatter;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ formatter = [NSISO8601DateFormatter new]; });
	return [formatter dateFromString:value];
}
#endif

@implementation Scrobbler {
	NSString *_lastScrobbledTrack;
	NSString *_lastScrobbledArtist;
	NSString *_currentTrack;
	NSString *_currentArtist;
	dispatch_block_t _pendingScrobbleBlock;
	dispatch_block_t _pendingCheckBlock;
	NSString *_activeKey;
	NSString *_activeTrack;
	NSString *_activeArtist;
	NSString *_activeAlbum;
	NSTimeInterval _activeDuration;
	BOOL _activeScrobbleable;
	BOOL _activeScrobbled;
	NSDate *_activeStartDate;
	NSDate *_playingSince;
	NSTimeInterval _playedBeforePause;
#if TARGET_OS_OSX
	NSTask *_adapterTestTask;
	NSTask *_adapterTask;
	NSFileHandle *_adapterStdout;
	NSMutableData *_adapterBuffer;
	NSUInteger _adapterGeneration;
	BOOL _adapterRetriedOnce;
	NSDate *_adapterStreamStartedAt;
	NSString *_adapterLastBundleID;
	NSString *_adapterLastTitle;
	NSString *_adapterLastArtist;
	NSString *_adapterLastAlbum;
	NSTimeInterval _adapterLastDuration;
#endif
}

- (void)requestLastfm:(NSMutableDictionary *)params completionHandler:(void(^)(NSData *, NSHTTPURLResponse *, NSError *))completionHandler {
	params[@"sk"] = self.token;
	params[@"api_key"] = self.apiKey;

	NSMutableString *sigRaw = [NSMutableString new];
	for (NSString *key in [params.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
		[sigRaw appendFormat:@"%@%@", key, params[key]];
	}
	[sigRaw appendString:self.apiSecret];

	NSString *payload = [NSString stringWithFormat:@"%@&api_sig=%@", ScrubbleQueryString(params), ScrubbleMD5(sigRaw)];

	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LASTFM_API_URL]];
	request.HTTPMethod = @"POST";
	[request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
	request.HTTPBody = [payload dataUsingEncoding:NSUTF8StringEncoding];

	[[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
		if (resp.statusCode == 403) {
			[self tokenExpired];
			return;
		}
		if (resp.statusCode != 200) {
			NSLog(@"[Scrubble] Error: %ld - %@", (long)resp.statusCode, [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
		}
		if (completionHandler) completionHandler(data, resp, error);
	}] resume];
}

#if TARGET_OS_OSX
- (void)postNotification:(NSNotificationName)name track:(NSString *)track artist:(NSString *)artist album:(NSString *)album {
	dispatch_async(dispatch_get_main_queue(), ^{
		[[NSNotificationCenter defaultCenter] postNotificationName:name
			object:self
			userInfo:@{@"track": track ?: @"", @"artist": artist ?: @"", @"album": album ?: @""}];
	});
}
#endif

- (void)updateNowPlaying:(NSString *)music withArtist:(NSString *)artist album:(NSString *)album {
	_currentTrack = music;
	_currentArtist = artist;

	NSMutableDictionary *params = [@{
		@"track": music,
		@"artist": artist,
		@"album": album,
		@"method": @"track.updateNowPlaying"
	} mutableCopy];

	[self requestLastfm:params completionHandler:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
		if (response.statusCode != 200) return;
		NSLog(@"[Scrubble] Updated now playing: %@", music);
#if TARGET_OS_OSX
		[self postNotification:ScrubbleNowPlayingChangedNotification track:music artist:artist album:album];
#endif
	}];
}

static NSString *ScrubbleScrobbleRejectionReason(NSData *data) {
	NSString *body = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
	if (body.length == 0) return @"Empty response from Last.fm";

	NSRegularExpression *ignoredRe = [NSRegularExpression regularExpressionWithPattern:@"ignoredMessage code=\"(\\d+)\""
		options:0 error:nil];
	NSTextCheckingResult *ignoredMatch = [ignoredRe firstMatchInString:body options:0 range:NSMakeRange(0, body.length)];
	if (!ignoredMatch) return [NSString stringWithFormat:@"Unrecognized response from Last.fm: %@", body];

	NSString *code = [body substringWithRange:[ignoredMatch rangeAtIndex:1]];
	if (![code isEqualToString:@"0"]) {
		NSDictionary *reasons = @{
			@"1": @"Artist is on your Last.fm ignore list",
			@"2": @"Track is on your Last.fm ignore list",
			@"3": @"Timestamp was too old",
			@"4": @"Timestamp was too far in the future",
			@"5": @"Daily scrobble limit exceeded",
		};
		return reasons[code] ?: [NSString stringWithFormat:@"Ignored by Last.fm (code %@)", code];
	}

	NSRegularExpression *acceptedRe = [NSRegularExpression regularExpressionWithPattern:@"accepted=\"(\\d+)\""
		options:0 error:nil];
	NSTextCheckingResult *acceptedMatch = [acceptedRe firstMatchInString:body options:0 range:NSMakeRange(0, body.length)];
	BOOL accepted = acceptedMatch && ![[body substringWithRange:[acceptedMatch rangeAtIndex:1]] isEqualToString:@"0"];
	if (!accepted) return [NSString stringWithFormat:@"Unrecognized response from Last.fm: %@", body];

	return nil;
}

- (void)scrobbleTrack:(NSString *)music withArtist:(NSString *)artist album:(NSString *)album atTimestamp:(NSString *)timestamp {
	NSMutableDictionary *params = [@{
		@"track[0]": music,
		@"artist[0]": artist,
		@"album[0]": album,
		@"timestamp[0]": timestamp,
		@"method": @"track.scrobble"
	} mutableCopy];

	[self requestLastfm:params completionHandler:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
		NSString *reason = response.statusCode == 200 && !error
			? ScrubbleScrobbleRejectionReason(data)
			: (error ? error.localizedDescription
				: [NSString stringWithFormat:@"HTTP %ld %@", (long)response.statusCode, [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @""]);

		if (!reason) {
			NSLog(@"[Scrubble] Scrobbled: %@", music);
			self->_lastScrobbledTrack = music;
			self->_lastScrobbledArtist = artist;
#if TARGET_OS_OSX
			[self postNotification:ScrubbleTrackScrobbledNotification track:music artist:artist album:album];
#endif
			return;
		}
		NSLog(@"[Scrubble] Scrobble failed: %@ - %@ (%@)", artist, music, reason);
#if TARGET_OS_OSX
		dispatch_async(dispatch_get_main_queue(), ^{
			[[NSNotificationCenter defaultCenter] postNotificationName:ScrubbleScrobbleFailedNotification
				object:self
				userInfo:@{
					@"track": music ?: @"", @"artist": artist ?: @"",
					@"album": album ?: @"", @"timestamp": timestamp ?: @"",
					@"reason": reason ?: @""
				}];
		});
#endif
	}];
}

- (BOOL)hasStoredPassword {
#if TARGET_OS_OSX
	return [[CredentialStore sharedStore] hasPassword];
#else
	return self.password.length > 0;
#endif
}

- (NSString *)storedPassword {
#if TARGET_OS_OSX
	return [[CredentialStore sharedStore] password];
#else
	return self.password;
#endif
}

- (void)tokenExpired {
	self.loggedIn = NO;
	self.token = nil;
	[[CredentialStore sharedStore] deleteToken];

	if ([self hasStoredPassword]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			NSLog(@"[Scrubble] Reloading token via mobile session");
			[self loadToken];
		});
	} else {
		NSLog(@"[Scrubble] Token expired — please re-authorize via settings");
	}
}

- (void)loadToken {
	NSString *storedToken = [[CredentialStore sharedStore] token];
	if (storedToken) {
		self.token = storedToken;
		self.loggedIn = YES;
		[self registerObserver];
		NSLog(@"[Scrubble] Found token in keychain");
		return;
	}

	NSString *password = [self storedPassword];
	if (password.length == 0) {
		NSLog(@"[Scrubble] No token and no password — authorize via settings");
		return;
	}

	NSLog(@"[Scrubble] Authenticating with last.fm via mobile session...");
	NSString *sigContent = [NSString stringWithFormat:@"api_key%@method%@password%@username%@%@",
		self.apiKey, @"auth.getMobileSession", password, self.username, self.apiSecret];

	NSDictionary *queryParams = @{
		@"method": @"auth.getMobileSession",
		@"username": self.username,
		@"password": password,
		@"api_key": self.apiKey,
		@"api_sig": ScrubbleMD5(sigContent),
		@"format": @"json"
	};

	NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LASTFM_API_URL]];
	req.HTTPMethod = @"POST";
	[req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
	req.HTTPBody = [ScrubbleQueryString(queryParams) dataUsingEncoding:NSUTF8StringEncoding];

	[[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
		if (resp.statusCode != 200) {
			NSLog(@"[Scrubble] Failed to login");
			return;
		}
		NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
		self.token = dict[@"session"][@"key"];
		self.loggedIn = YES;
		[[CredentialStore sharedStore] setToken:self.token];
		[self registerObserver];
	}] resume];
}

#if !TARGET_OS_OSX
- (void)getCurrentlyPlayingMusicWithcompletionHandler:(void(^)(NSString *, NSString *, NSString *, NSDate *playbackStart, NSNumber *duration, NSNumber *elapsedNow))completionHandler {
	MRMediaRemoteGetNowPlayingInfo(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
		if (!info) return;
		NSDictionary *dict = (__bridge NSDictionary *)info;
		NSString *music = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoTitle];
		NSString *artist = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoArtist];
		NSString *album = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoAlbum];
		NSDate *timestamp = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoTimestamp];
		id durationValue = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoDuration];
		id elapsedValue = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoElapsedTime];
		id rateValue = dict[(__bridge NSString *)kMRMediaRemoteNowPlayingInfoPlaybackRate];

		if (!music || !artist || !album) return;

		NSNumber *duration = [durationValue isKindOfClass:[NSNumber class]] ? durationValue :
			[durationValue isKindOfClass:[NSString class]] ? @([durationValue doubleValue]) : nil;

		NSNumber *elapsedNow = nil;
		NSDate *playbackStart = timestamp;
		if ([elapsedValue isKindOfClass:[NSNumber class]] && [timestamp isKindOfClass:[NSDate class]]) {
			double elapsed = [elapsedValue doubleValue];
			BOOL advancing = [rateValue isKindOfClass:[NSNumber class]] ? [rateValue doubleValue] > 0 : YES;
			elapsedNow = @(advancing ? elapsed + MAX(0, -[timestamp timeIntervalSinceNow]) : elapsed);
			playbackStart = [timestamp dateByAddingTimeInterval:-elapsed];
		}

		completionHandler(music, artist, album, playbackStart, duration, elapsedNow);
	});
}
#endif

- (void)removeNotificationObservers {
#if !TARGET_OS_OSX
	[[NSNotificationCenter defaultCenter] removeObserver:self
		name:(__bridge NSNotificationName)kMRMediaRemoteNowPlayingInfoDidChangeNotification
		object:nil];
#endif
}

- (void)registerObserver {
	if (![NSThread isMainThread]) {
		__weak typeof(self) weakSelf = self;
		dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf registerObserver]; });
		return;
	}

	[self removeNotificationObservers];
#if TARGET_OS_OSX
	[self stopExternalAdapter];
	[self startExternalAdapterWithCompletion:^(BOOL started) {
		if (started) return;
		NSLog(@"[Scrubble] Now-playing adapter unavailable — scrobbling is disabled until it's built. "
			  @"Run 'git submodule update --init && make -f Makefile.macos adapter', then re-enable scrobbling.");
	}];
#else
	[self registerMediaRemoteObserver];
#endif
}

#if !TARGET_OS_OSX
- (void)registerMediaRemoteObserver {
	[[NSNotificationCenter defaultCenter] addObserver:self
		selector:@selector(musicDidChange:)
		name:(__bridge NSNotificationName)kMRMediaRemoteNowPlayingInfoDidChangeNotification
		object:nil];
	MRMediaRemoteRegisterForNowPlayingNotifications(dispatch_get_main_queue());

	MRMediaRemoteGetNowPlayingApplicationIsPlaying(dispatch_get_main_queue(), ^(Boolean isPlaying) {
		if (!isPlaying) {
			NSLog(@"[Scrubble] Current track is paused, not updating now playing");
			return;
		}
		[self getCurrentlyPlayingMusicWithcompletionHandler:^(NSString *rawTrack, NSString *rawArtist, NSString *rawAlbum, NSDate *date, NSNumber *duration, NSNumber *elapsedNow) {
			BOOL scrobbleOnStartup = [[CredentialStore sharedStore] isScrobbleOnStartup] && date != nil;
			[self applyNowPlayingTrack:rawTrack artist:rawArtist album:rawAlbum duration:duration.doubleValue
				playing:YES playbackStart:date observedAt:[NSDate date] scrobbleable:scrobbleOnStartup];
		}];
	});
}
#endif

- (void)unregisterObserver {
	[self removeNotificationObservers];
#if TARGET_OS_OSX
	[self stopExternalAdapter];
#else
	MRUnregisterFn unreg = SCRGetUnregisterFn();
	if (unreg) unreg();
#endif
	[self cancelPendingCheck];
	[self cancelPendingScrobble];
	[self resetActiveTrack];
}

- (void)cancelPendingScrobble {
	if (!_pendingScrobbleBlock) return;
	dispatch_block_cancel(_pendingScrobbleBlock);
	_pendingScrobbleBlock = nil;
}

- (void)cancelPendingCheck {
	if (!_pendingCheckBlock) return;
	dispatch_block_cancel(_pendingCheckBlock);
	_pendingCheckBlock = nil;
}

- (void)resetActiveTrack {
	_activeKey = nil;
	_activeTrack = nil;
	_activeArtist = nil;
	_activeAlbum = nil;
	_activeDuration = 0;
	_activeScrobbleable = NO;
	_activeScrobbled = NO;
	_activeStartDate = nil;
	_playingSince = nil;
	_playedBeforePause = 0;
}

- (void)applyNowPlayingTrack:(NSString *)track artist:(NSString *)artist album:(NSString *)album
                    duration:(NSTimeInterval)duration playing:(BOOL)playing
               playbackStart:(NSDate *)playbackStart observedAt:(NSDate *)observedAt
                scrobbleable:(BOOL)scrobbleable {
	NSString *key = ScrobblerTrackKey(track, artist, album);
	if (![key isEqualToString:_activeKey]) {
		[self cancelPendingScrobble];
		[self resetActiveTrack];
		_activeKey = key;
		_activeTrack = track;
		_activeArtist = artist;
		_activeAlbum = album;
		_activeDuration = duration;
		_activeScrobbleable = scrobbleable;
	} else if (duration > 0 && duration != _activeDuration) {
		_activeDuration = duration;
	}

	if (playing && !_playingSince) {
		if (_activeStartDate) {
			_playingSince = observedAt;
		} else {
			_activeStartDate = playbackStart ?: observedAt;
			_playingSince = _activeStartDate;
			NSString *nowPlayingTrack, *nowPlayingArtist, *nowPlayingAlbum;
			ScrobblerFilterMetadata(track, artist, album, &nowPlayingTrack, &nowPlayingArtist, &nowPlayingAlbum);
			[self updateNowPlaying:nowPlayingTrack withArtist:nowPlayingArtist album:nowPlayingAlbum];
		}
	} else if (!playing && _playingSince) {
		_playedBeforePause += MAX(0, [observedAt timeIntervalSinceDate:_playingSince]);
		_playingSince = nil;
		[self cancelPendingScrobble];
	}

	if (_playingSince && _activeScrobbleable && !_activeScrobbled && !_pendingScrobbleBlock
		&& _activeDuration >= MIN_SCROBBLE_DURATION) {
		[self armScrobble];
	}
}

- (void)armScrobble {
	NSTimeInterval played = _playedBeforePause + MAX(0, [[NSDate date] timeIntervalSinceDate:_playingSince]);
	NSTimeInterval delay = MAX(0, _activeDuration * self.scrobbleAfter - played);
	NSString *key = _activeKey;
	NSString *track = _activeTrack, *artist = _activeArtist, *album = _activeAlbum;
	NSDate *startDate = _activeStartDate;

	__weak typeof(self) weakSelf = self;
	dispatch_block_t scrobbleBlock = dispatch_block_create(0, ^{
		Scrobbler *s = weakSelf;
		if (!s) return;
		s->_pendingScrobbleBlock = nil;
		[s confirmTrackIsPlaying:key completion:^(BOOL isPlaying) {
			if (!isPlaying || s->_activeScrobbled || ![key isEqualToString:s->_activeKey]) {
				NSLog(@"[Scrubble] Playback paused or changed, dropping scrobble for '%@'", track);
				return;
			}
			s->_activeScrobbled = YES;
			NSString *filteredTrack, *filteredArtist, *filteredAlbum;
			ScrobblerFilterMetadata(track, artist, album, &filteredTrack, &filteredArtist, &filteredAlbum);
			[s scrobbleTrack:filteredTrack withArtist:filteredArtist album:filteredAlbum
				atTimestamp:[NSString stringWithFormat:@"%ld", (long)startDate.timeIntervalSince1970]];
		}];
	});
	_pendingScrobbleBlock = scrobbleBlock;
	NSLog(@"[Scrubble] Will scrobble '%@' in %.0f seconds", track, delay);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), scrobbleBlock);
}

- (void)confirmTrackIsPlaying:(NSString *)key completion:(void (^)(BOOL))completion {
#if TARGET_OS_OSX
	completion([key isEqualToString:_activeKey] && _playingSince != nil);
#else
	[self getCurrentlyPlayingMusicWithcompletionHandler:^(NSString *track, NSString *artist, NSString *album, NSDate *date, NSNumber *duration, NSNumber *elapsedNow) {
		if (![ScrobblerTrackKey(track, artist, album) isEqualToString:key]) {
			completion(NO);
			return;
		}
		MRMediaRemoteGetNowPlayingApplicationIsPlaying(dispatch_get_main_queue(), ^(Boolean isPlaying) {
			completion(isPlaying);
		});
	}];
#endif
}

#if !TARGET_OS_OSX
- (void)musicDidChange:(NSNotification *)notification {
	NSDictionary *userInfo = notification.userInfo;
	NSString *originatingNotification = userInfo[@"_MROriginatingNotification"];
	if (![originatingNotification isEqualToString:@"_kMRNowPlayingPlaybackQueueChangedNotification"]
		&& ![originatingNotification isEqualToString:@"_MRPlayerPlaybackQueueContentItemsChangedNotification"]) return;

	id client = userInfo[@"kMRNowPlayingClientUserInfoKey"];
	NSString *appBID = [client respondsToSelector:@selector(bundleIdentifier)] ? [client bundleIdentifier] : nil;
	if (self.selectedApps && ![self.selectedApps containsObject:appBID]) return;

	[self cancelPendingCheck];
	__weak typeof(self) weakSelf = self;
	dispatch_block_t checkBlock = dispatch_block_create(0, ^{
		Scrobbler *s = weakSelf;
		if (!s) return;
		s->_pendingCheckBlock = nil;
		[s readNowPlayingAfterChange];
	});
	_pendingCheckBlock = checkBlock;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(TRACK_INFO_DELAY * NSEC_PER_SEC)), dispatch_get_main_queue(), checkBlock);
}

- (void)readNowPlayingAfterChange {
	MRMediaRemoteGetNowPlayingApplicationIsPlaying(dispatch_get_main_queue(), ^(Boolean isPlaying) {
		if (!isPlaying) {
			NSLog(@"[Scrubble] Track-change notification but nothing is playing, ignoring");
			return;
		}
		NSDate *observedAt = [NSDate date];
		[self getCurrentlyPlayingMusicWithcompletionHandler:^(NSString *track, NSString *artist, NSString *album, NSDate *date, NSNumber *duration, NSNumber *elapsedNow) {
			if (elapsedNow && [ScrobblerTrackKey(track, artist, album) isEqualToString:self->_activeKey]) {
				NSTimeInterval trackedPlayed = self->_playedBeforePause + (self->_playingSince ? MAX(0, -[self->_playingSince timeIntervalSinceNow]) : 0);
				if (elapsedNow.doubleValue + REPEAT_DETECTION_SLACK < trackedPlayed) {
					NSLog(@"[Scrubble] '%@' restarted, tracking it as a new play", track);
					[self cancelPendingScrobble];
					[self resetActiveTrack];
				}
			}
			[self applyNowPlayingTrack:track artist:artist album:album duration:duration.doubleValue
				playing:YES playbackStart:date observedAt:observedAt scrobbleable:YES];
		}];
	});
}
#endif

#if TARGET_OS_OSX
- (void)startExternalAdapterWithCompletion:(void (^)(BOOL started))completion {
	_adapterRetriedOnce = NO;

	NSString *scriptPath = ScrobblerAdapterScriptPath();
	NSString *frameworkPath = ScrobblerAdapterFrameworkPath();
	if (!scriptPath || !frameworkPath) {
		completion(NO);
		return;
	}

	NSUInteger generation = _adapterGeneration;
	NSTask *testTask = [NSTask new];
	testTask.executableURL = [NSURL fileURLWithPath:SCR_PERL_PATH];
	testTask.arguments = @[scriptPath, frameworkPath, @"test"];
	testTask.standardOutput = [NSFileHandle fileHandleWithNullDevice];
	testTask.standardError = [NSFileHandle fileHandleWithNullDevice];
	_adapterTestTask = testTask;

	__weak typeof(self) weakSelf = self;
	testTask.terminationHandler = ^(NSTask *task) {
		dispatch_async(dispatch_get_main_queue(), ^{
			Scrobbler *s = weakSelf;
			if (!s || generation != s->_adapterGeneration) return;
			if (s->_adapterTestTask == task) s->_adapterTestTask = nil;
			if (task.terminationStatus != 0) {
				NSLog(@"[Scrubble] Now-playing adapter self-test failed (exit %d)", task.terminationStatus);
				completion(NO);
				return;
			}
			[s startAdapterStreamWithScriptPath:scriptPath frameworkPath:frameworkPath generation:generation];
			completion(YES);
		});
	};

	NSError *error = nil;
	if (![testTask launchAndReturnError:&error]) {
		NSLog(@"[Scrubble] Could not run the now-playing adapter self-test: %@", error);
		_adapterTestTask = nil;
		completion(NO);
	}
}

- (void)startAdapterStreamWithScriptPath:(NSString *)scriptPath frameworkPath:(NSString *)frameworkPath
                               generation:(NSUInteger)generation {
	NSTask *task = [NSTask new];
	task.executableURL = [NSURL fileURLWithPath:SCR_PERL_PATH];
	task.arguments = @[scriptPath, frameworkPath, @"stream", @"--no-diff", @"--debounce=250"];

	NSPipe *pipe = [NSPipe pipe];
	task.standardOutput = pipe;
	task.standardError = [NSFileHandle fileHandleWithNullDevice];

	_adapterBuffer = [NSMutableData data];
	_adapterTask = task;
	_adapterStdout = pipe.fileHandleForReading;
	_adapterStreamStartedAt = [NSDate date];
	_adapterLastBundleID = nil;
	_adapterLastTitle = nil;
	_adapterLastArtist = nil;
	_adapterLastAlbum = nil;
	_adapterLastDuration = 0;

	__weak typeof(self) weakSelf = self;
	_adapterStdout.readabilityHandler = ^(NSFileHandle *handle) {
		NSData *data = handle.availableData;
		dispatch_async(dispatch_get_main_queue(), ^{
			Scrobbler *s = weakSelf;
			if (!s || generation != s->_adapterGeneration) return;
			if (data.length == 0) {
				[s adapterStreamDidEndForTask:task generation:generation scriptPath:scriptPath frameworkPath:frameworkPath];
				return;
			}
			[s handleAdapterOutput:data];
		});
	};
	task.terminationHandler = ^(NSTask *t) {
		dispatch_async(dispatch_get_main_queue(), ^{
			Scrobbler *s = weakSelf;
			if (!s || generation != s->_adapterGeneration) return;
			[s adapterStreamDidEndForTask:t generation:generation scriptPath:scriptPath frameworkPath:frameworkPath];
		});
	};

	NSError *error = nil;
	if (![task launchAndReturnError:&error]) {
		NSLog(@"[Scrubble] Could not start the now-playing adapter: %@", error);
		[self adapterStreamDidEndForTask:task generation:generation scriptPath:scriptPath frameworkPath:frameworkPath];
		return;
	}
	NSLog(@"[Scrubble] Reading now playing via the vendored adapter");
}

- (void)adapterStreamDidEndForTask:(NSTask *)task generation:(NSUInteger)generation
                         scriptPath:(NSString *)scriptPath frameworkPath:(NSString *)frameworkPath {
	if (generation != _adapterGeneration) return;
	if (_adapterTask != task) return;
	[self clearAdapterStreamState];

	if (!_adapterRetriedOnce) {
		_adapterRetriedOnce = YES;
		NSLog(@"[Scrubble] Now-playing adapter stopped unexpectedly; retrying once in 5 seconds");
		__weak typeof(self) weakSelf = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			Scrobbler *s = weakSelf;
			if (!s || generation != s->_adapterGeneration) return;
			[s startAdapterStreamWithScriptPath:scriptPath frameworkPath:frameworkPath generation:generation];
		});
		return;
	}
	NSLog(@"[Scrubble] Now-playing adapter keeps exiting — scrobbling is disabled. Re-enable scrobbling "
		  @"or restart Scrubble once it's working again.");
}

- (void)stopExternalAdapter {
	_adapterGeneration++;

	if (_adapterTestTask) {
		NSTask *test = _adapterTestTask;
		test.terminationHandler = nil;
		_adapterTestTask = nil;
		if (test.isRunning) [test terminate];
	}

	if (!_adapterTask) return;
	NSTask *task = _adapterTask;
	task.terminationHandler = nil;
	[self clearAdapterStreamState];
	if (task.isRunning) [task terminate];
}

- (void)clearAdapterStreamState {
	_adapterStdout.readabilityHandler = nil;
	_adapterStdout = nil;
	_adapterTask = nil;
	_adapterBuffer = nil;
	_adapterStreamStartedAt = nil;
}

- (void)handleAdapterOutput:(NSData *)data {
	if (!_adapterBuffer) _adapterBuffer = [NSMutableData data];
	[_adapterBuffer appendData:data];
	NSData *newline = [NSData dataWithBytes:"\n" length:1];
	NSRange range;
	while ((range = [_adapterBuffer rangeOfData:newline options:0
	                                       range:NSMakeRange(0, _adapterBuffer.length)]).location != NSNotFound) {
		NSData *lineData = [_adapterBuffer subdataWithRange:NSMakeRange(0, range.location)];
		[_adapterBuffer replaceBytesInRange:NSMakeRange(0, range.location + 1) withBytes:NULL length:0];
		[self processAdapterLine:lineData];
	}
}

- (void)processAdapterLine:(NSData *)lineData {
	if (lineData.length == 0) return;
	id obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
	if (![obj isKindOfClass:NSDictionary.class]) return;
	NSDictionary *event = obj;
	if (![event[@"type"] isEqual:@"data"]) return;
	NSDictionary *payload = event[@"payload"];
	if (![payload isKindOfClass:NSDictionary.class]) return;

	BOOL isStartupSnapshot = _adapterStreamStartedAt &&
		[[NSDate date] timeIntervalSinceDate:_adapterStreamStartedAt] < ADAPTER_SNAPSHOT_WINDOW;

	NSString *bundleID = payload[@"bundleIdentifier"];
	NSString *track = payload[@"title"];
	BOOL validPayload = [bundleID isKindOfClass:NSString.class] && [track isKindOfClass:NSString.class] && track.length > 0;

	NSString *artist = @"", *album = @"";
	NSTimeInterval duration = 0, rawElapsed = 0;
	BOOL hasElapsed = NO, playing = NO;
	NSDate *eventTimestamp = nil;

	if (validPayload) {
		if (self.selectedApps && ![self.selectedApps containsObject:bundleID]) return;

		BOOL sameAsLastLine = [bundleID isEqualToString:_adapterLastBundleID] && [track isEqualToString:_adapterLastTitle];
		artist = [payload[@"artist"] isKindOfClass:NSString.class] ? payload[@"artist"] : @"";
		album = [payload[@"album"] isKindOfClass:NSString.class] ? payload[@"album"] : @"";
		duration = [payload[@"duration"] isKindOfClass:NSNumber.class] ? [payload[@"duration"] doubleValue] : 0;
		hasElapsed = [payload[@"elapsedTime"] isKindOfClass:NSNumber.class];
		rawElapsed = hasElapsed ? [payload[@"elapsedTime"] doubleValue] : 0;
		eventTimestamp = ScrobblerParseAdapterTimestamp(payload[@"timestamp"]);
		playing = [payload[@"playing"] boolValue];

		if (sameAsLastLine) {
			if (artist.length == 0) artist = _adapterLastArtist ?: @"";
			if (album.length == 0) album = _adapterLastAlbum ?: @"";
			if (duration <= 0) duration = _adapterLastDuration;
		}
		_adapterLastBundleID = bundleID;
		_adapterLastTitle = track;
		if (artist.length) _adapterLastArtist = artist;
		if (album.length) _adapterLastAlbum = album;
		if (duration > 0) _adapterLastDuration = duration;
	} else {
		if (!_playingSince || !_activeTrack) return;
		track = _activeTrack;
		artist = _activeArtist;
		album = _activeAlbum;
		duration = _activeDuration;
		playing = NO;
	}

	NSDate *observedAt = [NSDate date];
	NSDate *effectiveTimestamp = eventTimestamp ?: observedAt;
	NSDate *playbackStart = hasElapsed ? [effectiveTimestamp dateByAddingTimeInterval:-rawElapsed] : observedAt;
	NSTimeInterval elapsedNow = (hasElapsed && playing)
		? rawElapsed + MAX(0, [observedAt timeIntervalSinceDate:effectiveTimestamp])
		: rawElapsed;

	BOOL scrobbleable = !isStartupSnapshot || [[CredentialStore sharedStore] isScrobbleOnStartup];

	NSString *key = ScrobblerTrackKey(track, artist, album);
	if (hasElapsed && [key isEqualToString:_activeKey] && _activeScrobbled) {
		NSTimeInterval trackedPlayed = _playedBeforePause + (_playingSince ? MAX(0, -[_playingSince timeIntervalSinceNow]) : 0);
		if (elapsedNow + REPEAT_DETECTION_SLACK < trackedPlayed) {
			[self cancelPendingScrobble];
			[self resetActiveTrack];
		}
	}

	[self cancelPendingCheck];
	__weak typeof(self) weakSelf = self;
	dispatch_block_t settleBlock = dispatch_block_create(0, ^{
		Scrobbler *s = weakSelf;
		if (!s) return;
		s->_pendingCheckBlock = nil;
		[s applyNowPlayingTrack:track artist:artist album:album duration:duration playing:playing
			playbackStart:playbackStart observedAt:observedAt scrobbleable:scrobbleable];
	});
	_pendingCheckBlock = settleBlock;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(TRACK_CHANGE_DEBOUNCE * NSEC_PER_SEC)), dispatch_get_main_queue(), settleBlock);
}
#endif

- (NSString *)lastScrobbledDisplayString {
	if (!_lastScrobbledTrack) return @"No tracks scrobbled yet";
	return [NSString stringWithFormat:@"%@ - %@", _lastScrobbledArtist ?: @"Unknown Artist", _lastScrobbledTrack];
}

- (NSString *)currentPlayingDisplayString {
	if (!_currentTrack) return @"Nothing playing";
	return [NSString stringWithFormat:@"%@ - %@", _currentArtist ?: @"Unknown Artist", _currentTrack];
}

@end
