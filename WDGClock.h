#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// Best current server-clock sample. Two sources:
//  * status "measured": our own active calibration (WDGCalibrateServerClock),
//    anchored on the monotonic clock, with a measured error bound;
//  * status "native_recent": the App's own cached thor serverTime offset,
//    read passively (never fetched, never modified).
// A valid measured sample wins; otherwise the native sample (valid or not) is
// returned. It never changes phone time or native clock properties.
FOUNDATION_EXPORT NSDictionary *WDGReadServerClock(void);
// Sleep-inclusive monotonic seconds (Darwin CLOCK_MONOTONIC). Unlike
// NSProcessInfo.systemUptime it keeps counting while the device sleeps, so a
// locked phone is not mistaken for a changed wall clock. sampledUptime in
// clock samples is measured with this clock.
FOUNDATION_EXPORT double WDGMonotonicSeconds(void);
FOUNDATION_EXPORT long long WDGServerClockOffsetMs(BOOL * _Nullable valid);

// Pure conversion using a recent valid observation: localDue=serverDue-offset.
// A nil result means the caller must explicitly choose/display local-time mode.
FOUNDATION_EXPORT NSDate * _Nullable WDGLocalDeadlineFromClock(
    NSDate *serverDate, NSDictionary *sample, NSString * _Nullable * _Nullable reason);

// Reject reuse after a wall-clock change until a new native server sample is
// observed; this does NOT set/refresh the App's own server-time cache.
FOUNDATION_EXPORT void WDGInvalidateServerClock(void);

// ---- Active calibration ------------------------------------------------
// One probe: a HEAD request to Weidian's order host. sendMono/recvMono are
// WDGMonotonicSeconds() around the request; serverSecond is the HTTP Date
// header (whole Unix seconds, truncated by the server).
typedef struct { double sendMono; double recvMono; double serverSecond; } WDGTimeProbe;
// Pure solver. theta = server epoch seconds - monotonic seconds. Each probe
// bounds theta to (serverSecond-recvMono, serverSecond+1-sendMono); probes are
// intersected in order of increasing RTT, skipping any that would empty the
// intersection (an inconsistent edge server). theta is the midpoint and
// halfWidth its hard error bound. Returns NO when fewer than 2 probes agree.
FOUNDATION_EXPORT BOOL WDGSolveTimeProbes(const WDGTimeProbe * _Nullable probes, NSUInteger count,
    double * _Nullable theta, double * _Nullable halfWidth, NSUInteger * _Nullable used);
// Pure scheduler: the monotonic send time that makes the next probe land on a
// predicted server-second boundary (bisects the remaining uncertainty).
FOUNDATION_EXPORT double WDGNextProbeSendTime(double theta, double rtt, double nowMono);
// Runs 3-8 probes (<=12 s), stores the result and calls completion on the
// main queue with WDGServerClockCalibration(). Concurrent calls share one run.
FOUNDATION_EXPORT void WDGCalibrateServerClock(void (^ _Nullable completion)(NSDictionary *calibration));
// state: idle | running | ok | failed; plus thetaS, errorMs, ageS, probes...
FOUNDATION_EXPORT NSDictionary *WDGServerClockCalibration(void);

typedef void (^WDGClockProbeCompletion)(BOOL ok, double sendMono, double recvMono, double serverSecond);
typedef void (^WDGClockProbe)(WDGClockProbeCompletion done);
// Tests only: replace the network probe (nil restores it) and clear results.
FOUNDATION_EXPORT void WDGSetClockProbeForTesting(WDGClockProbe _Nullable probe);
NS_ASSUME_NONNULL_END
