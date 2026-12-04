#import "WDGClock.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <string.h>
#import <time.h>
#import <stdlib.h>

// Buyer 7.9.62 offline evidence:
// currentServerTime 0x10587bdd8 = local wall ms + timeOffsetMS.
// updateServerTime: 0x10587bf04 enqueues serverTimeMS=received value and
// timeOffsetMS=receivedServerMs-currentLocalMs. init restores ONLY offset from
// defaults, not serverTimeMS, so an offset (even zero) is not proof of freshness.
static const double WGCMaxOffsetMs = 60000.0;
static const double WGCMaxNativeAgeMs = 600000.0;
static const double WGCMaxReadMs = 50.0;
static const double WGCMaxSnapshotAge = 5.0;
static const double WGCJumpToleranceMs = 250.0;

@interface WDGClockState : NSObject @end
@implementation WDGClockState @end
static BOOL gHavePreviousRead;
static double gPreviousWallMs, gPreviousUptime;
static long long gLastMarker, gInvalidMarker;
static BOOL gRequireNewMarker;
static NSUInteger gClockGeneration;

static double WGCWallMs(void) { return NSDate.date.timeIntervalSince1970 * 1000.0; }
double WDGMonotonicSeconds(void) { return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC)/1e9; }
static double WGCUptime(void) { return WDGMonotonicSeconds(); }
static const char *WGCUnqualified(const char *type) {
    if (!type) return "";
    while (*type && strchr("rnNoORV", *type)) ++type;
    return type;
}
static BOOL WGCObjectType(const char *type) {
    type = WGCUnqualified(type);
    return type[0] == '@' && (type[1] == '\0' || type[1] == '"');
}
static BOOL WGCReturns(Method m, unsigned int count, char expected) {
    if (!m || method_getNumberOfArguments(m) != count) return NO;
    char encoding[256] = {0};
    method_getReturnType(m, encoding, sizeof(encoding));
    const char *type = WGCUnqualified(encoding);
    return expected == '@' ? WGCObjectType(type) : (type[0] == expected && type[1] == '\0');
}
static NSDictionary *WGCInvalid(NSMutableDictionary *sample, NSString *status, NSString *reason) {
    sample[@"valid"] = @NO;
    sample[@"offsetMs"] = NSNull.null;
    sample[@"status"] = status;
    sample[@"reason"] = reason;
    return [sample copy];
}
static BOOL WGCRealisticEpoch(double ms) {
    // Reject seconds mistaken for milliseconds, zero initialization and overflow.
    return isfinite(ms) && ms >= 946684800000.0 && ms <= 4102444800000.0;
}
static NSDictionary *WGCReadNativeLocked(void) {
    NSMutableDictionary *sample = [@{
        @"valid":@NO, @"status":@"unavailable", @"offsetMs":NSNull.null,
        @"source":@"WDTNServerClockProofreader",
        @"sampledAt":@(NSDate.date.timeIntervalSince1970),
        @"sampledUptime":@(WGCUptime()), @"ageMs":NSNull.null,
        @"readDurationMs":@0, @"clockGeneration":@(gClockGeneration),
        @"accuracy":@"network latency and clock accuracy not measured"
    } mutableCopy];
    Class cls = NSClassFromString(@"WDTNServerClockProofreader");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    Method shared = cls ? class_getClassMethod(cls, sharedSel) : NULL;
    if (!WGCReturns(shared, 2, '@')) return WGCInvalid(sample,@"unavailable",@"微店时钟读取器尚未就绪，使用手机时间");

    id clock = nil;
    @try { clock = ((id (*)(id,SEL))objc_msgSend)((id)cls, sharedSel); }
    @catch (__unused NSException *e) { return WGCInvalid(sample,@"unavailable",@"微店时钟读取异常，使用手机时间"); }
    if (!clock || ![clock isKindOfClass:cls]) return WGCInvalid(sample,@"unavailable",@"微店时钟实例缺失，使用手机时间");
    SEL offsetSel = NSSelectorFromString(@"timeOffsetMS");
    SEL serverSel = NSSelectorFromString(@"currentServerTime");
    SEL markerSel = NSSelectorFromString(@"serverTimeMS");
    Class runtimeClass = object_getClass(clock);
    if (!WGCReturns(class_getInstanceMethod(runtimeClass,offsetSel),2,'q') ||
        !WGCReturns(class_getInstanceMethod(runtimeClass,serverSel),2,'q') ||
        !WGCReturns(class_getInstanceMethod(runtimeClass,markerSel),2,'q')) {
        return WGCInvalid(sample,@"unavailable",@"微店时钟方法类型未匹配，使用手机时间");
    }

    long long offBefore=0, offAfter=0, markerBefore=0, markerAfter=0, serverNow=0;
    double wall0=WGCWallMs(), uptime0=WGCUptime();
    @try {
        offBefore=((long long (*)(id,SEL))objc_msgSend)(clock,offsetSel);
        markerBefore=((long long (*)(id,SEL))objc_msgSend)(clock,markerSel);
        // Native code synchronizes this read on its own small serial queue.
        // This accessor never makes a network request.
        serverNow=((long long (*)(id,SEL))objc_msgSend)(clock,serverSel);
        offAfter=((long long (*)(id,SEL))objc_msgSend)(clock,offsetSel);
        markerAfter=((long long (*)(id,SEL))objc_msgSend)(clock,markerSel);
    } @catch (__unused NSException *e) { return WGCInvalid(sample,@"unavailable",@"微店时钟取值异常，使用手机时间"); }
    double uptime1=WGCUptime(), wall1=WGCWallMs();
    double elapsedMs=(uptime1-uptime0)*1000.0;
    sample[@"sampledAt"]=@(wall1/1000.0);
    sample[@"sampledUptime"]=@(uptime1);
    sample[@"readDurationMs"]=@(elapsedMs);
    sample[@"rawOffsetMs"]=@(offAfter);
    sample[@"updatedAtServerMs"]=@(markerAfter);

    BOOL wallChanged = !isfinite(wall0) || !isfinite(wall1) || !isfinite(uptime1) ||
        fabs((wall1-wall0)-elapsedMs)>WGCJumpToleranceMs;
    if (gHavePreviousRead) {
        wallChanged = wallChanged || uptime1<gPreviousUptime ||
            fabs((wall1-gPreviousWallMs)-(uptime1-gPreviousUptime)*1000.0)>WGCJumpToleranceMs;
    }
    gHavePreviousRead=YES;gPreviousWallMs=wall1;gPreviousUptime=uptime1;gLastMarker=markerAfter;
    if (wallChanged) {
        ++gClockGeneration;gRequireNewMarker=YES;gInvalidMarker=markerAfter;
        sample[@"clockGeneration"]=@(gClockGeneration);
        return WGCInvalid(sample,@"clock_changed",@"系统时间已变化，等待微店获得新校准样本");
    }
    if (gRequireNewMarker) {
        if (!gInvalidMarker) gInvalidMarker=markerAfter;
        if (markerAfter<=0 || markerAfter==gInvalidMarker) {
            return WGCInvalid(sample,@"clock_changed",@"旧时钟样本已失效，等待微店更新");
        }
        gRequireNewMarker=NO;
    }
    if (elapsedMs<0 || elapsedMs>WGCMaxReadMs || offBefore!=offAfter || markerBefore!=markerAfter) {
        return WGCInvalid(sample,@"unstable",@"读取期间时钟正在更新，请稍后再读");
    }
    if (!WGCRealisticEpoch((double)serverNow) || fabs((double)offAfter)>WGCMaxOffsetMs) {
        return WGCInvalid(sample,@"out_of_range",@"时钟单位或偏差异常，使用手机时间");
    }
    // Native offset can be restored from an earlier launch. Without this
    // process's serverTimeMS marker the original reader is just a cached clock.
    if (markerAfter<=0) return WGCInvalid(sample,@"cache_only",@"只有微店历史缓存，尚无本次有效校准样本");
    if (!WGCRealisticEpoch((double)markerAfter)) return WGCInvalid(sample,@"out_of_range",@"原生校准时间格式异常，使用手机时间");
    double localFromServer=(double)serverNow-(double)offAfter;
    if (localFromServer < wall0-2.0 || localFromServer > wall1+2.0) {
        return WGCInvalid(sample,@"unstable",@"服务器时钟读数与缓存偏差不一致，使用手机时间");
    }
    double nativeAgeMs=(double)serverNow-(double)markerAfter;
    sample[@"ageMs"]=@(MAX(0.0,nativeAgeMs));
    if (nativeAgeMs < -2000.0) return WGCInvalid(sample,@"future",@"原生校准样本来自未来时刻，使用手机时间");
    if (nativeAgeMs > WGCMaxNativeAgeMs) return WGCInvalid(sample,@"stale",@"微店校准样本超过十分钟，使用手机时间");

    sample[@"offsetMs"]=@(offAfter); // Never use a noisy post-call subtraction.
    sample[@"observedOffsetMs"]=@((double)serverNow-(wall0+wall1)/2.0);
    sample[@"valid"]=@YES;sample[@"status"]=@"native_recent";
    sample[@"reason"]=@"读取微店最近校准缓存；未测量网络延迟或绝对精度";
    return [sample copy];
}
static NSDictionary *WGCMeasuredSampleLocked(void);
NSDictionary *WDGReadServerClock(void) {
    @synchronized (WDGClockState.class) {
        NSDictionary *native=WGCReadNativeLocked();
        NSDictionary *measured=WGCMeasuredSampleLocked();
        NSString *nativeStatus=native[@"status"]?:@"unavailable";
        if ([measured[@"valid"] boolValue]) {
            NSMutableDictionary *m=[measured mutableCopy];
            m[@"nativeStatus"]=nativeStatus;
            if ([native[@"valid"] boolValue]) m[@"nativeOffsetMs"]=native[@"offsetMs"];
            return [m copy];
        }
        NSMutableDictionary *n=[native mutableCopy];
        n[@"calibrationState"]=measured[@"state"]?:@"idle";
        return [n copy];
    }
}
long long WDGServerClockOffsetMs(BOOL *valid) {
    NSDictionary *sample=WDGReadServerClock();
    BOOL ok=[sample[@"valid"] boolValue];
    if(valid)*valid=ok;return ok?[sample[@"offsetMs"] longLongValue]:0;
}
void WDGInvalidateServerClock(void) {
    @synchronized (WDGClockState.class) {
        ++gClockGeneration;gRequireNewMarker=YES;gInvalidMarker=gLastMarker;
        gHavePreviousRead=NO;
    }
}
NSDate *WDGLocalDeadlineFromClock(NSDate *serverDate, NSDictionary *sample, NSString **reason) {
#define WGC_INVALID(message) do { if(reason)*reason=(message); return nil; } while(0)
    if (![serverDate isKindOfClass:NSDate.class] || !isfinite(serverDate.timeIntervalSince1970)) WGC_INVALID(@"任务时间格式无效");
    if (![sample isKindOfClass:NSDictionary.class] || ![sample[@"valid"] isKindOfClass:NSNumber.class] || ![sample[@"valid"] boolValue]) WGC_INVALID(@"尚无有效校准样本");
    NSNumber *offset=sample[@"offsetMs"],*wall=sample[@"sampledAt"],*uptime=sample[@"sampledUptime"];
    if (![offset isKindOfClass:NSNumber.class] || ![wall isKindOfClass:NSNumber.class] || ![uptime isKindOfClass:NSNumber.class]) WGC_INVALID(@"校准样本字段不完整");
    double delta=offset.doubleValue, t0=wall.doubleValue, u0=uptime.doubleValue;
    if (!isfinite(delta) || fabs(delta)>WGCMaxOffsetMs || trunc(delta)!=delta ||
        CFGetTypeID((__bridge CFTypeRef)offset)==CFBooleanGetTypeID() || !isfinite(t0) || !isfinite(u0)) WGC_INVALID(@"校准偏差格式无效");
    @synchronized (WDGClockState.class) {
        NSNumber *epoch=sample[@"clockGeneration"];
        // A measured sample is anchored on the monotonic clock, so it does not
        // wait for a new native marker; it still must be read after the change.
        BOOL measured=[sample[@"status"] isEqual:@"measured"];
        if ((gRequireNewMarker && !measured) || (epoch && epoch.unsignedIntegerValue!=gClockGeneration)) WGC_INVALID(@"系统时间改变后，旧校准样本已失效");
    }
    double age=WGCUptime()-u0, wallAge=NSDate.date.timeIntervalSince1970-t0;
    if (age < -0.01 || age > WGCMaxSnapshotAge) WGC_INVALID(@"读取样本已过期，请重新读取微店时钟");
    if (fabs(wallAge-age)>WGCJumpToleranceMs/1000.0) WGC_INVALID(@"读取后系统时间已变化，请重新确认");
    NSTimeInterval local=serverDate.timeIntervalSince1970-delta/1000.0;
    if (!isfinite(local)) WGC_INVALID(@"校正后的时间无效");
    if(reason)*reason=nil;
    return [NSDate dateWithTimeIntervalSince1970:local];
#undef WGC_INVALID
}

