# Scrubble

A Last.fm scrobbler for **macOS** and **jailbroken iOS**.

On iOS, it watches Apple's private `MediaRemote` framework directly, so any app that registers with the Now Playing system gets scrobbled automatically. On macOS, Apple withholds that data from third-party apps as of 15.4, so Scrubble instead runs the vendored [`mediaremote-adapter`](https://github.com/ungive/mediaremote-adapter) under `/usr/bin/perl` — see [Now-playing adapter](#now-playing-adapter-macos) below. It's required: the macOS build fails without it, and there is no fallback source.

## Features

- OAuth (browser) or username + password auth, password in the Keychain (macOS), session token in preferences
- Configurable scrobble threshold (default 70 % of duration, 30 s minimum)
- Per-app allowlist (macOS: hardcoded list; iOS: any app via AltList)
- Metadata cleanup — strips "Remastered", "(Live)", "feat. X", reissue tags
- macOS menu bar UI; failed scrobbles surface as a notification with `Retry` / `Copy reason` actions

## Requirements

- **macOS**: Xcode command-line tools, `cmake` (to build the required now-playing adapter — see below). Theos is not needed for the macOS build.
- **iOS**: Theos (with patched `MediaRemote.h` in `${THEOS}/vendor/include`).
- Both: a Last.fm API key + secret from <https://www.last.fm/api/account/create>.

## Build

When building your own version of Scrubble, you will need to update the last.fm API key and secret in [include/Constants.h](include/Constants.h)

### macOS

```sh
git submodule add https://github.com/ungive/mediaremote-adapter.git vendor/mediaremote-adapter
make -f Makefile.macos adapter       # builds MediaRemoteAdapter.framework via cmake
make -f Makefile.macos               # → build/macos/Scrubble.app
make -f Makefile.macos run           # build and launch
```

