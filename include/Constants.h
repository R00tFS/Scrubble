#define BUNDLE_ID @"fr.rootfs.scrubble"
#define PREFS_BUNDLE_ID @"fr.rootfs.scrubbleprefs"
#define LASTFM_API_URL @"https://ws.audioscrobbler.com/2.0/"

#define PREFS_UPDATED_NOTIFICATION "fr.rootfs.scrubbleprefs-updated"
#define DAEMON_PING_NOTIFICATION "fr.rootfs.scrubbleprefs-ping"
#define DAEMON_PONG_NOTIFICATION "fr.rootfs.scrubble-pong"
#define DAEMON_STATE_IDLE 1
#define DAEMON_STATE_SCROBBLING 2

#ifndef LASTFM_API_KEY
#define LASTFM_API_KEY @""
#endif
#ifndef LASTFM_API_SECRET
#define LASTFM_API_SECRET @""
#endif