// ---- Active calibration ----------------------------------------------------
// The native offset above only exists after Thor answered a request with its
// code-40 time correction, so it is usually missing or stale. Here we measure
// the offset ourselves: HEAD https://thor.weidian.com/ (the order host) and
// read the HTTP Date header. Date has 1 s resolution, so probes are timed to
// straddle the predicted server-second boundary; intersecting the per-probe
// bounds shrinks the uncertainty to roughly one round trip. The result is
// stored as theta = server epoch s - monotonic s, so a later wall-clock change
// on the phone does not invalidate it.
static NSString * const WGCProbeURL = @"https://thor.weidian.com/";
static const NSUInteger WGCMaxProbes = 8;
static const NSUInteger WGCMinProbes = 3;
static const NSUInteger WGCMaxProbeFailures = 3;
static const double WGCCalibrationBudget = 12.0;     // seconds per run
static const double WGCCalibrationMaxAge = 1800.0;    // usable for 30 min
static const double WGCDriftPerSecond = 50e-6;        // crystal drift bound
static const double WGCMaxHalfWidth = 0.6;            // reject worse than ±0.6 s

static BOOL gCalRunning, gCalValid, gCalEverRan;
static double gCalTheta, gCalHalfWidth, gCalMono, gCalMinRtt;
static NSUInteger gCalUsed, gCalProbes;
static NSString *gCalReason;
static NSMutableArray *gCalWaiters;
static WDGClockProbe gTestProbe;
static NSUInteger gCalRun;

