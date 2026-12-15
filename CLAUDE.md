# Scrubble

Dual-platform (macOS / iOS jailbreak) Last.fm scrobbler. On iOS it monitors system-wide playback via the private **MediaRemote** framework directly; on macOS, where Apple withholds that data from third-party processes (15.4+), it runs the vendored **mediaremote-adapter** under `/usr/bin/perl` instead — the only now-playing source on macOS, required, no fallback. Submits scrobbles to Last.fm.

**Bundle ID:** `fr.rootfs.scrubble` | **Prefs Bundle ID:** `fr.rootfs.scrubbleprefs`

## Project structure

```
include/               Headers (shared between platforms)
  Constants.h          BUNDLE_ID, PREFS_BUNDLE_ID, LASTFM_API_URL defines
  Scrobbler.h          Core scrobbling engine interface
  CredentialStore.h    Singleton credential/preference storage
  MetadataFilter.h     Track/artist/album cleanup interface
  ScrubbleMacSettings.h  macOS settings window controller
  ScrubbleUtils.h      Shared static inline utilities (ScrubbleMD5, ScrubbleQueryString)
src/                   Implementation files
  main.m               Entry point (macOS menu bar app / iOS daemon)
  Scrobbler.m          Last.fm API + MediaRemote observer
  CredentialStore.m    Keychain + NSUserDefaults persistence (cached)
  MetadataFilter.m     Regex-based metadata cleanup (Remastered/Live/feat./etc.)
  ScrubbleMacSettings.m  macOS settings GUI (no XIB)
assets/                Icon source files (Scrubble.icns, StatusBarIcon.png, source PNGs)
ScrubblePrefs/         iOS preference bundle (PSListController)
  Resources/           icon.png{,@2x,@3x}, Root.plist, ManualLogin.plist, Info.plist
layout/                iOS LaunchDaemon plist + DEBIAN metadata
vendor/                Third-party submodule, macOS only, required (mediaremote-adapter, BSD-3-Clause)
Makefile               iOS build (Theos, iphone:clang:14.5:14.0)
Makefile.macos         macOS build (clang, app bundle)
entitlements.plist     iOS entitlements (no-sandbox, persona-mgmt, keychain, now-playing-read-access)
entitlements.macos.plist  macOS entitlements (keychain)
control                Debian package metadata
```

## Build

### macOS
```
git submodule add https://github.com/ungive/mediaremote-adapter.git vendor/mediaremote-adapter  # one-time
make -f Makefile.macos adapter # builds MediaRemoteAdapter.framework via cmake — required, one-time
make -f Makefile.macos        # -> build/macos/Scrubble.app (fails without the adapter built above)
make -f Makefile.macos run    # build + open
make -f Makefile.macos clean
```
Compiler: `clang -fobjc-arc -Wno-deprecated-declarations -Iinclude` — no Theos/MediaRemote.h dependency on macOS.
Frameworks: Cocoa, Security, ServiceManagement, UserNotifications.
Codesigned ad-hoc with `entitlements.macos.plist`. Icons copied from `assets/`, and the built adapter (framework + perl script + LICENSE) from `vendor/mediaremote-adapter/`, into `Contents/Resources/`.

### iOS (Theos)
```
make package    # builds .deb with Scrubble tool + ScrubblePrefs bundle
```
Target: `iphone:clang:14.5:14.0`. Installs to `/usr/local/libexec/Scrubble`.
Runs as LaunchDaemon (`KeepAlive`, `RunAtLoad`, user `mobile`).
Supports rootless jailbreaks (adjusts paths via PlistBuddy).
Supports roothide too: `make package THEOS_PACKAGE_SCHEME=roothide` with the roothide Theos fork (`iphoneos-arm64e`). `ScrubblePrefs` picks `<roothide.h>`/`jbroot()` under `THEOS_PACKAGE_SCHEME_ROOTHIDE` and `<libroot.h>` otherwise (`SCR_JBROOT` macro); `layout/DEBIAN/postinst`/`prerm` use an empty prefix on `iphoneos-arm64e` because roothide's patched `launchctl` rewrites the plist's jbroot path itself. roothide's Theos module (unlike rootless) adds no rpath, so `ScrubblePrefs/Makefile` adds `-rpath @loader_path/.jbroot/Library/Frameworks` for it, otherwise `@rpath/AltList.framework` doesn't resolve and the pane opens blank.
ScrubblePrefs bundle uses `-Iinclude -I../include` to resolve shared headers from the project root.
Dependencies: `preferenceloader`, `com.opa334.altlist`.

