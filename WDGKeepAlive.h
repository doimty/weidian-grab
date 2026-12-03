#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
// Keeps the process running while a task is armed or sending, so switching to
// another App or locking the phone does not suspend the timers.
// - Always: a UIApplication background task, renewed whenever it expires.
// - When the host Info.plist UIBackgroundModes contains "audio": a silent
//   looping AVAudioPlayer (Playback + MixWithOthers). This is what keeps a
//   locked phone running for minutes; without it iOS allows roughly 30 s.
// Main queue only. Start/stop are idempotent.
FOUNDATION_EXPORT void WDGKeepAliveStart(void);
FOUNDATION_EXPORT void WDGKeepAliveStop(void);
// mode: off / audio / backgroundTask; plus audioDeclared, audioPlaying,
// backgroundTaskActive, renewals, reason.
FOUNDATION_EXPORT NSDictionary *WDGKeepAliveStatus(void);
NS_ASSUME_NONNULL_END