BOOL WDGSolveTimeProbes(const WDGTimeProbe *probes, NSUInteger count, double *theta, double *halfWidth, NSUInteger *used) {
    if (used) *used=0;
    if (!probes || count==0) return NO;
    // Marzullo: the region agreed on by the most probes. A probe from a skewed
    // edge server (or a bad Date) is outvoted instead of narrowing the result.
    NSUInteger n=0;
    double *edges=calloc(count*2, sizeof(double)); int *kinds=calloc(count*2, sizeof(int));
    if (!edges || !kinds) { free(edges); free(kinds); return NO; }
    for (NSUInteger i=0;i<count;i++) {
        WDGTimeProbe p=probes[i];
        if (!isfinite(p.sendMono)||!isfinite(p.recvMono)||!isfinite(p.serverSecond)||p.recvMono<p.sendMono) continue;
        edges[n*2]=p.serverSecond-p.recvMono; kinds[n*2]=+1;
        edges[n*2+1]=p.serverSecond+1.0-p.sendMono; kinds[n*2+1]=-1;
        ++n;
    }
    // Insertion sort (n <= a few dozen); starts before ends at equal values.
    for (NSUInteger i=1;i<n*2;i++) {
        double e=edges[i]; int k=kinds[i]; NSUInteger j=i;
        while (j>0 && (edges[j-1]>e || (edges[j-1]==e && kinds[j-1]<k))) { edges[j]=edges[j-1]; kinds[j]=kinds[j-1]; --j; }
        edges[j]=e; kinds[j]=k;
    }
    NSInteger depth=0, best=0; double lo=NAN, hi=NAN;
    for (NSUInteger i=0;i<n*2;i++) {
        depth+=kinds[i];
        if (kinds[i]>0 && depth>best && i+1<n*2) {
            best=depth; lo=edges[i]; hi=edges[i+1];
        } else if (kinds[i]>0 && depth==best && i+1<n*2 && edges[i+1]-edges[i]<hi-lo) {
            lo=edges[i]; hi=edges[i+1];
        }
    }
    free(edges); free(kinds);
    if (used) *used=(NSUInteger)MAX((NSInteger)0,best);
    if (best<2 || !isfinite(lo) || !isfinite(hi) || hi<lo) return NO;
    if (theta) *theta=(lo+hi)/2.0;
    if (halfWidth) *halfWidth=(hi-lo)/2.0;
    return YES;
}