## Architecture

### Key classes

| Class | Role |
|-------|------|
| `Scrobbler` | Core engine, one now-playing source per platform: on macOS, the vendored `vendor/mediaremote-adapter` (required, every macOS version, covers every supported app — see `startExternalAdapterWithCompletion:`); on iOS, `kMRMediaRemoteNowPlayingInfoDidChangeNotification` with a 5s metadata-settle wait. Both feed `applyNowPlayingTrack:`, which debounces changes, keeps one scrobble pending, tracks play time across pauses, schedules at `scrobbleAfter` % of duration, and checks the track is still playing before submitting. Min 30s track duration. Token auto-refresh on HTTP 403 (mobile session only). |
| `CredentialStore` | Singleton. macOS: only the password is in Keychain; username, API key/secret and session token are in NSUserDefaults (old Keychain items migrate over on first read, then are deleted), so launch no longer touches the Keychain at all. The password is read lazily (`hasPassword` is an attributes-only lookup that never prompts; `password` only when Test Login or a mobile-session re-login needs it), and the Settings window leaves the field empty with a "Saved in Keychain" placeholder — Save only writes the password when the field is non-empty. iOS: NSUserDefaults (except token in Keychain). Caches NSUserDefaults instance. |
| `MetadataFilter` | Regex-driven cleanup applied to track/artist/album before scrobbling. Toggleable via `isMetadataFilterEnabled`. Strips "Remastered", "(Live)", "feat. X", reissue annotations, etc. |
| `ScrubbleMacSettings` | NSWindowController with programmatic UI (no XIB). 450 wide, 705 tall expanded / 460 collapsed. The API key/secret and password-auth fields sit under a "Manual login" disclosure (collapsed by default, auto-expanded when the key/secret are empty or Authorize is hit without them); toggling resizes the window (top views `NSViewMinYMargin`-anchored). OAuth desktop auth flow + mobile session fallback. Layout uses block helpers inside `setupWindow` (no auto-layout). |
| `ScrubbleMenuBarController` | macOS status bar menu (now playing, last scrobbled, open library, enable toggle, launch at login, show notifications, settings, quit). Posts `UNUserNotification` on scrobble success and on scrobble failure; failure notification carries `Retry` / `Copy reason` actions via `SCROBBLE_FAILED` category. |
| `SCRUBRootListController` | iOS PSListController for Settings.app integration (`Root.plist`). Its subclass `SCRUBManualLoginListController` (`ManualLogin.plist`, pushed from the "Manual login" row) holds username/password, the API key/secret override fields and "Test login". The Authorization footer (`authGroup`) reads "No API key/secret detected…" when neither source has a key/secret, else "Click Authorize first, then complete."; it is set in `-specifiers` and, after returning from Manual login, via `reloadSpecifiers` (never `reloadSpecifier:` on a group — it asserts in UITableView). |

### Shared utilities (`include/ScrubbleUtils.h`)
- `ScrubbleResolvedCredential(manual, builtin)` — trimmed manual override if non-empty, else the build-time default. iOS only: `LASTFM_API_KEY` / `LASTFM_API_SECRET` (`Constants.h`, default `@""`, overridable with `-D`) are the built-in values; the prefs `apiKey`/`apiSecret` (Manual login) win. Used by both the prefs pane and the daemon's `updatePrefs`. macOS still reads the Keychain only.
- `ScrubbleMD5(NSString *)` — MD5 hash for Last.fm API signatures
- `ScrubbleQueryString(NSDictionary *)` — URL query string builder
- Static inline functions, no extra .m file or Makefile changes needed

