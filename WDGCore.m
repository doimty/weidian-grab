#import "WDGCore.h"
#import "WDGBuild.h"
#import "WDGTaskGate.h"
#import "WDGOrderService.h"
#import "WDGCart.h"
#import "WDGClock.h"
#import "WDGAds.h"
#import "WDGKeepAlive.h"
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>

NSString * const WDGStateDidChange = @"WDGStateDidChange";
NSString * const WDGVersion = @"0.10.2";
#ifndef WDG_BUILD_ID
#define WDG_BUILD_ID "local-unbuilt"
#endif
NSString * const WDGBuildID = @WDG_BUILD_ID;

static NSError *WGDError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"WeidianGrab" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

// A usable server-clock sample: our own measurement or the App's recent one.
static BOOL WDGSyncedClockStatus(id status) {
    return [status isEqual:@"native_recent"]||[status isEqual:@"measured"];
}
static BOOL WDGNativeClockMode(NSDictionary *sample) {
    return [sample[@"valid"] isKindOfClass:NSNumber.class] && [sample[@"valid"] boolValue] && WDGSyncedClockStatus(sample[@"status"]) &&
        [sample[@"offsetMs"] isKindOfClass:NSNumber.class] && isfinite([sample[@"offsetMs"] doubleValue]);
}
static BOOL WDGClockOffsetsMatch(NSDictionary *a, NSDictionary *b) {
    if(!WDGNativeClockMode(a)||!WDGNativeClockMode(b)||![a[@"offsetMs"] isEqualToNumber:b[@"offsetMs"]])return NO;
    if(![(a[@"clockGeneration"]?:@0) isEqual:(b[@"clockGeneration"]?:@0)])return NO;
    NSNumber *rawA=[a[@"rawOffsetMs"] isKindOfClass:NSNumber.class]?a[@"rawOffsetMs"]:a[@"offsetMs"];
    NSNumber *rawB=[b[@"rawOffsetMs"] isKindOfClass:NSNumber.class]?b[@"rawOffsetMs"]:b[@"offsetMs"];
    return [rawA isEqualToNumber:rawB];
}
// Fire-time tolerance: the offset is a noisy network measurement, so a fresh
// sample that moved <500ms still describes the same server instant closely
// enough to fire. Exact equality passes too (0ms drift is within tolerance).
// A stale/invalid sample or a large jump still cancels, via the converter.
static BOOL WDGClockOffsetsWithin(NSDictionary *a, NSDictionary *b, double toleranceMs) {
    if(WDGClockOffsetsMatch(a,b))return YES;
    if(!WDGNativeClockMode(a)||!WDGNativeClockMode(b))return NO;
    double dOff=fabs([a[@"offsetMs"] doubleValue]-[b[@"offsetMs"] doubleValue]);
    NSNumber *rawA=[a[@"rawOffsetMs"] isKindOfClass:NSNumber.class]?a[@"rawOffsetMs"]:a[@"offsetMs"];
    NSNumber *rawB=[b[@"rawOffsetMs"] isKindOfClass:NSNumber.class]?b[@"rawOffsetMs"]:b[@"offsetMs"];
    return dOff<=toleranceMs&&fabs([rawA doubleValue]-[rawB doubleValue])<=toleranceMs;
}
// Retry window choices offered by the panel (seconds after the due time).
static BOOL WDGRetryWindowAllowed(NSTimeInterval window) {
    return window==10||window==30||window==60||window==120;
}
static const NSTimeInterval WDGDetailLateLimit=30;
// Age the cached observation without touching the native clock. The pure
// converter also detects a wall/uptime discrepancy since the observation.
static NSDictionary *WDGCachedClockStatus(NSDictionary *sample) {
    if(!sample)return @{@"valid":@NO,@"status":@"unavailable",@"offsetMs":NSNull.null,
        @"reason":@"尚无有效校准样本",@"source":@"none",@"updatedAtServerMs":NSNull.null,
        @"sampledAt":@0,@"sampledUptime":@0,@"ageMs":NSNull.null};
    NSMutableDictionary *result=[sample mutableCopy];
    double elapsed=WDGMonotonicSeconds()-[sample[@"sampledUptime"] doubleValue];
    if([sample[@"ageMs"] isKindOfClass:NSNumber.class]&&isfinite(elapsed))
        result[@"ageMs"]=@([sample[@"ageMs"] doubleValue]+MAX(0,elapsed)*1000);
    NSString *reason=nil;
    if(WDGNativeClockMode(sample)&&!WDGLocalDeadlineFromClock(NSDate.date,sample,&reason)){
        result[@"valid"]=@NO;result[@"offsetMs"]=NSNull.null;
        result[@"status"]=elapsed>5?@"stale":@"clock_changed";
        result[@"reason"]=reason?:@"时钟样本已失效，请重新读取";
    }
    return [result copy];
}