double WDGNextProbeSendTime(double theta, double rtt, double nowMono) {
    if (!isfinite(theta) || !isfinite(nowMono)) return nowMono;
    if (!isfinite(rtt) || rtt<0) rtt=0;
    // Server stamps the reply about rtt/2 after send: aim that at second N.
    double boundary=ceil(nowMono+0.02+theta+rtt/2.0);
    return boundary-theta-rtt/2.0;
}

static NSDictionary *WGCCalibrationLocked(void) {
    NSMutableDictionary *d=[NSMutableDictionary dictionary];
    d[@"state"]=gCalRunning?@"running":(gCalValid?@"ok":(gCalEverRan?@"failed":@"idle"));
    d[@"source"]=@"thor.weidian.com Date";
    d[@"probes"]=@(gCalProbes);d[@"probesUsed"]=@(gCalUsed);
    if (gCalReason) d[@"reason"]=gCalReason;
    if (gCalValid) {
        double age=MAX(0.0,WDGMonotonicSeconds()-gCalMono);
        d[@"ageS"]=@(age);
        d[@"errorMs"]=@((gCalHalfWidth+age*WGCDriftPerSecond)*1000.0);
        d[@"minRttMs"]=@(gCalMinRtt*1000.0);
        d[@"offsetMs"]=@((gCalTheta+WDGMonotonicSeconds())*1000.0-WGCWallMs());
        d[@"fresh"]=@(age<=WGCCalibrationMaxAge);
    }
    return [d copy];
}
NSDictionary *WDGServerClockCalibration(void) {
    @synchronized (WDGClockState.class) { return WGCCalibrationLocked(); }
}