### MediaRemote symbol gates (iOS only — macOS never links or calls MediaRemote)
- `SCRMediaRemoteSymbolsAvailable()` (declared in `Scrobbler.h`) always returns `YES` on macOS (nothing to gate — see above). On iOS it's a `dlsym` probe of `MRMediaRemoteGetNowPlayingInfo` and `MRMediaRemoteRegisterForNowPlayingNotifications` at launch; if either is missing, `mediaRemoteAvailable` static in `main.m` is set to `NO` and `initScrobbler` becomes a no-op.
- `MRMediaRemoteUnregisterForNowPlayingNotifications` is loaded via `dlsym` at first call (also in `Scrobbler.m`, iOS only). If absent, the unregister path silently no-ops — Foundation-side observer is still removed.

### Platform conditional compilation
All files use `#if TARGET_OS_OSX` / `#else` extensively.

### Data flow
1. `registerObserver` picks the platform's one source: on macOS, the vendored adapter (`startExternalAdapterWithCompletion:` — runs `... test` under `/usr/bin/perl`; on failure/absence it just logs and leaves scrobbling off, no fallback); on iOS, MediaRemote (`registerMediaRemoteObserver`).
2. Adapter path: `mediaremote-adapter.pl stream --no-diff --debounce=250` emits one NDJSON line per change on stdout (read via `NSTask`/`NSPipe`, buffered and split on `\n` in `handleAdapterOutput:`). MediaRemote path: `kMRMediaRemoteNowPlayingInfoDidChangeNotification`, filtered by `_MROriginatingNotification` and app bundle ID.
3. Changes are trailing-debounced (250ms adapter-side + 1s ours; 5s on MediaRemote, which lags on metadata). Each new change restarts the wait, so only the last one is applied.
4. `applyNowPlayingTrack:` identifies the track by raw metadata, so `MetadataFilter` never changes identity. A new track cancels the pending scrobble and, if playing, sends `track.updateNowPlaying` with filtered metadata. On the MediaRemote path a repeat (same track again, or repeat-one) is detected in `readNowPlayingAfterChange` from the current position (`elapsedTime` + `playbackRate`, advanced from `timestamp`) being more than `REPEAT_DETECTION_SLACK` behind how much of the track Scrubble has tracked as played, which restarts tracking and re-arms the scrobble; iOS 26 posts `_MRPlayerPlaybackQueueContentItemsChangedNotification` for track changes rather than the old `_kMRNowPlayingPlaybackQueueChangedNotification`, and `musicDidChange:` accepts both. The adapter path detects a repeat via its `elapsedTime` field dropping below how much of the track Scrubble has itself tracked as played (`processAdapterLine:`), robust to long pauses since that tracked total already excludes paused wall-clock time.
5. Scrobble is armed for `duration * scrobbleAfter` minus play time so far, and only for tracks of at least 30 s. The Last.fm timestamp is when playback of the track began. On the adapter path, the first event off a freshly (re)started stream is the adapter's current-state snapshot, not a change, so it only arms a scrobble when "Scrobble current track on launch" is on.
6. When the armed scrobble fires, it checks the same track is still playing (tracked adapter state, or a MediaRemote query), then calls `track.scrobble` with filtered metadata.
7. Pausing cancels the armed scrobble and resuming re-arms it for the remaining time (adapter path). MediaRemote has no pause events, so there a pause is caught only when the armed scrobble fires. On iOS startup, a track that is already paused is not announced (`registerMediaRemoteObserver` checks `MRMediaRemoteGetNowPlayingApplicationIsPlaying` first); resuming posts a change notification that picks it up.
8. Adapter process lifecycle is guarded by `_adapterGeneration`, bumped on every `stopExternalAdapter` call: every async callback (self-test termination, stream readability/termination) checks its captured generation against the current one before touching any ivar, so two overlapping `registerObserver` calls (startup + a prefs change, `tokenExpired` -> `loadToken`) can never start two streams into one buffer, and disabling scrobbling mid-probe can't resurrect a stream afterwards. If the stream ends unexpectedly, it's retried once after 5s (`adapterStreamDidEndForGeneration:...`); a second unexpected end in the same registration gives up and logs — there's no second source to fall back to, so scrobbling stays off until the next `registerObserver` (re-enabling scrobbling, or restarting Scrubble).
9. `stopExternalAdapter` also terminates the adapter's perl process — called on app quit via `NSApplicationWillTerminateNotification` (`appWillTerminate:` in `main.m`), since `NSTask` does not kill children when the parent exits.
10. On scrobble HTTP 200: posts `ScrubbleTrackScrobbledNotification` (UNNotification + menu bar update)
11. On scrobble non-200 / non-403: posts `ScrubbleScrobbleFailedNotification` with `track/artist/album/timestamp/reason`. The menu bar shows a UNNotification with `Retry` (resubmits) and `Copy reason` (copies the failure string to NSPasteboard) actions.
12. On scrobble HTTP 403: `tokenExpired` is called inline from `requestLastfm:` — clears token, reloads via mobile session if a password is available, otherwise logs and requires manual re-auth.