// Detail-page direct purchase. Everything below is read-only introspection of
// the app's own controller: it never sends a request, and the only action the
// task ever performs is the page's own handlePurchaseOperation.
static const char *WDGDetailUnqualifiedType(const char *type) {
    if(!type)return "";
    while(*type&&strchr("rnNoORVA",*type))++type;
    return type;
}
static BOOL WDGDetailExactType(const char *encoded,char expected) {
    const char *type=WDGDetailUnqualifiedType(encoded);
    return type[0]==expected&&type[1]=='\0';
}
static BOOL WDGDetailObjectType(const char *encoded) {
    const char *type=WDGDetailUnqualifiedType(encoded);
    return type[0]=='@'&&(type[1]=='\0'||type[1]=='"');
}
static Method WDGDetailInstanceMethod(id receiver,SEL selector,unsigned int count) {
    if(!receiver||object_isClass(receiver))return NULL;
    Method method=class_getInstanceMethod(object_getClass(receiver),selector);
    if(!method||method_getNumberOfArguments(method)!=count)return NULL;
    return method;
}
static BOOL WDGDetailMethodReturns(Method method,char type) {
    if(!method)return NO;
    char result[256]={0};
    method_getReturnType(method,result,sizeof(result));
    return WDGDetailExactType(result,type);
}
static BOOL WDGDetailMethodArgument(Method method,unsigned int index,char type) {
    if(!method||index>=method_getNumberOfArguments(method))return NO;
    char argument[256]={0};
    method_getArgumentType(method,index,argument,sizeof(argument));
    return type=='@'?WDGDetailObjectType(argument):WDGDetailExactType(argument,type);
}
static BOOL WDGDetailIsPage(id value) {
    Class cls=NSClassFromString(@"WDBGoodsDetailController");
    if(!cls||!value||object_isClass(value))return NO;
    @try{return [value isKindOfClass:cls];}
    @catch(__unused NSException *exception){return NO;}
}
// UIApplication.windows is deprecated for iOS 15+ and rejected by -Werror, so
// union every connected scene's windows: the same application-owned window set.
static NSArray<UIWindow *> *WDGDetailWindows(void) {
    NSMutableArray<UIWindow *> *windows=[NSMutableArray array];
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class])continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows)
            if(window&&![windows containsObject:window])[windows addObject:window];
    }
    return windows;
}
// detailOnce diagnostics: the wait window, its sampling cadence and the
// user-visible second count live in exactly one place.
static const NSTimeInterval WDGDetailPollInterval=0.05;
static const NSUInteger WDGDetailPollTicks=120;     // 120 x 0.05s = 6.0s
static const NSUInteger WDGDetailPollSeconds=6;
static const NSUInteger WDGDetailPollEventEvery=10; // one detail_poll per 10 ticks
// A spec sheet means the user is choosing a spec, and every choice is a server
// round trip, so the confirmation window extends to 25 s measured from the
// original trigger. firedAt is never reset: this is one absolute deadline.
static const NSTimeInterval WDGDetailSkuWaitSeconds=25;
// The panel lives in its own pass-through window (WDGPassWindow at
// UIWindowLevelAlert+2, declared in WDGPanel.m). Anything at or above
// UIWindowLevelAlert is an overlay and never part of the app's own window set.
static BOOL WDGDetailPluginWindow(UIWindow *window) {
    if(!window)return YES;
    Class pass=NSClassFromString(@"WDGPassWindow");
    if(pass&&[window isKindOfClass:pass])return YES;
    return window.windowLevel>=UIWindowLevelAlert;
}
static BOOL WDGDetailAppWindow(UIWindow *window) {
    if(!window||WDGDetailPluginWindow(window)||window.hidden||window.alpha<=0.01)return NO;
    if(window.windowScene&&window.windowScene.activationState!=UISceneActivationStateForegroundActive)return NO;
    return YES;
}
static NSArray<UIWindow *> *WDGDetailAppWindows(void) {
    NSMutableArray<UIWindow *> *app=[NSMutableArray array];
    for(UIWindow *window in WDGDetailWindows())if(WDGDetailAppWindow(window))[app addObject:window];
    return app;
}
static UIWindow *WDGDetailLowestAppWindow(NSArray<UIWindow *> *windows) {
    UIWindow *lowest=nil;
    for(UIWindow *window in windows)if(!lowest||window.windowLevel<lowest.windowLevel)lowest=window;
    return lowest;
}
// Bounded walk of the app's own controller tree: a sold-out or not-on-sale
// answer arrives as a UIAlertController presented by the page (or by anything
// above it), so both the presented chain and child controllers are searched.
static UIAlertController *WDGDetailFindAlert(UIViewController *controller,NSUInteger depth) {
    if(!controller||depth>8)return nil;
    if([controller isKindOfClass:UIAlertController.class]){
        if(controller.isBeingDismissed)return nil;
        UIView *view=controller.viewIfLoaded;
        if(!view||!view.window)return nil;
        return (UIAlertController *)controller;
    }
    UIViewController *presented=controller.presentedViewController;
    if(presented&&!presented.isBeingDismissed){UIAlertController *found=WDGDetailFindAlert(presented,depth+1);if(found)return found;}
    for(UIViewController *child in controller.childViewControllers){UIAlertController *found=WDGDetailFindAlert(child,depth+1);if(found)return found;}
    return nil;
}
static UIAlertController *WDGDetailVisibleAlert(void) {
    for(UIWindow *window in WDGDetailAppWindows()){
        if(!window.rootViewController)continue;
        UIAlertController *found=WDGDetailFindAlert(window.rootViewController,0);
        if(found)return found;
    }
    return nil;
}
// SKU/quantity sheet. The page's 立即购买 opens VDTradeSkuPickerView (or the
// quick-order VDQuickOrderSkuView) instead of a confirmation page, and a virtual
// product has no pre-selected spec: the user must choose one in the sheet, and
// every choice is a server round trip. The task therefore never touches the
// sheet (no option, no button): it only detects the sheet, reports the wait and
// keeps the confirmation window open until the user's choice lands.
static const NSUInteger WDGDetailSkuDepth=8;
static BOOL WDGDetailSkuLayerClass(id view) {
    static Class pickerClass,quickClass;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        pickerClass=NSClassFromString(@"VDTradeSkuPickerView");
        quickClass=NSClassFromString(@"VDQuickOrderSkuView");
    });
    if(!view||object_isClass(view))return NO;
    @try{
        return (pickerClass&&[view isKindOfClass:pickerClass])||(quickClass&&[view isKindOfClass:quickClass]);
    }
    @catch(__unused NSException *exception){return NO;}
}
// A view counts only when it and every ancestor up to its window is visible: a
// pre-built sheet parked in the hierarchy with hidden=YES is not on screen.
static BOOL WDGDetailOnScreen(UIView *view) {
    UIWindow *window=view.window;
    if(!window)return NO;
    for(UIView *current=view;current;current=current.superview){
        if(current==window)return YES;
        if(current.hidden||current.alpha<=0.01)return NO;
    }
    return NO;
}
static UIView *WDGDetailFindSkuLayer(UIView *view,NSUInteger depth) {
    if(!view||depth>WDGDetailSkuDepth)return nil;
    if(WDGDetailSkuLayerClass(view)&&WDGDetailOnScreen(view))return view;
    for(UIView *child in view.subviews){UIView *found=WDGDetailFindSkuLayer(child,depth+1);if(found)return found;}
    return nil;
}
static UIView *WDGDetailVisibleSkuLayer(void) {
    for(UIWindow *window in WDGDetailAppWindows()){
        UIView *found=WDGDetailFindSkuLayer(window,0);
        if(found)return found;
    }
    return nil;
}
// Alert text is app-owned copy shown to the user; flatten it to one line and
// clamp it so a long legal paragraph cannot bloat task.reason or the log.
static NSString *WDGDetailTrimmedText(NSString *value) {
    if(![value isKindOfClass:NSString.class])return @"";
    NSString *text=[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableString *flat=[NSMutableString stringWithCapacity:MIN(text.length,(NSUInteger)120)];
    for(NSUInteger index=0;index<text.length&&flat.length<120;++index){
        unichar character=[text characterAtIndex:index];
        [flat appendFormat:@"%C",(unichar)((character=='\n'||character=='\r'||character=='\t')?' ':character)];
    }
    if(text.length>flat.length)[flat appendString:@"…"];
    return [flat copy];
}
static NSString *WDGDetailAlertReason(UIAlertController *alert) {
    NSString *title=WDGDetailTrimmedText(alert.title),*message=WDGDetailTrimmedText(alert.message);
    NSString *text=(title.length&&message.length&&![title isEqualToString:message])?
        [NSString stringWithFormat:@"%@：%@",title,message]:(title.length?title:message);
    return text.length?[NSString stringWithFormat:@"未提交：微店提示「%@」",text]:@"未提交：微店弹出了提示框，未收到确认页";
}
// The controller the app is actually showing (presented > navigation top >
// tab selection). Reported next to every poll sample so a fired purchase that
// navigated into a confirmation page without a publishable snapshot is
// distinguishable from one whose button did nothing at all.
static NSString *WDGDetailFrontClassName(void) {
    NSArray<UIWindow *> *windows=WDGDetailAppWindows();
    UIWindow *window=nil;
    for(UIWindow *candidate in windows)if(candidate.isKeyWindow){window=candidate;break;}
    if(!window)window=WDGDetailLowestAppWindow(windows);
    UIViewController *controller=window.rootViewController;
    for(NSUInteger depth=0;controller&&depth<8;++depth){
        UIViewController *next=nil;
        if([controller isKindOfClass:UINavigationController.class])next=((UINavigationController *)controller).topViewController;
        else if([controller isKindOfClass:UITabBarController.class])next=((UITabBarController *)controller).selectedViewController;
        if(controller.presentedViewController&&!controller.presentedViewController.isBeingDismissed)next=controller.presentedViewController;
        if(!next||next==controller)break;
        controller=next;
    }
    return controller?NSStringFromClass(controller.class):@"";
}
// A confirmation sample is accepted by stage and publish time only. pageKind is
// deliberately not consulted: a quick order page (pageKind=quick) that reaches
// stage=confirmed is submitted exactly like the regular confirmation page, and
// a request-stage sample (requestDO only) is never submitted at all.
static BOOL WDGDetailSampleSubmittable(NSString *stage,NSNumber *capturedAt,NSTimeInterval firedAt) {
    if(![stage isEqual:@"confirmed"])return NO;
    return capturedAt&&[capturedAt doubleValue]>=firedAt;
}
// One compact status string per sample: noSnapshot, or pageKind/stage (the two
// facts the observer publishes, e.g. quick/request or confirmed/confirmed).
// A confirmation sample whose publish stamp precedes the trigger is marked
// stale, because it can never be submitted.
static NSString *WDGDetailPollStatusFor(NSString *sampleKey,NSString *pageKind,NSString *stage,NSNumber *capturedAt,NSTimeInterval firedAt) {
    if(!sampleKey.length)return @"noSnapshot";
    NSString *kind=pageKind.length?pageKind:@"none";
    NSString *observed=stage.length?stage:@"none";
    if([observed isEqual:@"confirmed"]&&(!capturedAt||[capturedAt doubleValue]<firedAt))
        return [NSString stringWithFormat:@"%@/%@/stale",kind,observed];
    return [NSString stringWithFormat:@"%@/%@",kind,observed];
}
static BOOL WDGDetailPageVisible(id page) {
    if(!WDGDetailIsPage(page))return NO;
    UIViewController *controller=page;
    UIView *view=controller.viewIfLoaded;
    if(!view||!view.window||view.window.hidden||view.window.alpha<=0.01)return NO;
    if(view.window.windowScene&&view.window.windowScene.activationState!=UISceneActivationStateForegroundActive)return NO;
    if(controller.isBeingDismissed||controller.isMovingFromParentViewController)return NO;
    return YES;
}
static id WDGDetailFind(UIViewController *controller,NSUInteger depth) {
    if(!controller||depth>6)return nil;
    if(WDGDetailPageVisible(controller))return controller;
    UIViewController *presented=controller.presentedViewController;
    if(presented&&!presented.isBeingDismissed){id found=WDGDetailFind(presented,depth+1);if(found)return found;}
    for(UIViewController *child in controller.childViewControllers){id found=WDGDetailFind(child,depth+1);if(found)return found;}
    return nil;
}
static id WDGDetailController(NSString **reason) {
    if(UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){if(reason)*reason=@"请回到微店并打开商品详情页";return nil;}
    if(!NSClassFromString(@"WDBGoodsDetailController")){if(reason)*reason=@"当前微店版本不支持详情页直提";return nil;}
    for(UIWindow *window in WDGDetailWindows()) {
        if(!window||window.hidden||window.alpha<=0.01)continue;
        id found=WDGDetailFind(window.rootViewController,0);
        if(found){if(reason)*reason=nil;return found;}
    }
    if(reason)*reason=@"请先打开商品详情页";
    return nil;
}
static NSString *WDGDetailItemID(id controller,NSString **reason) {
    SEL selector=NSSelectorFromString(@"itemId");
    Method method=WDGDetailInstanceMethod(controller,selector,2);
    if(!method||!WDGDetailMethodReturns(method,'@')||!WDGDetailMethodArgument(method,1,':')){
        if(reason)*reason=@"当前微店版本不支持详情页直提（读取商品 ID 失败）";return nil;
    }
    id value=nil;
    @try{value=((id(*)(id,SEL))objc_msgSend)(controller,selector);}
    @catch(__unused NSException *exception){if(reason)*reason=@"读取商品 ID 出错，未设置";return nil;}
    if(![value isKindOfClass:NSString.class]||![(NSString *)value length]){if(reason)*reason=@"商品信息还在加载，请稍后再试";return nil;}
    return [(NSString *)value copy];
}
// Both the arm-time check and the fire-time check use this exact ABI gate:
// handlePurchaseOperation must be void(id,SEL) on the instance.
static BOOL WDGDetailPurchaseReady(id controller) {
    Method method=WDGDetailInstanceMethod(controller,NSSelectorFromString(@"handlePurchaseOperation"),2);
    return method&&WDGDetailMethodReturns(method,'v')&&WDGDetailMethodArgument(method,0,'@')&&WDGDetailMethodArgument(method,1,':');
}
static id WDGDetailTarget(NSString **itemIDOut,NSString **reason) {
    NSString *why=nil;
    id controller=WDGDetailController(&why);
    if(!controller){if(reason)*reason=why?:@"请先打开商品详情页";return nil;}
    NSString *itemID=WDGDetailItemID(controller,&why);
    if(!itemID){if(reason)*reason=why?:@"商品信息还在加载，请稍后再试";return nil;}
    if(!WDGDetailPurchaseReady(controller)){if(reason)*reason=@"当前微店版本不支持详情页直提（立即购买接口不匹配）";return nil;}
    if(itemIDOut)*itemIDOut=itemID;
    if(reason)*reason=nil;
    return controller;
}
id WDGVisibleDetailController(NSString **reason) {
    if(!NSThread.isMainThread){
        __block id found=nil;__block NSString *why=nil;
        dispatch_sync(dispatch_get_main_queue(),^{found=WDGVisibleDetailController(&why);});
        if(reason)*reason=why;
        return found;
    }
    id found=nil;NSString *why=nil;
    @try{found=WDGDetailController(&why);}
    @catch(__unused NSException *exception){why=@"读取详情页出错";}
    if(reason)*reason=found?nil:(why?:@"请先打开商品详情页");
    return found;
}

@interface WDGCore ()
@property (nonatomic) BOOL captureEnabled;
@property (nonatomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) NSMutableDictionary *task;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *recent;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) NSString *storagePath;
@property (nonatomic, copy) NSString *ioError;
@property (nonatomic) NSUInteger firedCount;
@property (nonatomic,strong) WDGOrderService *preparedService;
@property (nonatomic,strong) NSTimer *replyTimeout;
@property (nonatomic,copy) NSDictionary *lastReceipt;
@property (nonatomic,strong) NSDecimalNumber *cartMaximum;
@property (nonatomic) NSUInteger cartLanes;
@property (nonatomic) BOOL cartRetryEnabled;
@property (nonatomic) NSTimeInterval cartRetryWindow;
@property (nonatomic,copy) NSDictionary *serverClock;
@property (nonatomic,copy) NSDictionary *cartClockSnapshot;
@property (nonatomic,strong) NSDate *cartLocalDue;
@property (nonatomic) BOOL cancellingTask;
// detailOnce only. The controller is held weakly and is never persisted: a
// restarted process must not resume a page-bound task.
@property (nonatomic,weak) id detailController;
@property (nonatomic,strong) NSTimer *detailPoll;
@property (nonatomic) NSUInteger detailPollAttempts;
@property (nonatomic) NSTimeInterval detailFiredAt;
// Seconds the detail poll spent paused while the App was inactive.
@property (nonatomic) NSTimeInterval detailPausedSeconds;
@property (nonatomic) BOOL detailPauseLogged;
// Diagnostics only: the terminal detail_finish event is emitted exactly once,
// and the last observed sample stage is kept so the timeout reason can name it.
@property (nonatomic) BOOL detailFinished;
@property (nonatomic) BOOL detailSawNewSample;
@property (nonatomic,copy) NSString *detailLastStage;
// Timeout diagnosis: every sample observed so far was the quick order page
// (pageKind=quick, stage=request), i.e. requestDO arrived but confirmOrderDO
// never did.
@property (nonatomic) BOOL detailSawSample;
@property (nonatomic) BOOL detailOnlyQuickRequest;
// Spec/quantity sheet. The task never touches it: detailSkuSeen latches on the
// first visible sheet, which extends the wait window to 25 s, explains the wait
// in task.reason (the panel's statusDetail) and names the sheet timeout.
@property (nonatomic) BOOL detailSkuSeen;
- (void)observeDetailSkuLayer;
- (void)finishDetailWithResult:(NSString *)result reason:(NSString *)reason;
- (void)failDetailTask:(NSString *)reason result:(NSString *)result;
- (void)failDetailOnAlert:(UIAlertController *)alert;
- (UIWindow *)handBackKeyWindowForDetailFire;
- (NSString *)detailTimeoutReason;
@end