static NSDictionary *WGCMeasuredSampleLocked(void) {
    NSString *state=gCalRunning?@"running":(gCalValid?@"ok":(gCalEverRan?@"failed":@"idle"));
    if (!gCalValid) return @{@"valid":@NO,@"state":state};
    double w0=WGCWallMs(), m=WDGMonotonicSeconds(), w1=WGCWallMs();
    double age=m-gCalMono;
    if (!isfinite(age) || age<0 || age>WGCCalibrationMaxAge) return @{@"valid":@NO,@"state":@"expired"};
    double wall=(w0+w1)/2.0;
    long long offset=llround((m+gCalTheta)*1000.0-wall);
    if (fabs((double)offset)>WGCMaxOffsetMs) return @{@"valid":@NO,@"state":@"out_of_range"};
    double errorMs=(gCalHalfWidth+age*WGCDriftPerSecond)*1000.0;
    return @{@"valid":@YES,@"status":@"measured",@"state":state,@"offsetMs":@(offset),@"rawOffsetMs":@(offset),
             @"source":@"thor.weidian.com",@"sampledAt":@(w1/1000.0),@"sampledUptime":@(m),
             @"readDurationMs":@(w1-w0),@"clockGeneration":@(gClockGeneration),
             @"ageMs":@(age*1000.0),@"errorMs":@(errorMs),
             @"updatedAtServerMs":@(llround((gCalMono+gCalTheta)*1000.0)),
             @"accuracy":[NSString stringWithFormat:@"±%.0f ms",ceil(errorMs)],
             @"reason":[NSString stringWithFormat:@"主动对时：偏差 %+lld 毫秒，误差约 ±%.0f 毫秒",offset,ceil(errorMs)]};
}