The first two steps are one-time setup (a fresh clone afterwards only needs
`git submodule update --init`); skipping them fails the build — see
[Now-playing adapter](#now-playing-adapter-macos).

### iOS

```sh
# rootless: stock Theos
make package THEOS_PACKAGE_SCHEME=rootless   # → packages/fr.rootfs.scrubble_<ver>_iphoneos-arm64.deb

make package                        # rootful → packages/fr.rootfs.scrubble_<ver>_iphoneos-arm.deb

# roothide: needs the roothide Theos fork (https://github.com/roothide/theos)
make package THEOS_PACKAGE_SCHEME=roothide   # → packages/fr.rootfs.scrubble_<ver>_iphoneos-arm64e.deb
```

Install the `.deb` via your jailbreak's package manager. The daemon installs to `/usr/local/libexec/Scrubble` and runs as `mobile` under launchd. Start, stop and restart it from **Settings → Scrubble → Status** (no terminal needed). Rootless- and roothide-aware (the roothide package depends on `preferenceloader` and `com.opa334.altlist` arm64e builds). Uses `MediaRemote` directly — unaffected by the macOS 15.4+ restriction below.

### Now-playing adapter (macOS)

Apple withholds MediaRemote's now-playing data from third-party apps on macOS
15.4 and later, so Scrubble never calls it directly on macOS at all — instead
it runs [`ungive/mediaremote-adapter`](https://github.com/ungive/mediaremote-adapter)
(BSD-3-Clause) under `/usr/bin/perl`, vendored as a git submodule. Scrubble
only consumes its documented CLI/JSON output; it doesn't vendor or reimplement
how the adapter itself reads now-playing data. This is the only now-playing
source on macOS, on every supported version — there is no fallback, so both
steps below are required, not optional:

```sh
git submodule add https://github.com/ungive/mediaremote-adapter.git vendor/mediaremote-adapter
make -f Makefile.macos adapter       # builds MediaRemoteAdapter.framework via cmake
```

(Once `vendor/mediaremote-adapter` is committed as a submodule, a fresh clone
only needs `git submodule update --init`.) `make -f Makefile.macos` then
bundles the built framework and the perl script
into `Contents/Resources/`, and fails with an error telling you to run the
two commands above if either is missing. Keep
`vendor/mediaremote-adapter/LICENSE` with any redistributed copy (bundled
automatically as `mediaremote-adapter-LICENSE`).

## Codesigning (macOS)

The default `Makefile.macos` ad-hoc-signs with `--sign -`. That works but means macOS will prompt for Keychain access on every rebuild — the signing identity changes each time and Scrubble's keychain items don't recognise the new binary.

### Apple Development cert + team-prefixed entitlement

The `com.apple.security.keychain-access-groups` entitlement only authorises keychain access without prompts if it's prefixed with your **Team ID**, and only if the binary is signed by a cert whose Team ID matches that prefix.

The committed `entitlements.macos.plist` deliberately ships **without** a team prefix so it doesn't bake one developer's identity into the repo:

```xml
<key>com.apple.security.keychain-access-groups</key>
<array>
    <string>fr.rootfs.scrubble</string>
</array>
```

For local builds, override it with a gitignored copy that adds your team prefix. Create `entitlements.macos.local.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.keychain-access-groups</key>
    <array>
        <string>XXXXXXXXXX.fr.rootfs.scrubble</string>
    </array>
</dict>
</plist>
```

Replace `XXXXXXXXXX` with your Team ID (find it via `security find-identity -v -p codesigning`, in parentheses after your cert name; or by signing once and reading `TeamIdentifier` from `codesign -dv`).

Then re-sign after each build:

```sh
codesign --force --deep --sign "Apple Development" \
    --entitlements entitlements.macos.local.plist \
    build/macos/Scrubble.app
```

`"Apple Development"` matches the first cert of that type in your login keychain. Substitute `"Developer ID Application"` if you have one, or use your cert's SHA-1 hash if you need to disambiguate.

If you already have stale keychain items from an earlier ad-hoc-signed build, wipe them so they get recreated under the new identity:

```sh
for a in token username password apiKey apiSecret; do
    security delete-generic-password -s fr.rootfs.scrubble -a "$a" 2>/dev/null
done
```

## Usage

1. Grab an API key + secret at <https://www.last.fm/api/account/create>.
2. Launch Scrubble, open Settings.
3. Paste the key + secret (on iOS: Settings → Scrubble → Manual login, unless the build already embeds them via `LASTFM_API_KEY`/`LASTFM_API_SECRET`). On macOS, click **Authorize with Last.fm**, complete in browser, click **Complete Authorization**. Or use the username + password flow.
4. Pick which apps to watch.
5. Play music.

On iOS, preferences live in **Settings → Scrubble**; changes propagate to the daemon without restarting it.

## How it works

`Scrobbler` has exactly one now-playing source per platform. On macOS, it's
the vendored adapter: `mediaremote-adapter.pl stream --no-diff` runs under
`/usr/bin/perl`, and Scrubble reads one JSON line per change off its stdout.
On iOS, it's `kMRMediaRemoteNowPlayingInfoDidChangeNotification` with a 5 s
grace period for MediaRemote to populate metadata. Both feed the same
debounce/scrobble logic: rapid skips collapse into one update for the track
you land on, `track.updateNowPlaying` is sent, and `track.scrobble` is
scheduled for `duration * scrobbleAfter` seconds of play time. Pausing cancels
the scheduled scrobble and resuming re-arms it for the remaining time. When it
fires, it re-verifies the track is still playing, so paused or skipped tracks
are dropped. 403s trigger an automatic mobile-session re-auth if a password is
stored; everything else surfaces as the failure notification.

If the adapter process exits unexpectedly on macOS, Scrubble retries once
after a short delay; if it fails again, scrobbling stays off until you
re-enable it or restart Scrubble — there is no second source to fall back to.

## Project layout

```
include/                Shared headers
src/                    Implementation
  main.m                Entry point — macOS NSApp / iOS daemon
  Scrobbler.m           Now-playing adapter (macOS) / MediaRemote observer (iOS) + Last.fm client
  CredentialStore.m     Keychain + NSUserDefaults persistence
  MetadataFilter.m      Regex cleanup of track titles
  ScrubbleMacSettings.m macOS settings window
ScrubblePrefs/          iOS preference bundle
assets/                 Icons
layout/                 iOS LaunchDaemon plist + Debian metadata
vendor/                 Third-party submodule, macOS only (mediaremote-adapter)
Makefile                iOS build (Theos)
Makefile.macos          macOS build (clang)
```