@implementation WDGCore {
    WDGTaskGate _taskGate;
}
+ (instancetype)shared {
    static WDGCore *core;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ core = [WDGCore new]; });
    return core;
}
- (instancetype)init {
    if ((self=[super init])) {
        _captureEnabled=YES;
        // Execution never depends on the foreground: retry is on by default.
        _cartRetryEnabled=YES;_cartRetryWindow=60;
        _snapshot=@{};
        _recent=[NSMutableArray array];
        _task=[@{@"id":@"",@"state":@"idle",@"action":@"",@"sampleKey":@"",@"payType":[NSNull null],@"dueAt":@0} mutableCopy];
        NSString *support=[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,NSUserDomainMask,YES) firstObject];
        if (!support) support=[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
        _storagePath=[support stringByAppendingPathComponent:@"WeidianGrab"];
        NSError *error=nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:_storagePath withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error];
        if (error) _ioError=[NSString stringWithFormat:@"storage create error %ld",(long)error.code];
        NSData *saved=[NSData dataWithContentsOfFile:[_storagePath stringByAppendingPathComponent:@"state.json"]];
        NSDictionary *prior=saved?[NSJSONSerialization JSONObjectWithData:saved options:0 error:NULL]:nil;
        if ([prior isKindOfClass:[NSDictionary class]]) {
            NSNumber *enabled=prior[@"captureEnabled"];
            if ([enabled isKindOfClass:NSNumber.class]) _captureEnabled=enabled.boolValue;
            NSNumber *ads=prior[@"adsEnabled"];
            if ([ads isKindOfClass:NSNumber.class]) WDGAdsSetEnabled(ads.boolValue);
            NSNumber *retry=prior[@"retryEnabled"],*window=prior[@"retryWindow"];
            if ([retry isKindOfClass:NSNumber.class]) _cartRetryEnabled=retry.boolValue;
            if ([window isKindOfClass:NSNumber.class] && WDGRetryWindowAllowed(window.doubleValue)) _cartRetryWindow=window.doubleValue;
            // Never resume a transaction after process restart: UI bindings are gone.
            NSDictionary *task=prior[@"task"];
            if ([task isKindOfClass:NSDictionary.class] && [@[@"armed",@"firing",@"preheating",@"waitingSale",@"sending",@"unknown"] containsObject:task[@"state"]]) {
                _task=[task mutableCopy];
                BOOL sent=[@[@"sending",@"unknown"] containsObject:task[@"state"]];
                _task[@"state"]=sent?@"unknown":@"cancelled";
                _task[@"reason"]=sent?@"上次下单结果未知，请到订单列表核对":@"微店已重启，之前的抢购已取消";
            }
        }
        WDGAdsInstall();
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        // Background / lock never cancels a task any more; these are logged only.
        [nc addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(enteringForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
        [nc addObserver:self selector:@selector(clockChanged:) name:UIApplicationSignificantTimeChangeNotification object:nil];
        [self recordEvent:@"startup" details:@{@"version":WDGVersion,@"build":WDGBuildID}];
    }
    return self;
}
- (NSDictionary *)status {
    if (![NSThread isMainThread]) {
        __block NSDictionary *copy=nil;
        dispatch_sync(dispatch_get_main_queue(), ^{copy=[self status];});
        return copy;
    }
    return @{@"version":WDGVersion,@"build":WDGBuildID,@"captureEnabled":@(self.captureEnabled),
             @"snapshot":self.snapshot?:@{},@"task":[self.task copy],@"events":[self.recent copy],
             @"firedCount":@(self.firedCount),@"ioError":self.ioError?:@"",@"storagePath":self.storagePath,@"receipt":self.lastReceipt?:@{},@"transport":[WDGOrderService diagnostics],@"cart":WDGCartDiagnostics(),@"clock":WDGCachedClockStatus(self.serverClock),@"ads":WDGAdsDiagnostics(),@"retryEnabled":@(self.cartRetryEnabled),@"retryWindow":@(self.cartRetryWindow),@"retryMaxCalls":@(WDGDefaultRetryTiming().maxCreateCalls),@"keepAlive":WDGKeepAliveStatus(),@"calibration":WDGServerClockCalibration()};
}
- (void)setAdsEnabled:(BOOL)enabled {
    if(![NSThread isMainThread]){dispatch_async(dispatch_get_main_queue(), ^{[self setAdsEnabled:enabled];});return;}
    WDGAdsSetEnabled(enabled);
    [self persist];
    [self recordEvent:@"ads_toggle" details:@{@"result":enabled?@"on":@"off"}];
    [NSNotificationCenter.defaultCenter postNotificationName:WDGStateDidChange object:self];
}
- (void)refreshServerClock {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self refreshServerClock];});return;}
    self.serverClock=[WDGReadServerClock() copy];
    // A passive display refresh never reconfigures a task or its service.
    [NSNotificationCenter.defaultCenter postNotificationName:WDGStateDidChange object:self];
}
- (void)calibrateServerClockMaxAge:(NSTimeInterval)maxAge completion:(void (^)(void))completion {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self calibrateServerClockMaxAge:maxAge completion:completion];});return;}
    NSDictionary *cal=WDGServerClockCalibration();
    if(maxAge>0&&[cal[@"state"] isEqual:@"ok"]&&[cal[@"fresh"] boolValue]&&[cal[@"ageS"] doubleValue]<=maxAge){
        [self refreshServerClock];if(completion)completion();return;
    }
    __weak WDGCore *weakSelf=self;
    WDGCalibrateServerClock(^(NSDictionary *result){
        WDGCore *core=weakSelf;
        if(core){
            core.serverClock=[WDGReadServerClock() copy];
            [core recordEvent:@"clock_calibrated" details:@{@"result":result[@"state"]?:@"",@"reason":[result[@"state"] isEqual:@"ok"]?[NSString stringWithFormat:@"%+.0f ms ±%.0f ms",[result[@"offsetMs"] doubleValue],[result[@"errorMs"] doubleValue]]:(result[@"reason"]?:@"")}];
            [core applyCalibrationToTask];
            [NSNotificationCenter.defaultCenter postNotificationName:WDGStateDidChange object:core];
        }
        if(completion)completion();
    });
    [NSNotificationCenter.defaultCenter postNotificationName:WDGStateDidChange object:self];
}
// Feed a fresh measured offset to an armed cart task before its warmup. Only
// the due instant moves (same announced server time); retry, lanes and grab
// logic are untouched. A task that fell back after a wall-clock jump stays local.
- (void)applyCalibrationToTask {
    if(![self.task[@"action"] isEqual:@"preheatOnce"]||![self.task[@"state"] isEqual:@"armed"])return;
    if([self.task[@"clockMode"] isEqual:@"local_fallback"])return;
    NSDictionary *fresh=[WDGReadServerClock() copy];
    if(![fresh[@"status"] isEqual:@"measured"]||!WDGNativeClockMode(fresh))return;
    NSDate *announced=[NSDate dateWithTimeIntervalSince1970:[self.task[@"announcedDueAt"] doubleValue]];
    NSString *why=nil;NSDate *freshLocal=WDGLocalDeadlineFromClock(announced,fresh,&why);
    if(!freshLocal)return;
    NSTimeInterval now=NSDate.date.timeIntervalSince1970,newDue=freshLocal.timeIntervalSince1970,oldDue=[self.task[@"dueAt"] doubleValue];
    BOOL wasSynced=WDGSyncedClockStatus(self.task[@"clockMode"]);
    if(wasSynced&&fabs(newDue-oldDue)<0.005){self.task[@"clockSample"]=fresh;return;}
    // Never move a task whose warmup is (almost) due or would be in the past.
    if(now>oldDue-5.5||now>newDue-5.5)return;
    self.task[@"dueAt"]=@(newDue);self.task[@"fireAt"]=@(newDue-5);self.task[@"warmupAt"]=@(newDue-5);
    self.task[@"clockMode"]=@"measured";self.task[@"serverClockOk"]=@YES;
    self.task[@"clockOffsetMs"]=fresh[@"offsetMs"]?:@0;self.task[@"serverOffsetMs"]=self.task[@"clockOffsetMs"];
    self.task[@"clockSource"]=fresh[@"source"]?:@"thor.weidian.com";self.task[@"clockSample"]=fresh;
    self.task[@"clockRawOffsetMs"]=fresh[@"rawOffsetMs"]?:NSNull.null;self.task[@"clockRawMarker"]=fresh[@"updatedAtServerMs"]?:NSNull.null;
    self.task[@"clockSampledAt"]=fresh[@"sampledAt"]?:@0;self.task[@"clockSampledUptime"]=fresh[@"sampledUptime"]?:@0;
    self.task[@"clockGeneration"]=fresh[@"clockGeneration"]?:@0;self.task[@"clockReason"]=fresh[@"reason"]?:@"";
    WDGTaskGateArm(&_taskGate,newDue-5,[self.task[@"lateLimit"] doubleValue]);
    [self.preparedService updateDueAt:freshLocal];
    [self recordEvent:@"clock_adjusted" details:@{@"taskId":self.task[@"id"]?:@"",@"reason":[NSString stringWithFormat:@"主动对时后开抢时刻调整 %+.0f 毫秒",(newDue-oldDue)*1000]}];
    [self persist];
}
- (void)persist {
    // Call only on the main queue. All persisted fields are our own metadata or
    // the adapter's product whitelist, never an NSURLRequest or raw model.
    NSDictionary *payload=@{@"version":WDGVersion,@"build":WDGBuildID,@"captureEnabled":@(self.captureEnabled),@"adsEnabled":@(WDGAdsEnabled()),@"retryEnabled":@(self.cartRetryEnabled),@"retryWindow":@(self.cartRetryWindow),@"snapshot":self.snapshot?:@{},@"task":[self.task copy]};
    NSError *error=nil;
    NSData *json=[NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:&error];
    if (json && [json writeToFile:[self.storagePath stringByAppendingPathComponent:@"state.json"] options:NSDataWritingAtomic error:&error]) {
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions:@0600,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:[self.storagePath stringByAppendingPathComponent:@"state.json"] error:NULL];
    } else if (error) {
        self.ioError=[NSString stringWithFormat:@"state write error %ld",(long)error.code];
        NSLog(@"[WeidianGrab %@] state write error %ld",WDGVersion,(long)error.code);
    }
}
- (void)recordEvent:(NSString *)event details:(NSDictionary *)details {
    if (![NSThread isMainThread]) {
        NSDictionary *copy=[details copy];
        dispatch_async(dispatch_get_main_queue(), ^{[self recordEvent:event details:copy];});return;
    }
    // This explicit key allowlist is also applied to diagnostics from hooks.
    NSSet *allowed=[NSSet setWithArray:@[@"version",@"build",@"stage",@"pageKind",@"source",@"class",@"selector",@"itemCount",@"reason",@"action",@"taskId",@"state",@"latenessMs",@"captureEnabled",@"errorCode",@"result",@"attempt",@"createCalls",@"errorMsg",@"clockMode",@"keepAlive",@"retryWindow"]];
    NSMutableDictionary *safe=[NSMutableDictionary dictionary];
    [details enumerateKeysAndObjectsUsingBlock:^(id key,id value,BOOL *stop){
        if ([allowed containsObject:key] && ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class])) safe[key]=value;
    }];
    NSDictionary *row=@{@"at":@([NSDate date].timeIntervalSince1970),@"event":event?:@"unknown",@"details":safe};
    [self.recent addObject:row];if(self.recent.count>80)[self.recent removeObjectAtIndex:0];
    NSData *json=[NSJSONSerialization dataWithJSONObject:row options:0 error:NULL];
    NSString *path=[self.storagePath stringByAppendingPathComponent:@"events.jsonl"];
    NSNumber *size=[[[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL] objectForKey:NSFileSize];
    if(size.unsignedLongLongValue>1024*1024) {
        NSString *old=[path stringByAppendingString:@".1"];
        [[NSFileManager defaultManager] removeItemAtPath:old error:NULL];
        [[NSFileManager defaultManager] moveItemAtPath:path toPath:old error:NULL];
    }
    int fd=open(path.fileSystemRepresentation,O_WRONLY|O_APPEND|O_CREAT,0600);
    if(fd>=0) {
        if(json) {const uint8_t *p=json.bytes;size_t left=json.length;while(left){ssize_t n=write(fd,p,left);if(n<0&&errno==EINTR)continue;if(n<=0)break;p+=n;left-=(size_t)n;} (void)write(fd,"\n",1);}
        close(fd);
    } else self.ioError=[NSString stringWithFormat:@"event log errno %d",errno];
    [self persist];
    [self syncKeepAlive];
    [[NSNotificationCenter defaultCenter] postNotificationName:WDGStateDidChange object:self];
}
// Keep-alive runs exactly while a task can still act (armed .. sending).
- (void)syncKeepAlive {
    NSString *state=[self.task[@"state"] isKindOfClass:NSString.class]?self.task[@"state"]:@"";
    if([@[@"armed",@"firing",@"preheating",@"waitingSale",@"sending"] containsObject:state])WDGKeepAliveStart();
    else WDGKeepAliveStop();
}
- (void)setCaptureEnabled:(BOOL)enabled {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self setCaptureEnabled:enabled];});return;}
    _captureEnabled=enabled;
    [self recordEvent:@"capture_toggle" details:@{@"captureEnabled":@(enabled)}];
    if(enabled) WDGRefreshTradeSnapshot();
}
- (void)acceptSnapshot:(NSDictionary *)snapshot {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self acceptSnapshot:snapshot];});return;}
    if(!self.captureEnabled)return;
    NSError *err=nil;
    NSData *data=[NSJSONSerialization dataWithJSONObject:snapshot options:0 error:&err];
    NSDictionary *frozen=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
    if(![frozen isKindOfClass:NSDictionary.class]){[self recordEvent:@"snapshot_error" details:@{@"errorCode":@(err.code)}];return;}
    if([self.task[@"action"] isEqual:@"serviceOnce"] && [self.task[@"state"] isEqual:@"armed"] && ![self.task[@"sampleKey"] isEqual:frozen[@"sampleKey"]]) [self cancelTask:@"采集内容或页面已变化"];
    self.snapshot=frozen;
    [self recordEvent:@"snapshot" details:@{@"stage":frozen[@"stage"]?:@"",@"pageKind":frozen[@"pageKind"]?:@"",@"itemCount":@([frozen[@"items"] count])}];
}
- (void)clearSnapshot {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self clearSnapshot];});return;}
    [self cancelTask:@"采集样本已清空"];self.snapshot=@{};WDGCartClear();
    [self recordEvent:@"snapshot_cleared" details:@{}];
}
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal error:(NSError **)error {
    return [self armCartAt:date maximumTotal:maximumTotal concurrentLanes:1 error:error];
}
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal concurrentLanes:(NSUInteger)lanes error:(NSError **)error {
    if(!NSThread.isMainThread){if(error)*error=WGDError(1,@"请在主线程设置任务");return NO;}
    return [self armCartAt:date maximumTotal:maximumTotal concurrentLanes:lanes clockSnapshot:WDGReadServerClock() error:error];
}
- (BOOL)armCartAt:(NSDate *)date maximumTotal:(NSDecimalNumber *)maximumTotal concurrentLanes:(NSUInteger)lanes clockSnapshot:(NSDictionary *)clockSnapshot error:(NSError **)error {
    if(!NSThread.isMainThread){if(error)*error=WGDError(1,@"请在主线程设置任务");return NO;}
    if(lanes!=1&&lanes!=2&&lanes!=4){if(error)*error=WGDError(30,@"并发只支持单路、2 路或 4 路");return NO;}
    NSDictionary *review=[clockSnapshot copy],*fresh=[WDGReadServerClock() copy];
    self.serverClock=fresh;
    NSDate *localDue=date;NSDictionary *chosen=review;
    if(WDGNativeClockMode(review)){
        NSString *reason=nil;
        // Do not convert the Review observation: it may be >5s old by now.
        // Same raw offset + a valid fresh observation preserves exactly what
        // was displayed, without ever silently falling back to local time.
        if(!WDGClockOffsetsWithin(review,fresh,500)||!(localDue=WDGLocalDeadlineFromClock(date,fresh,&reason))){
            if(error)*error=WGDError(31,[NSString stringWithFormat:@"%@；请重新打开确认页核对",reason?:@"微店时钟样本或时差已变化"]);return NO;
        }
        chosen=fresh;
    } else {
        // A Review that explicitly displayed local fallback stays local even
        // if the App has acquired a valid native observation in the meantime.
        NSMutableDictionary *local=[(review?:WDGCachedClockStatus(nil)) mutableCopy];
        local[@"valid"]=@NO;local[@"offsetMs"]=NSNull.null;chosen=[local copy];
    }
    self.cartClockSnapshot=chosen;self.cartLocalDue=localDue;
    self.cartMaximum=maximumTotal;self.cartLanes=lanes;
    BOOL armed=[self armAt:date action:@"preheatOnce" payType:nil error:error];
    self.cartMaximum=nil;self.cartLanes=1;self.cartLocalDue=nil;self.cartClockSnapshot=nil;return armed;
}
- (void)setRetryEnabled:(BOOL)enabled window:(NSTimeInterval)window {
    if(![NSThread isMainThread]){dispatch_async(dispatch_get_main_queue(), ^{[self setRetryEnabled:enabled window:window];});return;}
    self.cartRetryEnabled=enabled;
    if(WDGRetryWindowAllowed(window))self.cartRetryWindow=window;
    // Applies to the next task; an armed task keeps what its confirm sheet showed.
    [self recordEvent:@"retry_setting" details:@{@"result":enabled?@"on":@"off",@"retryWindow":@(self.cartRetryWindow)}];
}
- (BOOL)armAt:(NSDate *)date action:(NSString *)action payType:(NSNumber *)payType error:(NSError **)error {
    if(!NSThread.isMainThread){if(error)*error=WGDError(1,@"请在主线程设置任务");return NO;}
    NSTimeInterval validationNow=NSDate.date.timeIntervalSince1970;
    NSTimeInterval delta=date.timeIntervalSince1970-validationNow;
    if(self.cancellingTask||[@[@"sending",@"unknown"] containsObject:self.task[@"state"]]){if(error)*error=WGDError(3,@"上一笔抢购结果未知，请先到订单列表核对");return NO;}
    BOOL cartTask=[action isEqual:@"preheatOnce"];
    BOOL detailTask=[action isEqual:@"detailOnce"];
    id detailTarget=nil;NSString *detailItemID=nil;
    NSDate *localDue=cartTask?(self.cartLocalDue?:date):date;
    NSTimeInterval localDelta=localDue.timeIntervalSince1970-validationNow;
    NSDecimalNumber *maximum=self.cartMaximum;
    NSString *sampleKey=[(cartTask?WDGCartSnapshotKey():self.snapshot[@"sampleKey"]) copy];
    NSString *reason=nil;
    if(![@[@"reminder",@"dryRun",@"serviceOnce",@"preheatOnce",@"detailOnce"] containsObject:action])reason=@"未知任务类型";
    else if(!isfinite(delta)||delta<2||delta>86400)reason=@"开抢时间需在 2 秒后到 24 小时内";
    else if(detailTask){
        // Same gates as the fire path: visible detail page, readable itemId and
        // an exact void(id,SEL) purchase method. Nothing is stored on disk.
        NSString *detailReason=nil;
        detailTarget=WDGDetailTarget(&detailItemID,&detailReason);
        if(!detailTarget)reason=detailReason?:@"请先打开商品详情页";
    }
    else if([action isEqual:@"serviceOnce"]){
        NSArray *items=self.snapshot[@"items"];
        NSString *price=self.snapshot[@"totalPrice"];
        if(items.count==0||price.length==0)reason=@"请先进入订单确认页采集商品、规格及金额";
        else if(!payType)reason=@"请选择从当前确认页读取的提交按钮";
        else {
            NSString *bindingReason=nil;
            if(!WDGInterfaceTargetReady(sampleKey,payType,&bindingReason)) reason=bindingReason?:@"当前页面尚未完成验证";
        }
    }
    else if(cartTask){
        if(!sampleKey.length||WDGCartSelectedLines().count==0)reason=@"请先在购物车勾选商品，或在面板里手动指定";
        else if(![maximum isKindOfClass:NSDecimalNumber.class]||[maximum isEqual:NSDecimalNumber.notANumber]||[maximum compare:NSDecimalNumber.zero]!=NSOrderedDescending)reason=@"最高实付需大于 0";
        else {
            NSString *preheatReason=nil;
            if(![WDGOrderService preheatReady:&preheatReason])reason=preheatReason?:@"下单接口未就绪，请稍后再试";
        }
    }
    if(detailTask && delta>590)reason=@"详情页直提只支持 10 分钟内开抢";
    if([action isEqual:@"serviceOnce"] && delta>590)reason=@"此模式只支持 10 分钟内开抢";
    if(cartTask&&(!isfinite(delta)||delta<2||delta>43200||!isfinite(localDelta)||localDelta<2||localDelta>43200))
        reason=@"开抢时间需在 2 秒后到 12 小时内（按校准后的时间计算）";
    if(reason){if(error)*error=WGDError(2,reason);return NO;}
    WDGOrderService *prepared=nil;
    BOOL retryOn=self.cartRetryEnabled;NSTimeInterval retryWindow=self.cartRetryWindow;
    if([action isEqual:@"serviceOnce"]){
        prepared=WDGPrepareObservedInterface(sampleKey,payType,error);
        if(!prepared)return NO;
    } else if(cartTask){
        prepared=[self preparePreheatWithPayType:nil error:error];
        if(!prepared||![prepared.sampleKey isEqual:sampleKey]||
           ![prepared configureConcurrentLanes:self.cartLanes error:error]||
           ![prepared configureRetryEnabled:retryOn window:retryWindow error:error]||
           ![prepared configureCartDueAt:localDue maximumTotal:maximum error:error]){
            if(prepared&&![prepared.sampleKey isEqual:sampleKey]&&error)*error=WGDError(21,@"购物车勾选已变化，请重新确认");
            return NO;
        }
    }
    [self cancelTask:@"新任务替代旧任务"];
    if([@[@"sending",@"unknown"] containsObject:self.task[@"state"]]){if(error)*error=WGDError(3,@"上一笔抢购已发出下单请求，请先到订单列表核对");return NO;}
    if((cartTask&&![sampleKey isEqual:WDGCartSnapshotKey()])||([action isEqual:@"serviceOnce"]&&![sampleKey isEqual:self.snapshot[@"sampleKey"]])){if(error)*error=WGDError(21,@"商品已变化，请重新确认");return NO;}
    if(detailTask){
        NSString *nowItemID=nil,*nowReason=nil;
        id nowTarget=WDGDetailTarget(&nowItemID,&nowReason);
        if(!nowTarget||![nowItemID isEqualToString:detailItemID]){if(error)*error=WGDError(21,nowReason?:@"详情页商品已变化，请重新确认");return NO;}
        detailTarget=nowTarget;detailItemID=nowItemID;
    }
    NSTimeInterval armedAt=NSDate.date.timeIntervalSince1970,armedMono=WDGMonotonicSeconds();
    NSTimeInterval dueTS=localDue.timeIntervalSince1970;
    if(cartTask&&(date.timeIntervalSince1970-armedAt<2||date.timeIntervalSince1970-armedAt>43200||dueTS-armedAt<2||dueTS-armedAt>43200)){
        if(error)*error=WGDError(2,@"开抢时间已过或超出 12 小时，请重新选择");return NO;
    }
    self.preparedService=prepared;self.lastReceipt=nil;
    NSTimeInterval fireAt=cartTask?dueTS-5:dueTS;
    self.task=[@{@"id":NSUUID.UUID.UUIDString,@"state":@"armed",@"action":action,@"sampleKey":sampleKey?:@"",@"payType":cartTask?NSNull.null:(payType?:NSNull.null),@"announcedDueAt":@(date.timeIntervalSince1970),@"dueAt":@(dueTS),@"fireAt":@(fireAt),@"armedAt":@(armedAt),@"armedMono":@(armedMono)} mutableCopy];
    // How late a tick may still fire: cart = T-5 preheat + the retry window, so
    // a phone that slept through due fires on wake while still inside it.
    NSTimeInterval lateLimit=cartTask?5+(retryOn?retryWindow:5):(detailTask?WDGDetailLateLimit:2);
    self.task[@"lateLimit"]=@(lateLimit);
    // The controller stays memory-only (weak) and the item id is the only
    // detail-page fact written to task metadata.
    self.detailController=detailTask?detailTarget:nil;
    self.detailPollAttempts=0;self.detailFiredAt=0;self.detailPausedSeconds=0;self.detailPauseLogged=NO;
    self.detailFinished=NO;self.detailSawNewSample=NO;self.detailLastStage=nil;
    self.detailSawSample=NO;self.detailOnlyQuickRequest=YES;
    self.detailSkuSeen=NO;
    if(detailTask)self.task[@"detailItemId"]=detailItemID?:@"";    if(cartTask){
        NSDictionary *clock=self.cartClockSnapshot?:WDGCachedClockStatus(nil);BOOL native=WDGNativeClockMode(clock);
        self.task[@"warmupAt"]=@(fireAt);
        self.task[@"maximumTotal"]=maximum.stringValue;self.task[@"concurrentLanes"]=@(self.cartLanes);
        self.task[@"retryEnabled"]=@(retryOn);self.task[@"retryWindow"]=@(retryWindow);
        self.task[@"retryMaxCalls"]=@(WDGDefaultRetryTiming().maxCreateCalls);
        self.task[@"clockMode"]=native?clock[@"status"]:@"local";
        self.task[@"clockOffsetMs"]=native?clock[@"offsetMs"]:@0;
        self.task[@"clockSource"]=clock[@"source"]?:@"none";
        self.task[@"clockRawMarker"]=clock[@"updatedAtServerMs"]?:NSNull.null;
        self.task[@"clockRawOffsetMs"]=clock[@"rawOffsetMs"]?:NSNull.null;
        self.task[@"clockSampledAt"]=clock[@"sampledAt"]?:@0;
        self.task[@"clockSampledUptime"]=clock[@"sampledUptime"]?:@0;
        self.task[@"clockGeneration"]=clock[@"clockGeneration"]?:@0;
        self.task[@"clockSample"]=clock;self.task[@"clockReason"]=clock[@"reason"]?:@"";
        self.task[@"serverOffsetMs"]=self.task[@"clockOffsetMs"];self.task[@"serverClockOk"]=@(native);
    }
    // Inside the last five seconds, start the same one warmup immediately.
    // Persist the exact T-5 instant; do not add an early Create or a retry.
    WDGTaskGateArm(&_taskGate,cartTask?MAX(armedAt,fireAt):fireAt,lateLimit);
    self.timer=[NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self recordEvent:@"task_armed" details:@{@"taskId":self.task[@"id"],@"action":action}];
    return YES;
}
// This only freezes a local request; submitTask owns Confirm/Create dispatch.
- (WDGOrderService *)preparePreheatWithPayType:(NSNumber *)payType error:(NSError **)error {
    NSString *key=[WDGCartSnapshotKey() copy];
    if(!key.length){if(error)*error=WGDError(20,@"请先在购物车勾选商品，或在面板里手动指定");return nil;}
    id request=WDGCartBuildRequest(error);
    if(!request)return nil;
    if(![key isEqual:WDGCartSnapshotKey()]){if(error)*error=WGDError(21,@"购物车勾选已变化，请重新确认");return nil;}
    WDGOrderService *service=[WDGOrderService preparePreheatRequest:request sampleKey:key payType:payType error:error];
    if(service&&![key isEqual:WDGCartSnapshotKey()]){if(error)*error=WGDError(21,@"购物车勾选已变化，请重新确认");return nil;}
    return service;
}
- (void)tick:(NSTimer *)timer {
    if(timer!=self.timer){[timer invalidate];return;}
    if(![self.task[@"state"] isEqual:@"armed"]){[timer invalidate];self.timer=nil;return;}
    BOOL cartTask=[self.task[@"action"] isEqual:@"preheatOnce"];
    if(cartTask)[self checkClockConsistency:nil];
    if(![self.task[@"state"] isEqual:@"armed"])return;
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;
    // Only the page-bound detail task needs the UI: it pauses (never cancels)
    // while the App is inactive and fires once it is active again.
    BOOL paused=[self.task[@"action"] isEqual:@"detailOnce"]&&UIApplication.sharedApplication.applicationState!=UIApplicationStateActive;
    WDGTickDecision decision=WDGTaskGateTick(&_taskGate,now,paused);
    if(decision==WDGTickWait&&!cartTask)return;
    if(decision==WDGTickPaused){
        if(![self.task[@"reason"] isEqual:@"已到点，回到微店商品页后继续"]){
            self.task[@"reason"]=@"已到点，回到微店商品页后继续";
            [self recordEvent:@"detail_paused" details:@{@"taskId":self.task[@"id"]?:@""}];
        }
        return;
    }
    if(decision==WDGTickExpired){[self cancelTask:[NSString stringWithFormat:@"恢复运行时已超过开抢窗口（%.0f 秒），未提交",[self.task[@"lateLimit"] doubleValue]]];return;}
    if(decision==WDGTickIdle){[timer invalidate];self.timer=nil;return;}
    if(cartTask&&decision==WDGTickWait)[self maybePreSaleCalibration:now];
    if(decision==WDGTickWait)return;
    if(cartTask&&WDGSyncedClockStatus(self.task[@"clockMode"])){
        // Fire-time recheck never cancels: a valid moved offset re-targets the
        // local due time, an unusable sample keeps the offset frozen at arm.
        NSDictionary *fresh=[WDGReadServerClock() copy];self.serverClock=fresh;
        NSDate *announced=[NSDate dateWithTimeIntervalSince1970:[self.task[@"announcedDueAt"] doubleValue]];
        NSString *why=nil;NSDate *freshLocal=WDGLocalDeadlineFromClock(announced,fresh,&why);
        if(freshLocal&&!WDGClockOffsetsWithin(self.task[@"clockSample"],fresh,500)){
            self.task[@"dueAt"]=@(freshLocal.timeIntervalSince1970);self.task[@"clockSample"]=fresh;
            self.task[@"clockOffsetMs"]=fresh[@"offsetMs"]?:@0;self.task[@"serverOffsetMs"]=self.task[@"clockOffsetMs"];
            [self.preparedService updateDueAt:freshLocal];
            [self recordEvent:@"clock_adjusted" details:@{@"taskId":self.task[@"id"]?:@"",@"reason":@"微店时差已更新，按新样本执行"}];
        } else if(!freshLocal){
            [self recordEvent:@"clock_recheck" details:@{@"taskId":self.task[@"id"]?:@"",@"reason":[NSString stringWithFormat:@"%@；沿用设定时的时差",why?:@"样本不可用"]}];
        }
        if(![self.task[@"state"] isEqual:@"armed"])return;
    }
    if([self.task[@"action"] isEqual:@"preheatOnce"] && ![self.task[@"sampleKey"] isEqual:WDGCartSnapshotKey()]){[self cancelTask:@"购物车商品、规格或数量已变化，已取消"];return;}
    NSTimeInterval late=now-[self.task[@"fireAt"] doubleValue];
    [self.timer invalidate];self.timer=nil;
    NSString *action=self.task[@"action"],*firedTaskID=[self.task[@"id"] copy];
    self.task[@"state"]=@"firing";
    [self recordEvent:@"timer_fired" details:@{@"action":action,@"taskId":firedTaskID,@"latenessMs":@(late*1000)}];
    if(![self.task[@"id"] isEqual:firedTaskID]||![self.task[@"state"] isEqual:@"firing"])return;
    if([action isEqual:@"detailOnce"]){[self fireDetailPurchase];return;}
    if(WDGActionIsInterface(action.UTF8String)){
        NSError *error=nil;NSString *taskID=[self.task[@"id"] copy];
        self.task[@"state"]=[action isEqual:@"preheatOnce"]?@"preheating":@"sending";
        self.task[@"reason"]=[action isEqual:@"preheatOnce"]?@"正在确认订单，尚未下单":@"正在提交订单，等待结果";
        [self recordEvent:@"interface_send" details:@{@"taskId":taskID}];
        __weak WDGCore *weakSelf=self;
        if(![self.task[@"id"] isEqual:taskID]||![@[@"preheating",@"sending"] containsObject:self.task[@"state"]]||!self.preparedService)return;
        BOOL sent=[self.preparedService submitTask:taskID completion:^(NSDictionary *receipt){[weakSelf completeReply:receipt taskID:taskID];} error:&error];
        if(![self.task[@"id"] isEqual:taskID])return;
        if(!sent&&[@[@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]]){self.task[@"state"]=@"failed";self.task[@"reason"]=error.localizedDescription?:@"订单参数校验未通过，未提交";self.preparedService=nil;[self recordEvent:@"interface_not_sent" details:@{@"taskId":taskID,@"reason":self.task[@"reason"]}];}
        else if(sent&&[@[@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]]){
            // Backstop only: the service ends itself at due + window. Cover the
            // whole window plus one wave timeout and a margin.
            NSTimeInterval window=[self.task[@"retryEnabled"] boolValue]?[self.task[@"retryWindow"] doubleValue]:5;
            NSTimeInterval backstop=[action isEqual:@"preheatOnce"]?[self.task[@"dueAt"] doubleValue]-NSDate.date.timeIntervalSince1970+window+WDGDefaultRetryTiming().waveTimeout+30:35;
            self.replyTimeout=[NSTimer timerWithTimeInterval:MAX(35,backstop) target:self selector:@selector(replyTimedOut:) userInfo:taskID repeats:NO];
            [NSRunLoop.mainRunLoop addTimer:self.replyTimeout forMode:NSRunLoopCommonModes];
        }
    } else {
        self.firedCount++;
        self.task[@"state"]=@"fired";
        self.task[@"reason"]=[action isEqual:@"dryRun"]?@"演练完成，未发出请求":@"已到设定时间";
        [self recordEvent:@"local_task_complete" details:@{@"action":action,@"taskId":self.task[@"id"]}];
        [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];
        WDGShowOverlay();
    }
}
// detailOnce fire path. The page's own 立即购买 is the only action taken here;
// the resulting confirmation page is the only thing ever submitted, and only
// after the adapter publishes a sample newer than this trigger.
- (void)fireDetailPurchase {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self fireDetailPurchase];});return;}
    if(![self.task[@"action"] isEqual:@"detailOnce"]||![self.task[@"state"] isEqual:@"firing"])return;
    NSString *taskID=[self.task[@"id"] copy];
    NSString *expected=[self.task[@"detailItemId"] isKindOfClass:NSString.class]?self.task[@"detailItemId"]:@"";
    id controller=self.detailController;
    self.detailFinished=NO;self.detailSawNewSample=NO;self.detailLastStage=nil;
    self.detailSawSample=NO;self.detailOnlyQuickRequest=YES;
    self.detailSkuSeen=NO;
    // Unconditional attempt marker: a field log without this row means the fire
    // callback itself never reached the detail path.
    [self recordEvent:@"detail_fire" details:@{@"taskId":taskID?:@"",@"action":@"detailOnce",@"state":self.task[@"state"]?:@"",@"result":@"attempt"}];
    NSString *reason=nil;NSNumber *errorCode=nil;
    if(!controller){reason=@"详情页实例已释放，未提交";errorCode=@40;}
    else if(!WDGDetailIsPage(controller)){reason=@"详情页对象已失效，未提交";errorCode=@41;}
    else {
        SEL selector=NSSelectorFromString(@"itemId");
        Method method=WDGDetailInstanceMethod(controller,selector,2);
        if(!method||!WDGDetailMethodReturns(method,'@')||!WDGDetailMethodArgument(method,1,':')){reason=@"读取商品 ID 失败，未提交";errorCode=@42;}
        else {
            id value=nil;
            @try{value=((id(*)(id,SEL))objc_msgSend)(controller,selector);}
            @catch(__unused NSException *exception){reason=@"读取商品 ID 出错，未提交";errorCode=@43;}
            if(!reason){
                if(![value isKindOfClass:NSString.class]||![(NSString *)value length]){reason=@"商品 ID 为空，未提交";errorCode=@44;}
                else if(expected.length&&![(NSString *)value isEqualToString:expected]){reason=@"详情页商品已变化，未提交";errorCode=@45;}
            }
        }
    }
    if(!reason&&!WDGDetailPurchaseReady(controller)){reason=@"立即购买接口不匹配，未提交";errorCode=@46;}
    if(reason){
        self.task[@"state"]=@"failed";
        self.task[@"reason"]=reason;
        self.preparedService=nil;self.detailController=nil;
        [self recordEvent:@"detail_fire" details:@{@"taskId":taskID?:@"",@"action":@"detailOnce",@"state":@"rejected",@"result":@"rejected",@"reason":reason,@"errorCode":errorCode?:@0}];
        [self recordEvent:@"detail_not_fired" details:@{@"taskId":taskID?:@"",@"reason":reason}];
        [self finishDetailWithResult:@"failed" reason:reason];
        return;
    }
    self.task[@"state"]=@"preheating";
    self.task[@"reason"]=@"已点立即购买，等待确认页";
    self.detailPollAttempts=0;self.detailFiredAt=NSDate.date.timeIntervalSince1970;
    // Hand the key back to the app before the click so any sheet or push the
    // app presents lands in its own window hierarchy instead of over the panel.
    UIWindow *appWindow=[self handBackKeyWindowForDetailFire];
    [self recordEvent:@"detail_purchase" details:@{@"taskId":taskID?:@"",@"state":self.task[@"state"]?:@"",@"class":appWindow?NSStringFromClass(appWindow.class):@""}];
    @try{((void(*)(id,SEL))objc_msgSend)(controller,NSSelectorFromString(@"handlePurchaseOperation"));}
    @catch(__unused NSException *exception){
        self.task[@"state"]=@"failed";
        self.task[@"reason"]=@"立即购买调用异常，未提交";
        [self recordEvent:@"detail_not_fired" details:@{@"taskId":taskID?:@"",@"reason":self.task[@"reason"]}];
        [self finishDetailWithResult:@"failed" reason:self.task[@"reason"]];
        return;
    }
    if(![self.task[@"id"] isEqual:taskID]||![self.task[@"state"] isEqual:@"preheating"])return;
    // A synchronous alert (未开售/已售罄) must fail here, not after three seconds.
    UIAlertController *alert=WDGDetailVisibleAlert();
    if(alert){[self failDetailOnAlert:alert];return;}
    self.detailPoll=[NSTimer timerWithTimeInterval:WDGDetailPollInterval target:self selector:@selector(detailPollTick:) userInfo:taskID repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.detailPoll forMode:NSRunLoopCommonModes];
}
// The sheet is observed, never operated: no spec option and no sheet button is
// ever touched, because the user has to choose the spec themselves (the page
// pre-selects nothing and every choice costs a server round trip). The first
// sight of a visible sheet latches the 25 s window and rewrites the running
// reason, which is what the panel shows while the task waits.
- (void)observeDetailSkuLayer {
    // Once latched, the extended window and the waiting copy are already in
    // force; there is nothing left to detect, so the per-probe tree walk stops.
    if(self.detailSkuSeen)return;
    UIView *layer=WDGDetailVisibleSkuLayer();
    if(!layer)return;
    self.detailSkuSeen=YES;
    self.task[@"reason"]=@"请选择规格，选完自动提交";
    [self recordEvent:@"detail_sku" details:@{@"result":@"waiting",@"class":NSStringFromClass(layer.class)?:@""}];
}
// 120 probes at 0.05s (six seconds), extended to 25 s from the same trigger as
// soon as a spec sheet is observed. Every probe looks for an app alert first and
// ends the task the moment one appears. A sample is usable only when it reports
// stage=confirmed, was published after the purchase trigger and carries exactly
// one payment option. A request-stage sample is never submitted: it is missing
// the server-side amount confirmation.
- (void)detailPollTick:(NSTimer *)timer {
    if(timer!=self.detailPoll){[timer invalidate];return;}
    NSString *taskID=[timer.userInfo isKindOfClass:NSString.class]?(NSString *)timer.userInfo:nil;
    if(!taskID||![self.task[@"id"] isEqual:taskID]){[timer invalidate];self.detailPoll=nil;return;}
    if(![self.task[@"action"] isEqual:@"detailOnce"]||![self.task[@"state"] isEqual:@"preheating"]){[timer invalidate];self.detailPoll=nil;[self finishDetailWithResult:@"failed" reason:@"任务状态已变化，停止等待确认页"];return;}
    if(UIApplication.sharedApplication.applicationState!=UIApplicationStateActive){
        // Pause, never cancel: the page needs the UI, so wait until it is back.
        self.detailPausedSeconds+=WDGDetailPollInterval;
        if(!self.detailPauseLogged){self.detailPauseLogged=YES;self.task[@"reason"]=@"微店不在前台，等待回到商品页继续";[self recordEvent:@"detail_paused" details:@{@"taskId":taskID}];}
        return;
    }
    self.detailPauseLogged=NO;
    UIAlertController *alert=WDGDetailVisibleAlert();
    if(alert){[self failDetailOnAlert:alert];return;}
    // Detect the spec sheet before the snapshot is read. Nothing in the sheet is
    // ever touched: the user picks the spec, and the task only waits for the
    // confirmation page that follows. A visible sheet extends the window.
    [self observeDetailSkuLayer];
    if(![self.task[@"id"] isEqual:taskID]||![self.task[@"state"] isEqual:@"preheating"])return;
    NSDictionary *snapshot=self.snapshot?:@{};
    NSString *sampleKey=[snapshot[@"sampleKey"] isKindOfClass:NSString.class]?snapshot[@"sampleKey"]:nil;
    NSString *baseline=[self.task[@"sampleKey"] isKindOfClass:NSString.class]?self.task[@"sampleKey"]:@"";
    NSNumber *capturedAt=[snapshot[@"capturedAt"] isKindOfClass:NSNumber.class]?snapshot[@"capturedAt"]:nil;
    NSString *stage=[snapshot[@"stage"] isKindOfClass:NSString.class]?snapshot[@"stage"]:@"";
    NSString *pageKind=[snapshot[@"pageKind"] isKindOfClass:NSString.class]?snapshot[@"pageKind"]:@"";
    // pageKind is not a gate: the quick order page (pageKind=quick) and the
    // regular confirmation page publish the same stage and are accepted by the
    // same criteria. Only stage, publish stamp and payment options decide.
    BOOL submittable=WDGDetailSampleSubmittable(stage,capturedAt,self.detailFiredAt);
    BOOL newSample=sampleKey.length>0&&(baseline.length==0||![sampleKey isEqualToString:baseline]);
    if(sampleKey.length){
        self.detailSawSample=YES;
        if(!([pageKind isEqual:@"quick"]&&[stage isEqual:@"request"]))self.detailOnlyQuickRequest=NO;
    }
    if(newSample){self.detailSawNewSample=YES;self.detailLastStage=stage.length?stage:@"none";}
    NSArray *options=[snapshot[@"payOptions"] isKindOfClass:NSArray.class]?snapshot[@"payOptions"]:@[];
    if(newSample&&submittable){
        NSNumber *payType=options.count==1&&[options.firstObject isKindOfClass:NSDictionary.class]?((NSDictionary *)options.firstObject)[@"type"]:nil;
        [timer invalidate];self.detailPoll=nil;
        [self recordEvent:@"detail_poll" details:@{@"taskId":taskID,@"result":[NSString stringWithFormat:@"%@/%@/payOptions:%lu",pageKind.length?pageKind:@"none",stage,(unsigned long)options.count],@"stage":stage,@"pageKind":pageKind,@"class":WDGDetailFrontClassName()}];
        if(options.count>1){[self failDetailTask:[NSString stringWithFormat:@"未提交：确认页有 %lu 种支付方式，无法自动选择",(unsigned long)options.count] result:@"failed"];return;}
        if(![payType isKindOfClass:NSNumber.class]){[self failDetailTask:@"未提交：确认页没有给出可用的支付方式" result:@"failed"];return;}
        [self submitDetailSample:sampleKey payType:payType];
        return;
    }
    // Six seconds from the trigger while the page goes straight to a
    // confirmation page; twenty-five seconds once a spec sheet was seen, because
    // choosing a spec is interactive and server-backed. The deadline is derived
    // from the original firedAt and is never restarted.
    self.detailPollAttempts++;
    NSTimeInterval elapsed=NSDate.date.timeIntervalSince1970-self.detailFiredAt-self.detailPausedSeconds;
    BOOL expired=self.detailSkuSeen?elapsed>=WDGDetailSkuWaitSeconds:self.detailPollAttempts>=WDGDetailPollTicks;
    if(expired){
        [timer invalidate];self.detailPoll=nil;
        if(self.detailSkuSeen)[self recordEvent:@"detail_sku" details:@{@"result":@"timeout"}];
        [self failDetailTask:[self detailTimeoutReason] result:@"timeout"];
        return;
    }
    // One sample per ten ticks keeps the event log readable: at most 11 rows for
    // the six-second window, 50 while a spec sheet holds the 25-second window.
    // request-stage samples are reported, never submitted.
    if(self.detailPollAttempts%WDGDetailPollEventEvery==0)
        [self recordEvent:@"detail_poll" details:@{@"taskId":taskID,@"result":WDGDetailPollStatusFor(sampleKey,pageKind,stage,capturedAt,self.detailFiredAt),@"stage":stage.length?stage:@"none",@"pageKind":pageKind,@"class":WDGDetailFrontClassName()}];
}
// Timeout copy names what was actually observed: a spec sheet turns the wait
// into a 25-second choice window, an app alert is handled before it gets here, a
// quick page without confirmOrderDO says so explicitly, a changed page reports
// its real stage, and only a page that never moved reports the six-second case.
- (NSString *)detailTimeoutReason {
    if(self.detailSkuSeen)
        return @"未提交：等待规格选择超时（25 秒）";
    NSString *stage=self.detailLastStage.length?self.detailLastStage:@"none";
    if(self.detailSawNewSample&&[stage isEqual:@"confirmed"])
        return @"未提交：确认页数据早于开抢时刻";
    if(self.detailSawSample&&self.detailOnlyQuickRequest)
        return @"未提交：确认页已出现，但订单数据未返回";
    if(self.detailSawNewSample)
        return [NSString stringWithFormat:@"未提交：页面状态异常（%@）",stage];
    return [NSString stringWithFormat:@"未提交：点了立即购买但 %lu 秒内没有出现确认页",(unsigned long)WDGDetailPollSeconds];
}
// The app answered with its own alert (未开售/已售罄/限购). An alert is never a
// confirmation page: report its text and stop immediately.
- (void)failDetailOnAlert:(UIAlertController *)alert {
    [self.detailPoll invalidate];self.detailPoll=nil;
    NSString *reason=WDGDetailAlertReason(alert);
    [self recordEvent:@"detail_poll" details:@{@"taskId":self.task[@"id"]?:@"",@"result":@"appAlert",@"class":NSStringFromClass(alert.class)?:@"",@"reason":reason}];
    [self failDetailTask:reason result:@"appAlert"];
}
// Exactly one terminal row per detailOnce task, whichever path ends it first.
- (void)finishDetailWithResult:(NSString *)result reason:(NSString *)reason {
    if(self.detailFinished)return;
    self.detailFinished=YES;
    [self recordEvent:@"detail_finish" details:@{@"taskId":self.task[@"id"]?:@"",@"action":@"detailOnce",@"state":self.task[@"state"]?:@"",@"result":result?:@"failed",@"reason":reason?:@""}];
}
// The panel keeps its own pass-through window key while it is on screen. Give
// the key back to the app before the page's 立即购买. Failures are ignored: the
// purchase must never depend on this.
- (UIWindow *)handBackKeyWindowForDetailFire {
    @try {
        NSArray<UIWindow *> *all=WDGDetailWindows();
        for(UIWindow *window in all)
            if(window.isKeyWindow&&WDGDetailPluginWindow(window))[window resignKeyWindow];
        NSMutableArray<UIWindow *> *app=[NSMutableArray array];
        for(UIWindow *window in all)if(WDGDetailAppWindow(window))[app addObject:window];
        NSMutableArray<UIWindow *> *preferred=[NSMutableArray array];
        for(UIWindow *window in app)if(window.rootViewController)[preferred addObject:window];
        UIWindow *target=WDGDetailLowestAppWindow(preferred.count?preferred:app);
        if(target&&!target.isKeyWindow)[target makeKeyWindow];
        return target;
    } @catch(__unused NSException *exception) { return nil; }
}
- (void)failDetailTask:(NSString *)reason {
    [self failDetailTask:reason result:@"failed"];
}
- (void)failDetailTask:(NSString *)reason result:(NSString *)result {
    if(![self.task[@"action"] isEqual:@"detailOnce"])return;
    if(![@[@"firing",@"preheating"] containsObject:self.task[@"state"]])return;
    self.task[@"state"]=@"failed";
    self.task[@"reason"]=reason?:@"未拿到确认页数据，未提交";
    self.preparedService=nil;self.detailController=nil;
    [self recordEvent:@"detail_failed" details:@{@"taskId":[self.task[@"id"] copy],@"reason":self.task[@"reason"]}];
    [self finishDetailWithResult:result?:@"failed" reason:self.task[@"reason"]];
}
// The fresh sample is bound exactly like serviceOnce: prepare observed
// interface, then submitTask. A rejected arm or a rejected submit ends the task.
- (void)submitDetailSample:(NSString *)sampleKey payType:(NSNumber *)payType {
    NSString *taskID=[self.task[@"id"] copy];
    if(![self.task[@"action"] isEqual:@"detailOnce"]||![self.task[@"state"] isEqual:@"preheating"])return;
    NSError *error=nil;
    WDGOrderService *service=WDGPrepareObservedInterface(sampleKey,payType,&error);
    if(!service){[self failDetailTask:error.localizedDescription?:@"确认页参数未就绪，未提交"];return;}
    self.preparedService=service;self.lastReceipt=nil;
    self.task[@"state"]=@"sending";
    self.task[@"reason"]=@"已点立即购买，正在提交订单";
    [self recordEvent:@"detail_submit" details:@{@"taskId":taskID?:@""}];
    __weak WDGCore *weakSelf=self;
    BOOL sent=[service submitTask:taskID completion:^(NSDictionary *receipt){[weakSelf completeReply:receipt taskID:taskID];} error:&error];
    if(![self.task[@"id"] isEqual:taskID])return;
    if(!sent&&[@[@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]]){
        self.task[@"state"]=@"failed";
        self.task[@"reason"]=error.localizedDescription?:@"订单参数校验未通过，未提交";
        self.preparedService=nil;
        [self recordEvent:@"detail_not_sent" details:@{@"taskId":taskID?:@"",@"reason":self.task[@"reason"]}];
    } else if(sent&&[@[@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]]){
        self.replyTimeout=[NSTimer timerWithTimeInterval:35 target:self selector:@selector(replyTimedOut:) userInfo:taskID repeats:NO];
        [NSRunLoop.mainRunLoop addTimer:self.replyTimeout forMode:NSRunLoopCommonModes];
    }
    // ok means "the one allowed submit was handed to the service"; the final
    // order result still arrives through interface_result.
    [self finishDetailWithResult:[@[@"failed",@"cancelled"] containsObject:self.task[@"state"]?:@""]?@"failed":@"ok" reason:self.task[@"reason"]];
}
- (void)cancelTask:(NSString *)reason {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self cancelTask:reason];});return;}
    if(self.cancellingTask)return;
    self.cancellingTask=YES;
    WDGTaskGateCancel(&_taskGate);
    [self.timer invalidate];self.timer=nil;
    [self.detailPoll invalidate];self.detailPoll=nil;
    NSString *taskID=[self.task[@"id"] copy];
    WDGOrderService *service=self.preparedService;
    BOOL stopped=service?[service cancelBeforeCreate]:![@[@"sending",@"unknown"] containsObject:self.task[@"state"]];
    if(!stopped){
        // Requests already sent cannot be revoked, but no further wave is sent.
        // The service reports cancelled, or unknown while a request is in flight.
        [service stopRetrying:reason];
        if([self.task[@"id"] isEqual:taskID]&&[@[@"preheating",@"waitingSale",@"sending",@"unknown"] containsObject:self.task[@"state"]]){
            self.task[@"reason"]=[NSString stringWithFormat:@"%@；已发出的下单请求无法撤回，请到微店订单列表核对",self.task[@"reason"]?:@"已停止重试"];
            [self recordEvent:@"cancel_after_send" details:@{@"taskId":taskID?:@""}];
        }
        self.cancellingTask=NO;return;
    }
    [self.replyTimeout invalidate];self.replyTimeout=nil;
    if(self.preparedService==service)self.preparedService=nil;
    if([self.task[@"id"] isEqual:taskID]&&[@[@"armed",@"firing",@"preheating",@"waitingSale"] containsObject:self.task[@"state"]]){
        self.task[@"state"]=@"cancelled";self.task[@"reason"]=reason?:@"已手动取消";
        [self recordEvent:@"task_cancelled" details:@{@"reason":self.task[@"reason"],@"taskId":taskID?:@""}];
        if([self.task[@"action"] isEqual:@"detailOnce"])[self finishDetailWithResult:@"cancelled" reason:self.task[@"reason"]];
    }
    self.cancellingTask=NO;
}
- (void)completeReply:(NSDictionary *)receipt taskID:(NSString *)taskID {
    if(!NSThread.isMainThread){NSDictionary *copy=[receipt copy];dispatch_async(dispatch_get_main_queue(), ^{[self completeReply:copy taskID:taskID];});return;}
    if(![self.task[@"id"] isEqual:taskID]||![@[@"preheating",@"waitingSale",@"sending",@"unknown"] containsObject:self.task[@"state"]])return;
    NSString *state=receipt[@"state"];
    [self copyRetryFields:receipt];
    if(![receipt[@"terminal"] boolValue]){
        NSArray *stages=@[@"preheating",@"waitingSale",@"sending"];
        NSUInteger current=[stages indexOfObject:self.task[@"state"]],next=[stages indexOfObject:state?:@""];
        if(current==NSNotFound||next==NSNotFound)return;
        // Re-confirming after due reports an earlier stage: keep the state,
        // still show the newest message.
        if(next>current)self.task[@"state"]=state;
        self.task[@"reason"]=receipt[@"message"]?:@"正在确认订单";
        [self recordEvent:@"interface_stage" details:@{@"taskId":taskID,@"state":self.task[@"state"],@"reason":self.task[@"reason"],@"attempt":self.task[@"attempt"]?:@0,@"createCalls":self.task[@"createCalls"]?:@0,@"errorMsg":self.task[@"lastError"]?:@""}];return;
    }
    if(![@[@"apiSucceeded",@"failed",@"cancelled",@"unknown"] containsObject:state?:@""])state=@"unknown";
    [self.replyTimeout invalidate];self.replyTimeout=nil;
    self.lastReceipt=[receipt copy];
    // Unknown is provisional: keep the service and accept its late final reply.
    if(![state isEqual:@"unknown"])self.preparedService=nil;
    self.task[@"state"]=state;
    self.task[@"reason"]=receipt[@"message"]?:@"结果未知，请核对订单";
    self.task[@"apiSucceeded"]=receipt[@"apiSucceeded"]?:@NO;
    self.task[@"orderCount"]=receipt[@"orderCount"]?:@0;
    [self recordEvent:@"interface_result" details:@{@"taskId":taskID,@"state":state,@"reason":self.task[@"reason"],@"attempt":self.task[@"attempt"]?:@0,@"createCalls":self.task[@"createCalls"]?:@0,@"errorMsg":self.task[@"lastError"]?:@""}];
}
- (void)replyTimedOut:(NSTimer *)timer {
    if(timer!=self.replyTimeout)return;
    self.replyTimeout=nil;
    NSString *taskID=timer.userInfo;
    if(![self.task[@"id"] isEqual:taskID]||![@[@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]])return;
    [self.preparedService expireUnresolvedTask:taskID];
    if([@[@"preheating",@"waitingSale"] containsObject:self.task[@"state"]]){[self cancelTask:@"确认订单超时，未提交"];return;}
    if(![self.task[@"state"] isEqual:@"sending"])return;
    self.task[@"state"]=@"unknown";self.task[@"reason"]=@"下单请求暂未返回，可能已下单，请到订单列表核对";
    [self recordEvent:@"interface_timeout" details:@{@"taskId":taskID}];
}
- (void)copyRetryFields:(NSDictionary *)receipt {
    for(NSString *key in @[@"attempt",@"createCalls",@"confirmCalls",@"retryWindowEndsAt",@"lastErrorCode",@"pendingRequests"])
        if([receipt[key] isKindOfClass:NSNumber.class])self.task[key]=receipt[key];
    if([receipt[@"lastError"] isKindOfClass:NSString.class])self.task[@"lastError"]=receipt[@"lastError"];
}
- (BOOL)taskAlive {
    return [@[@"armed",@"firing",@"preheating",@"waitingSale",@"sending"] containsObject:self.task[@"state"]?:@""];
}
- (void)enteredBackground:(NSNotification *)n {
    if(![self taskAlive])return;
    NSDictionary *keep=WDGKeepAliveStatus();
    [self recordEvent:@"app_background" details:@{@"taskId":self.task[@"id"]?:@"",@"state":self.task[@"state"]?:@"",@"keepAlive":keep[@"mode"]?:@"off"}];
}
- (void)enteringForeground:(NSNotification *)n {
    if(![self taskAlive])return;
    if([self.task[@"action"] isEqual:@"preheatOnce"])[self checkClockConsistency:nil];
    [self recordEvent:@"app_foreground" details:@{@"taskId":self.task[@"id"]?:@"",@"state":self.task[@"state"]?:@""}];
}
// One more active calibration ~45 s before the sale so the offset used at
// the due instant is minutes old at most. Needs >=20 s left (a run takes
// <=12 s and the warmup starts at T-5); skipped if one is under a minute old.
- (void)maybePreSaleCalibration:(NSTimeInterval)now {
    if([self.task[@"preSaleCalibration"] boolValue]||[self.task[@"clockMode"] isEqual:@"local_fallback"])return;
    NSTimeInterval left=[self.task[@"dueAt"] doubleValue]-now;
    if(!(left<=45))return;
    self.task[@"preSaleCalibration"]=@YES;
    if(left<20)return;
    [self calibrateServerClockMaxAge:60 completion:nil];
}
// Wall clock vs a sleep-inclusive monotonic clock. Locking the phone no longer
// looks like a clock change. A real jump (or SignificantTimeChange with a
// jump) invalidates the native sample and falls back to phone time; the task
// keeps running. trigger is non-nil when called from the system notification.
- (void)checkClockConsistency:(NSString *)trigger {
    if(![self taskAlive]||![self.task[@"action"] isEqual:@"preheatOnce"])return;
    NSNumber *armedAt=self.task[@"armedAt"],*armedMono=self.task[@"armedMono"];
    if(![armedAt isKindOfClass:NSNumber.class]||![armedMono isKindOfClass:NSNumber.class])return;
    double wallElapsed=NSDate.date.timeIntervalSince1970-armedAt.doubleValue,monoElapsed=WDGMonotonicSeconds()-armedMono.doubleValue;
    BOOL jumped=!isfinite(wallElapsed)||!isfinite(monoElapsed)||monoElapsed<0||fabs(wallElapsed-monoElapsed)>1.0;
    if(jumped){[self fallBackToLocalClock:[NSString stringWithFormat:@"手机时间跳变约 %.1f 秒",isfinite(wallElapsed-monoElapsed)?wallElapsed-monoElapsed:0]];return;}
    if(trigger)[self recordEvent:@"clock_notice" details:@{@"taskId":self.task[@"id"]?:@"",@"reason":trigger}];
}
- (void)fallBackToLocalClock:(NSString *)reason {
    // Re-baseline first so one jump is handled exactly once.
    self.task[@"armedAt"]=@(NSDate.date.timeIntervalSince1970);self.task[@"armedMono"]=@(WDGMonotonicSeconds());
    NSString *taskID=self.task[@"id"]?:@"";
    if(WDGSyncedClockStatus(self.task[@"clockMode"])){
        NSTimeInterval announced=[self.task[@"announcedDueAt"] doubleValue];
        self.task[@"clockMode"]=@"local_fallback";self.task[@"serverClockOk"]=@NO;
        self.task[@"dueAt"]=@(announced);self.task[@"fireAt"]=@(announced-5);self.task[@"warmupAt"]=@(announced-5);
        if([self.task[@"state"] isEqual:@"armed"])
            WDGTaskGateArm(&_taskGate,MAX(NSDate.date.timeIntervalSince1970,announced-5),[self.task[@"lateLimit"] doubleValue]);
        [self.preparedService updateDueAt:[NSDate dateWithTimeIntervalSince1970:announced]];
    }
    // Diagnostic only: the clock row already tells the user which time is used.
    self.task[@"clockReason"]=reason;
    [self recordEvent:@"clock_fallback" details:@{@"taskId":taskID,@"reason":reason,@"clockMode":self.task[@"clockMode"]?:@"local"}];
}
- (void)clockChanged:(NSNotification *)n {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(), ^{[self clockChanged:n];});return;}
    // Invalidate the cached sample for new tasks. An armed task falls back to
    // phone time only if the wall clock really jumped: this notification also
    // fires at midnight and on time-zone changes, which must not move a sale.
    WDGInvalidateServerClock();
    [self checkClockConsistency:@"系统时间变化通知"];
}
- (NSString *)exportReport:(NSError **)error {
    NSMutableDictionary *data=[self.status mutableCopy];
    [data removeObjectForKey:@"receipt"]; // Any order numbers stay in UI memory.
    data[@"hooks"]=WDGObserverDiagnostics();
    NSData *json=[NSJSONSerialization dataWithJSONObject:data options:NSJSONWritingPrettyPrinted error:error];
    NSString *path=[self.storagePath stringByAppendingPathComponent:@"report.json"];
    if(json&&[json writeToFile:path options:NSDataWritingAtomic error:error]){
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:path error:NULL];return path;
    }
    return nil;
}
@end