static dispatch_queue_t WGCQueue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q=dispatch_queue_create("weidian.grab.clock", DISPATCH_QUEUE_SERIAL); });
    return q;
}
static NSURLSession *WGCSession(void) {
    static NSURLSession *session; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *c=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;c.URLCache=nil;
        c.HTTPShouldSetCookies=NO;c.HTTPCookieAcceptPolicy=NSHTTPCookieAcceptPolicyNever;
        c.HTTPMaximumConnectionsPerHost=1;c.timeoutIntervalForRequest=3;c.timeoutIntervalForResource=4;
        session=[NSURLSession sessionWithConfiguration:c];
    });
    return session;
}
static double WGCParseHTTPDate(NSString *text) {
    if (![text isKindOfClass:NSString.class] || !text.length) return NAN;
    static NSDateFormatter *f; static dispatch_once_t once;
    dispatch_once(&once, ^{
        f=[NSDateFormatter new];f.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.timeZone=[NSTimeZone timeZoneForSecondsFromGMT:0];f.dateFormat=@"EEE',' dd MMM yyyy HH':'mm':'ss z";
    });
    NSDate *d=nil;
    @synchronized (f) { d=[f dateFromString:text]; }
    return d?floor(d.timeIntervalSince1970):NAN;
}
static void WGCNetworkProbe(WDGClockProbeCompletion done) {
    NSMutableURLRequest *r=[NSMutableURLRequest requestWithURL:[NSURL URLWithString:WGCProbeURL]];
    r.HTTPMethod=@"HEAD";r.timeoutInterval=3;r.cachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
    __block double send=0;
    NSURLSessionDataTask *task=[WGCSession() dataTaskWithRequest:r completionHandler:^(__unused NSData *data, NSURLResponse *response, NSError *error) {
        double recv=WDGMonotonicSeconds();
        double server=NAN;
        if (!error && [response isKindOfClass:NSHTTPURLResponse.class]) {
            NSDictionary *h=((NSHTTPURLResponse *)response).allHeaderFields;
            id date=nil;
            for (id key in h) if ([key isKindOfClass:NSString.class] && [key caseInsensitiveCompare:@"Date"]==NSOrderedSame) date=h[key];
            server=WGCParseHTTPDate(date);
        }
        done(isfinite(server), send, recv, server);
    }];
    send=WDGMonotonicSeconds();
    [task resume];
}

static void WGCFinish(NSUInteger run, NSData *probes, NSUInteger failures) {
    NSArray *waiters=nil; NSDictionary *result=nil;
    @synchronized (WDGClockState.class) {
        if (run!=gCalRun) return;
        const WDGTimeProbe *p=probes.bytes; NSUInteger n=probes.length/sizeof(WDGTimeProbe);
        double theta=0, half=0; NSUInteger used=0;
        BOOL ok=WDGSolveTimeProbes(p,n,&theta,&half,&used);
        double minRtt=INFINITY; for (NSUInteger i=0;i<n;i++) minRtt=MIN(minRtt,p[i].recvMono-p[i].sendMono);
        gCalRunning=NO; gCalEverRan=YES; gCalProbes=n+failures; gCalUsed=used;
        double offsetMs=ok?(theta+WDGMonotonicSeconds())*1000.0-WGCWallMs():0;
        if (ok && half<=WGCMaxHalfWidth && fabs(offsetMs)<=WGCMaxOffsetMs) {
            gCalValid=YES; gCalTheta=theta; gCalHalfWidth=half; gCalMono=WDGMonotonicSeconds(); gCalMinRtt=minRtt;
            gCalReason=nil;
        } else {
            // Keep an earlier good result if it is still fresh.
            if (gCalValid && WDGMonotonicSeconds()-gCalMono>WGCCalibrationMaxAge) gCalValid=NO;
            gCalReason=!ok?(n==0?@"网络不可用":@"服务器时间不一致"):(fabs(offsetMs)>WGCMaxOffsetMs?@"手机时间偏差超过 60 秒":@"网络延迟过大");
        }
        waiters=[gCalWaiters copy]; [gCalWaiters removeAllObjects];
        result=WGCCalibrationLocked();
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (id obj in waiters) { void (^w)(NSDictionary *)=obj; w(result); }
    });
}

