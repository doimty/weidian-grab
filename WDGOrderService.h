#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// The captured models remain in memory only. No UIWindow, UIViewController or
// gesture is part of the submission path, and nothing here depends on the App
// being in the foreground.
typedef void (^WDGOrderReply)(NSDictionary *receipt);

// Retry pacing for the cart task. Defaults (WDGDefaultRetryTiming): one wave
// every ~0.30 s (+0..60 ms jitter), re-confirm every 0.30 s after due and every
// 0.50 s during the T-5 preheat, a wave that has not answered in 8 s no longer
// blocks the next one, and at most 200 CreateOrder calls per task.
typedef struct {
    NSTimeInterval createInterval;
    NSTimeInterval jitter;
    NSTimeInterval confirmInterval;
    NSTimeInterval preheatConfirmInterval;
    NSTimeInterval waveTimeout;
    NSTimeInterval confirmTimeout;
    NSUInteger maxCreateCalls;
    NSUInteger refreshEvery; // re-confirm after this many consecutive failed waves
} WDGRetryTiming;
FOUNDATION_EXPORT WDGRetryTiming WDGDefaultRetryTiming(void);
// YES when a server message proves retrying is pointless or unsafe (售罄、限购、
// 收货地址、实名、风控、验证、协议 ...). Everything else is retried.
FOUNDATION_EXPORT BOOL WDGOrderErrorIsTerminal(NSString * _Nullable message);

@interface WDGOrderService : NSObject
@property (nonatomic, readonly) NSString *sampleKey;
@property (nonatomic, readonly, nullable) NSNumber *payType;
+ (BOOL)runtimeReady:(NSString * _Nullable * _Nullable)reason;
+ (BOOL)preheatReady:(NSString * _Nullable * _Nullable)reason;
+ (instancetype _Nullable)prepareRequest:(id)request
                           confirmation:(id)confirmation
                              sampleKey:(NSString *)sampleKey
                                payType:(NSNumber *)payType
                                  error:(NSError * _Nullable * _Nullable)error;
// Preheat mode keeps only the App's own requestDO. It confirms at T-5 (retrying
// confirm errors), then at due creates and keeps retrying inside the window.
+ (instancetype _Nullable)preparePreheatRequest:(id)request
                                      sampleKey:(NSString *)sampleKey
                                        payType:(NSNumber * _Nullable)payType
                                          error:(NSError * _Nullable * _Nullable)error;
- (BOOL)configureCartDueAt:(NSDate *)dueAt maximumTotal:(NSDecimalNumber *)maximumTotal error:(NSError * _Nullable * _Nullable)error;
// Moves a not-yet-created task to a new local due time (clock fallback).
- (BOOL)updateDueAt:(NSDate *)dueAt;
// 1 (default), 2 or 4 independent CreateOrder requests per wave. The server
// may create more than one order.
- (BOOL)configureConcurrentLanes:(NSUInteger)lanes error:(NSError * _Nullable * _Nullable)error;
// Retry is ON by default with a 60 s window after due. Success, a terminal
// server message, a safety gate, the window end or the call cap stop it.
- (BOOL)configureRetryEnabled:(BOOL)enabled window:(NSTimeInterval)window error:(NSError * _Nullable * _Nullable)error;
- (BOOL)configureTiming:(WDGRetryTiming)timing error:(NSError * _Nullable * _Nullable)error;
@property (nonatomic, readonly) NSUInteger concurrentLanes;
- (BOOL)submitTask:(NSString *)taskID completion:(WDGOrderReply)completion error:(NSError * _Nullable * _Nullable)error;
- (BOOL)cancelBeforeCreate;
// Stops further waves. Requests already sent stay registered; with any still
// in flight the result is reported as unknown.
- (void)stopRetrying:(NSString * _Nullable)reason;
- (void)expireUnresolvedTask:(NSString *)taskID;
- (NSDictionary *)retryStatus;
// Deprecated no-op: execution never depends on the App's foreground state.
+ (void)setExecutionAllowedCheck:(BOOL (^)(void))check;
+ (NSDictionary *)diagnostics;
@end
NS_ASSUME_NONNULL_END