### Launch at Login
- macOS 13+: Uses `SMAppService.mainAppService` (ServiceManagement framework)
- macOS 11-12: Falls back to writing a LaunchAgent plist at `~/Library/LaunchAgents/fr.rootfs.scrubble.plist`
- Both managed via the `isLaunchAtLoginEnabled` helper and toggle in the status bar menu

### IPC / daemon control (iOS)
- Darwin notification `fr.rootfs.scrubbleprefs-updated` (`PREFS_UPDATED_NOTIFICATION`) — posted by settings, observed by main process to reload prefs. Every switch that should take effect live needs `PostNotification` in its Root.plist entry (the "Enabled" one didn't, so it only applied after a restart). When scrobbling gets disabled, `updatePrefs` calls `unregisterObserver`.
- Status: the pane posts `fr.rootfs.scrubbleprefs-ping`; the daemon answers with `fr.rootfs.scrubble-pong` whose notify *state* is `DAEMON_STATE_SCROBBLING` or `DAEMON_STATE_IDLE` (`Constants.h`). No pong within `DAEMON_PING_TIMEOUT` = "Stopped".
- Start/Stop/Restart: the pane `posix_spawn`s the daemon binary itself with an argument (`/usr/local/libexec/Scrubble start|stop|restart`); `main` takes that branch when `argc > 1` and never starts the daemon. It spawns `launchctl load|unload <plist>` as root via a persona override (`posix_spawnattr_set_persona_np` 99 + uid/gid 0), which needs `com.apple.private.persona-mgmt` and `com.apple.private.security.no-sandbox` in `entitlements.plist` (without no-sandbox the exec fails with EPERM). Paths go through `jbroot()` / libroot like the pane, and only those three verbs are accepted. `postinst`/`prerm` use it too, falling back to plain `launchctl`.

## Last.fm API

- Base URL: `LASTFM_API_URL` (`https://ws.audioscrobbler.com/2.0/`) defined in `Constants.h`
- All requests signed with MD5: sorted params concatenated + api_secret (via `ScrubbleMD5`)
- Session token stored via `CredentialStore` (iOS: Keychain, service `fr.rootfs.scrubble`, account `token`; macOS: NSUserDefaults)
- Methods used: `auth.getToken`, `auth.getSession`, `auth.getMobileSession`, `track.updateNowPlaying`, `track.scrobble`
- Token auto-refreshes on HTTP 403 (mobile session only; OAuth requires manual re-auth)
- `requestLastfm:` always calls its completion on completion (success and non-200 alike — except 403 which short-circuits to `tokenExpired`); callers gate on `response.statusCode == 200`

### Authentication (two methods)
1. **Desktop Auth / OAuth (recommended, macOS)**: `auth.getToken` → browser auth → `auth.getSession`. No password stored. Session key is permanent. Managed in `ScrubbleMacSettings` via "Authorize with Last.fm" / "Complete Authorization" buttons. Both methods funnel through `-postLastfm:completion:`.
2. **Mobile Session (fallback)**: `auth.getMobileSession` with username + password. Used when password is available. Auto-refreshes on 403. Used by iOS and as macOS fallback. Also reachable via "Test Login" in the settings window.

## Conventions

- **ARC** throughout (`-fobjc-arc`)
- Atomic properties on Scrobbler for thread safety
- `dispatch_block_create` + `dispatch_block_cancel` for cancellable scrobbles; the `-cancelPendingScrobble` helper centralizes the cancel-and-nil pattern
- Weak self captures in blocks to avoid retain cycles
- Singleton via `dispatch_once`
- No storyboards/XIBs — all UI is programmatic. `ScrubbleMacSettings.setupWindow:` uses local block helpers (`addCheckbox`, `addField`, `addButton`, `addLabel`) over a `__block CGFloat y` cursor to keep frame math out of the layout body.
- Log prefix: `[Scrubble]`. Natural-prose messages, no structured `event=k v` grammar.
- Numeric constants use `#define NAME_IN_CAPS` (e.g. `TRACK_INFO_DELAY`, `MIN_SCROBBLE_DURATION`); MediaRemote string keys come from the framework directly via `(__bridge NSString *)kMRMediaRemoteNowPlayingInfo*`, never re-declared locally.
- Supported macOS apps hardcoded in `kSupportedApps()`: Apple Music, VLC, foobar2000
- iOS app filtering via AltList (`ATLApplicationListMultiSelectionController`)

## Known quirks

- iOS 26's `mediaremoted` refuses now-playing queries from a client without `com.apple.mediaremote.now-playing-read-access` (`playbackQueue` fails with kMRMediaRemoteFrameworkErrorDomain 3 "Operation not permitted", client logged as `entitlements=0`, and the daemon just sits silent after "Found token in keychain"). `entitlements.plist` carries it; on a jailbroken iOS, unlike macOS, the ldid-signed daemon may hold it (verified on iOS 26.5.2, roothide: `entitlements=512`, playback queue returns, `track.updateNowPlaying` gets 200). Theos does not re-sign when only `entitlements.plist` changes: `make clean` before `make package`.

- macOS 15.4+ withholds MediaRemote now-playing data from third-party processes (queries return NULL; the log shows error 35 "Could not find the specified now playing client"). Scrubble never calls MediaRemote directly on macOS at all (not gated by OS version — it's unconditional there), and instead depends entirely on the vendored adapter; see below.
- `com.apple.mediaremote.now-playing-read-access` cannot be added to Scrubble's entitlements: AMFI kills an ad-hoc-signed binary that carries it at launch (confirmed — `codesign --entitlements` + launch gets SIGKILL'd, AMFI logs "bailing out because of restricted entitlements"). This holds even with SIP disabled; the only bypass for that check is the `amfi_get_out_of_my_way` boot-arg, not something Scrubble should ask a user to set. This is why the adapter runs as a separate `/usr/bin/perl` process rather than as a capability of Scrubble's own binary.
- The now-playing adapter (`vendor/mediaremote-adapter`, wired in `Scrobbler.m`'s `startExternalAdapterWithCompletion:`/`processAdapterLine:`) is the only now-playing source on macOS — the build fails without it (see README). The real vendored project has not been verified on this machine: the submodule has never been added here (adding it mid-session was blocked by an "Untrusted Code Integration" tool-permission check), so the real `test`/`stream` invocation's exact timing and JSON shape in practice, and the Makefile's `cmake` build step, are unconfirmed against the genuine upstream code. Run `git submodule add https://github.com/ungive/mediaremote-adapter.git vendor/mediaremote-adapter && make -f Makefile.macos adapter` and check the log for "Reading now playing via the vendored adapter" to confirm it actually works end-to-end.
- Ad-hoc codesigning (`codesign --sign -`) gives a different signature on every rebuild, so the macOS Keychain prompts on every relaunch by default. Whitelisting the binary in `Keychain Access.app → Access Control → "Always Allow"` is one workaround; signing with a stable identity (self-signed cert or Developer ID) is the proper fix.