static void WGCStep(NSUInteger run, NSMutableData *probes, NSUInteger failures, double started) {
    NSUInteger n=probes.length/sizeof(WDGTimeProbe);
    const WDGTimeProbe *p=probes.bytes;
    double theta=0, half=INFINITY; NSUInteger used=0;
    BOOL solved=WDGSolveTimeProbes(p,n,&theta,&half,&used);
    double minRtt=INFINITY; for (NSUInteger i=0;i<n;i++) minRtt=MIN(minRtt,p[i].recvMono-p[i].sendMono);
    double now=WDGMonotonicSeconds();
    // Stop once the bound is about as tight as the round trip allows.
    BOOL tight=solved && n>=WGCMinProbes && half<=minRtt/2.0+0.008;
    if (tight || n>=WGCMaxProbes || failures>=WGCMaxProbeFailures || now-started>WGCCalibrationBudget) {
        WGCFinish(run, probes, failures); return;
    }
    double sendAt=now;
    if (n>0) {
        double guess=solved?theta:(p[0].serverSecond+0.5-(p[0].sendMono+p[0].recvMono)/2.0);
        sendAt=WDGNextProbeSendTime(guess, isfinite(minRtt)?minRtt:0, now);
        if (sendAt-started>WGCCalibrationBudget) { WGCFinish(run, probes, failures); return; }
    }
    WDGClockProbe probe=nil;
    @synchronized (WDGClockState.class) { probe=gTestProbe; }
    if (!probe) probe=^(WDGClockProbeCompletion done){ WGCNetworkProbe(done); };
    double delay=MAX(0.0,sendAt-now);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)), WGCQueue(), ^{
        @synchronized (WDGClockState.class) { if (run!=gCalRun) return; }
        probe(^(BOOL ok, double s, double r, double server){
            dispatch_async(WGCQueue(), ^{
                NSUInteger f=failures;
                if (ok && isfinite(s) && isfinite(r) && r>=s && isfinite(server)) {
                    WDGTimeProbe tp={s,r,server}; [probes appendBytes:&tp length:sizeof(tp)];
                } else ++f;
                WGCStep(run, probes, f, started);
            });
        });
    });
}

void WDGCalibrateServerClock(void (^completion)(NSDictionary *)) {
    NSUInteger run=0;
    @synchronized (WDGClockState.class) {
        if (!gCalWaiters) gCalWaiters=[NSMutableArray array];
        if (completion) [gCalWaiters addObject:[completion copy]];
        if (gCalRunning) return;
        gCalRunning=YES; run=++gCalRun;
    }
    dispatch_async(WGCQueue(), ^{ WGCStep(run, [NSMutableData data], 0, WDGMonotonicSeconds()); });
}

void WDGSetClockProbeForTesting(WDGClockProbe probe) {
    @synchronized (WDGClockState.class) {
        gTestProbe=[probe copy]; ++gCalRun;
        gCalRunning=NO; gCalValid=NO; gCalEverRan=NO; gCalReason=nil; gCalProbes=0; gCalUsed=0;
        [gCalWaiters removeAllObjects];
    }
}
