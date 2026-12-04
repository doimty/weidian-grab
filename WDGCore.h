#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * const WDGStateDidChange;
FOUNDATION_EXPORT NSString * const WDGVersion;
FOUNDATION_EXPORT NSString * const WDGBuildID;

@interface WDGCore : NSObject
+ (instancetype)shared;
// All public mutators below marshal to the main queue. Status returns a copy.
@property (nonatomic, readonly) NSDictionary *status;
@property (nonatomic, readonly) NSString *storagePath;
- (void)setCaptureEnabled:(BOOL)enabled;
// Display-level ad suppression. Persisted; takes effect immediately because the
// hooks check the flag at call time.
- (void)setAdsEnabled:(BOOL)enabled;
// Explicit passive read for the panel/new tasks; never sends a request or
// changes an already armed deadline. Status itself does not read native state.
- (void)refreshServerClock;
// Active calibration against Weidian's order host (see WDGClock.h). Skipped
// when a calibration younger than maxAge seconds exists (pass 0 to force).
// completion runs on the main queue. A finished calibration is also fed to an
// armed cart task that has not reached its warmup yet.
- (void)calibrateServerClockMaxAge:(NSTimeInterval)maxAge completion:(void (^ _Nullable)(void))completion;
- (void)recordEvent:(NSString *)event details:(NSDictionary *)details;
- (void)acceptSnapshot:(NSDictionary *)snapshot;
- (void)clearSnapshot;
// action: reminder / dryRun / serviceOnce / preheatOnce / detailOnce.
// detailOnce arms from the visible product detail page (WDBGoodsDetailController):
// at the due time it invokes that page's own 立即购买 and submits only the
// confirmation page the app produces afterwards.
- (BOOL)armAt:(NSDate *)date action:(NSString *)action payType:(NSNumber * _Nullable)payType error:(NSError **)error;
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal error:(NSError **)error;
// lanes: 1 (default), 2 or 4 independent CreateOrder requests per wave for the
// same cart template. The server may create more than one order.
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal concurrentLanes:(NSUInteger)lanes error:(NSError **)error;
// Freeze Review's mode/offset. Confirmation re-reads native state; a changed
// native offset requires a new Review, while displayed local mode stays local.
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal concurrentLanes:(NSUInteger)lanes clockSnapshot:(NSDictionary *)clockSnapshot error:(NSError **)error;
- (void)cancelTask:(NSString *)reason;
// Cart-task retry. ON by default and persisted. window is the number of
// seconds after the due time during which failed or hung CreateOrder waves are
// re-sent (~0.3 s apart, at most 200 calls): 10 / 30 / 60 (default) / 120.
// Applies to the next armed task.
- (void)setRetryEnabled:(BOOL)enabled window:(NSTimeInterval)window;
- (NSString * _Nullable)exportReport:(NSError **)error;
@end

// Native adapter: introspection/observation only at startup. Actions only when
// explicitly armed by the user in the panel; no arbitrary HTTP replay.
FOUNDATION_EXPORT void WDGInstallTradeObservers(void);
FOUNDATION_EXPORT void WDGRefreshTradeSnapshot(void);
FOUNDATION_EXPORT NSDictionary *WDGObserverDiagnostics(void);
@class WDGOrderService;
FOUNDATION_EXPORT BOOL WDGInterfaceTargetReady(NSString * _Nullable sampleKey, NSNumber * _Nullable payType, NSString * _Nullable * _Nullable reason);
FOUNDATION_EXPORT WDGOrderService * _Nullable WDGPrepareObservedInterface(NSString *sampleKey, NSNumber *payType, NSError * _Nullable * _Nullable error);
// Read-only introspection shared by the panel and the detailOnce arm path: the
// currently visible WDBGoodsDetailController instance, or nil with an optional
// reason. Never invokes a page action and never touches stored state.
FOUNDATION_EXPORT id _Nullable WDGVisibleDetailController(NSString * _Nullable * _Nullable reason);
FOUNDATION_EXPORT void WDGShowOverlay(void);
NS_ASSUME_NONNULL_END
