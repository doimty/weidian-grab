#import "WDGOrderService.h"
#import "WDGServiceState.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <math.h>
#import <CoreFoundation/CoreFoundation.h>
#import <time.h>
#import <stdlib.h>

// Microstore buyer 7.9.62: Confirm and Create both use the verified native
// callback void (^)(BOOL, id payload, WDNErrorDO *). No Controller or payment
// URL is invoked here. The real transport/signature remains the App's Service.
static NSUInteger gCreateCalls, gConfirmCalls, gReplies;
static uint64_t gGeneration;
static NSString * const gCreateSelector = @"createOrderRequestDO:confirmOrderDO:result:";
static NSString * const gConfirmSelector = @"confirmOrderWithRequestDO:result:";

static NSError *WGSError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"WeidianGrab.OrderService" code:code
                          userInfo:@{NSLocalizedDescriptionKey:message}];
}
static const char *WGSType(const char *s) {
    if (!s) return "";
    while (*s && strchr("rnNoORV", *s)) ++s;
    return s;
}
static BOOL WGSObject(const char *s) {
    s=WGSType(s);return s[0]=='@' && (!s[1] || s[1]=='"');
}
static BOOL WGSTyped(Method m, unsigned count, char expected) {
    if (!m || method_getNumberOfArguments(m)!=count) return NO;
    char buf[256]={0};method_getReturnType(m,buf,sizeof(buf));
    const char *s=WGSType(buf);
    return expected=='@'?WGSObject(s):(s[0]==expected && !s[1]);
}
static BOOL WGSArg(Method m,unsigned index,char expected) {
    if (!m || index>=method_getNumberOfArguments(m)) return NO;
    char buf[256]={0};method_getArgumentType(m,index,buf,sizeof(buf));
    const char *s=WGSType(buf);
    return expected=='@'?WGSObject(s):(s[0]==expected && !s[1]);
}
static id WGSGet(id object,NSString *name) {
    if (!object) return nil;
    SEL sel=NSSelectorFromString(name);
    if (!WGSTyped(class_getInstanceMethod(object_getClass(object),sel),2,'@')) return nil;
    @try { return ((id(*)(id,SEL))objc_msgSend)(object,sel); }
    @catch (__unused NSException *e) { return nil; }
}
static NSString *WGSString(id object,NSString *name) {
    id value=WGSGet(object,name);
    return [value isKindOfClass:NSString.class] && [value length]<=4096?value:nil;
}
static NSNumber *WGSBool(id object,NSString *name) {
    if (!object) return nil;
    SEL sel=NSSelectorFromString(name);Method m=class_getInstanceMethod(object_getClass(object),sel);
    if (!WGSTyped(m,2,'B') && !WGSTyped(m,2,'c')) return nil;
    @try { return @(((BOOL(*)(id,SEL))objc_msgSend)(object,sel)); }
    @catch (__unused NSException *e) { return nil; }
}
static NSNumber *WGSUnsigned(id object,NSString *name) {
    if (!object) return nil;
    SEL sel=NSSelectorFromString(name);
    if (!WGSTyped(class_getInstanceMethod(object_getClass(object),sel),2,'Q')) return nil;
    @try { return @(((NSUInteger(*)(id,SEL))objc_msgSend)(object,sel)); }
    @catch (__unused NSException *e) { return nil; }
}
static NSArray *WGSArray(id object,NSString *name) {
    id value=WGSGet(object,name);
    return [value isKindOfClass:NSArray.class] && [value count]<=200?value:nil;
}
// Sleep-inclusive monotonic seconds (Darwin CLOCK_MONOTONIC keeps counting
// while the device sleeps, unlike NSProcessInfo.systemUptime).
static double WGSMonotonic(void) { return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC)/1e9; }
static NSData *WGSMemorySnapshot(id model) {
    // This complete parameter fingerprint stays in memory. It is never a log,
    // an export or a reconstructed raw HTTP request.
    id json=WGSGet(model,@"yy_modelToJSONObject");
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    NSData *data=[NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingSortedKeys error:NULL];
    return data.length && data.length<=2*1024*1024?data:nil;
}
static NSDecimalNumber *WGSAmount(NSString *text) {
    if (!text.length || text.length>20) return nil;
    NSRegularExpression *pattern=[NSRegularExpression regularExpressionWithPattern:@"^[0-9]+(?:\\.[0-9]{1,2})?$" options:0 error:NULL];
    if ([pattern numberOfMatchesInString:text options:0 range:NSMakeRange(0,text.length)]!=1) return nil;
    NSDecimalNumber *n=[NSDecimalNumber decimalNumberWithString:text locale:@{NSLocaleDecimalSeparator:@"."}];
    return [n isEqualToNumber:NSDecimalNumber.notANumber]?nil:n;
}
static BOOL WGSQuantity(NSString *s) {
    NSCharacterSet *digits=[NSCharacterSet characterSetWithCharactersInString:@"0123456789"];
    return s.length && s.length<=6 && [s rangeOfCharacterFromSet:digits.invertedSet].location==NSNotFound && s.longLongValue>0 && s.longLongValue<=99999;
}
static NSString *WGSTuple(id item) {
    NSString *iid=WGSString(item,@"item_id"),*sku=WGSString(item,@"item_sku_id")?:@"",*qty=WGSString(item,@"quantity");
    if (!iid.length || !WGSQuantity(qty)) return nil;
    NSData *data=[NSJSONSerialization dataWithJSONObject:@[iid,sku,@(qty.longLongValue)] options:0 error:NULL];
    return data?[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]:nil;
}
static NSArray *WGSRequestTuples(id request) {
    NSArray *items=WGSArray(request,@"items");if (!items.count) return nil;
    Class type=NSClassFromString(@"VDTradeConfOrderRequestItemDO");
    NSMutableArray *tuples=[NSMutableArray array];
    for (id item in items) {
        if (!type || ![item isKindOfClass:type]) return nil;
        NSString *t=WGSTuple(item);if (!t) return nil;[tuples addObject:t];
    }
    return [tuples sortedArrayUsingSelector:@selector(compare:)];
}
static NSArray *WGSConfirmationTuples(id model) {
    NSArray *shops=WGSArray(model,@"shop_list");if (!shops.count) return nil;
    Class type=NSClassFromString(@"VDTradeConfirmOrderShopItemDO");
    NSMutableArray *tuples=[NSMutableArray array];
    for (id shop in shops) {
        NSArray *items=WGSArray(shop,@"item_list");if (!items) return nil;
        for (id item in items) {
            if (!type || ![item isKindOfClass:type]) return nil;
            NSString *t=WGSTuple(item);if (!t) return nil;[tuples addObject:t];
        }
    }
    return [tuples sortedArrayUsingSelector:@selector(compare:)];
}
static BOOL WGSServiceABI(NSString *name,unsigned count,NSString **reason) {
    Class cls=NSClassFromString(@"VDTradeConfOrderService");
    Method m=cls?class_getClassMethod(cls,NSSelectorFromString(name)):NULL;
    BOOL ok=WGSTyped(m,count,'v') && WGSArg(m,2,'@');
    if (count==5) ok=ok && WGSArg(m,3,'@');
    char buf[256]={0};if (m) method_getArgumentType(m,count-1,buf,sizeof(buf));
    ok=ok && strcmp(WGSType(buf),"@?")==0;
    if (reason) *reason=ok?nil:@"原生订单 Service 模型与回调 ABI 不匹配";
    return ok;
}
static id WGSConvertConfirmation(NSDictionary *json) {
    Class cls=NSClassFromString(@"VDTradeConfirmOrderDO");
    for (NSString *name in @[@"yy_modelWithDictionary:",@"yy_modelWithJSON:"]) {
        SEL sel=NSSelectorFromString(name);Method m=cls?class_getClassMethod(cls,sel):NULL;
        if (!WGSTyped(m,3,'@') || !WGSArg(m,2,'@')) continue;
        @try { id model=((id(*)(id,SEL,id))objc_msgSend)(cls,sel,json);if ([model isKindOfClass:cls]) return model; }
        @catch (__unused NSException *e) { }
    }
    return nil;
}
static BOOL WGSSetObject(id object,NSString *name,id value) {
    SEL sel=NSSelectorFromString(name);Method m=class_getInstanceMethod(object_getClass(object),sel);
    char a[256]={0};if (m) method_getArgumentType(m,2,a,sizeof(a));
    if (!WGSTyped(m,3,'v') || !WGSObject(a)) return NO;
    ((void(*)(id,SEL,id))objc_msgSend)(object,sel,value);return YES;
}
static BOOL WGSSetUnsigned(id object,NSString *name,NSUInteger value) {
    SEL sel=NSSelectorFromString(name);Method m=class_getInstanceMethod(object_getClass(object),sel);
    if (!WGSTyped(m,3,'v') || !WGSArg(m,2,'Q')) return NO;
    ((void(*)(id,SEL,NSUInteger))objc_msgSend)(object,sel,value);return YES;
}
static BOOL WGSSetBool(id object,NSString *name,BOOL value) {
    SEL sel=NSSelectorFromString(name);Method m=class_getInstanceMethod(object_getClass(object),sel);
    if (!WGSTyped(m,3,'v') || (!WGSArg(m,2,'B') && !WGSArg(m,2,'c'))) return NO;
    ((void(*)(id,SEL,BOOL))objc_msgSend)(object,sel,value);return YES;
}
// Each racing lane gets its own typed request model. Never share one mutable
// request across two in-flight native calls: the Service binds payButtonType on
// it and the Thor payload is serialized later.
static id WGSCloneRequest(id request) {
    Class rc=NSClassFromString(@"VDTradeConfirmOrderRequestDO");
    Class ic=NSClassFromString(@"VDTradeConfOrderRequestItemDO");
    if (!rc || !ic || ![request isKindOfClass:rc]) return nil;
    id copy=nil;
    id json=WGSGet(request,@"yy_modelToJSONObject");
    if ([json isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *scalar=[json mutableCopy];[scalar removeObjectForKey:@"items"];
        for (NSString *name in @[@"yy_modelWithDictionary:",@"yy_modelWithJSON:"]) {
            SEL sel=NSSelectorFromString(name);Method m=class_getClassMethod(rc,sel);
            if (!WGSTyped(m,3,'@') || !WGSArg(m,2,'@')) continue;
            @try { id o=((id(*)(id,SEL,id))objc_msgSend)(rc,sel,scalar);if ([o isKindOfClass:rc]) {copy=o;break;} }
            @catch (__unused NSException *e) { }
        }
    }
    if (!copy) copy=[[rc alloc] init];
    NSArray *source=WGSArray(request,@"items");
    NSMutableArray *typed=[NSMutableArray array];
    NSDictionary *setters=@{@"price_type":@"setPrice_type:",@"extend":@"setExtend:",
                            @"installment_id":@"setInstallment_id:",@"activity_id":@"setActivity_id:",
                            @"biz_key":@"setBiz_key:",@"item_type":@"setItem_type:"};
    for (id src in source) {
        NSString *iid=WGSString(src,@"item_id"),*qty=WGSString(src,@"quantity");
        if (!iid.length || !WGSQuantity(qty)) return nil;
        id item=[[ic alloc] init];
        if (!WGSSetObject(item,@"setItem_id:",iid)) return nil;
        if (!WGSSetObject(item,@"setItem_sku_id:",WGSString(src,@"item_sku_id")?:@"")) return nil;
        if (!WGSSetObject(item,@"setQuantity:",qty)) return nil;
        for (NSString *field in setters) {
            NSString *value=WGSString(src,field);
            if (value.length && !WGSSetObject(item,setters[field],value)) return nil;
        }
        NSNumber *instalment=WGSBool(src,@"use_installment");
        if (instalment && !WGSSetBool(item,@"setUse_installment:",instalment.boolValue)) return nil;
        [typed addObject:item];
    }
    if (!typed.count || !WGSSetObject(copy,@"setItems:",typed)) return nil;
    return copy;
}
static id WGSCloneConfirmation(id model) {
    id json=WGSGet(model,@"yy_modelToJSONObject");
    return [json isKindOfClass:NSDictionary.class]?WGSConvertConfirmation(json):nil;
}
// ---------------------------------------------------------------------------
// Native error reading. WDNErrorDO is read defensively: every getter is
// type-checked before it is called, NSError is read through its own API.
static NSNumber *WGSInteger(id object,NSString *name) {
    if (!object) return nil;
    SEL sel=NSSelectorFromString(name);
    Method m=class_getInstanceMethod(object_getClass(object),sel);
    if (!m || method_getNumberOfArguments(m)!=2) return nil;
    char buf[256]={0};method_getReturnType(m,buf,sizeof(buf));
    const char *t=WGSType(buf);
    @try {
        if (t[0] && !t[1]) {
            if (t[0]=='q') return @(((long long(*)(id,SEL))objc_msgSend)(object,sel));
            if (t[0]=='Q') return @(((unsigned long long(*)(id,SEL))objc_msgSend)(object,sel));
            if (t[0]=='l') return @(((long(*)(id,SEL))objc_msgSend)(object,sel));
            if (t[0]=='L') return @(((unsigned long(*)(id,SEL))objc_msgSend)(object,sel));
            if (t[0]=='i') return @(((int(*)(id,SEL))objc_msgSend)(object,sel));
            if (t[0]=='I') return @(((unsigned int(*)(id,SEL))objc_msgSend)(object,sel));
        }
        if (WGSObject(t)) {
            id v=((id(*)(id,SEL))objc_msgSend)(object,sel);
            if ([v isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)v)!=CFBooleanGetTypeID()) return v;
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length] && [(NSString *)v length]<=20) {
                long long parsed=0;NSScanner *scanner=[NSScanner scannerWithString:v];
                if ([scanner scanLongLong:&parsed] && scanner.isAtEnd) return @(parsed);
            }
        }
    } @catch (__unused NSException *e) { }
    return nil;
}
static NSString *WGSClip(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSString *trimmed=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *flat=[[trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    return flat.length>80?[[flat substringToIndex:80] stringByAppendingString:@"…"]:flat;
}
// Returns code / msg / transport / text. Never throws.
static NSDictionary *WGSReadError(id error) {
    NSMutableDictionary *info=[NSMutableDictionary dictionary];
    NSNumber *code=nil;NSString *msg=nil;BOOL transport=NO;
    @try {
        if ([error isKindOfClass:NSError.class]) {
            NSError *e=error;code=@(e.code);msg=WGSClip(e.localizedDescription);
            transport=[e.domain isEqual:NSURLErrorDomain];
        } else if (error) {
            for (NSString *name in @[@"code",@"errorCode",@"errCode"]) {code=WGSInteger(error,name);if(code)break;}
            for (NSString *name in @[@"msg",@"message",@"errorMsg",@"errMsg"]) {msg=WGSClip(WGSString(error,name));if(msg.length)break;}
            id origin=WGSGet(error,@"originError");
            if ([origin isKindOfClass:NSError.class]) {
                NSError *o=origin;transport=YES;
                info[@"originDomain"]=o.domain?:@"";info[@"originCode"]=@(o.code);
                if (!msg.length) msg=WGSClip(o.localizedDescription);
                if (!code) code=@(o.code);
            }
        }
    } @catch (__unused NSException *e) { }
    if (code) info[@"code"]=code;
    if (msg.length) info[@"msg"]=msg;
    info[@"transport"]=@(transport);
    NSString *text=msg.length?msg:(transport?@"网络请求失败":@"接口返回失败");
    if (code) text=[NSString stringWithFormat:@"%@（%@）",text,code];
    info[@"text"]=text;
    return [info copy];
}
static BOOL WGSMatches(NSString *text,NSString *pattern) {
    if (!text.length) return NO;
    NSRegularExpression *re=[NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    return re && [re firstMatchInString:text options:0 range:NSMakeRange(0,text.length)]!=nil;
}
// A message that proves retrying is pointless or unsafe. Everything else
// (busy, 人多, 繁忙, 稍后, 系统异常, transport errors, timeouts) retries.
static NSString * const WGSTerminalPattern=@"售罄|库存不足|已抢光|抢光|已下架|不存在|限购|超过购买|已购买|已达上限|收货地址|实名|风控|验证|协议";
static NSString * const WGSRefreshPattern=@"刷新|变化|重新确认|已变更|变动";
BOOL WDGOrderErrorIsTerminal(NSString *message) { return WGSMatches(message,WGSTerminalPattern); }
WDGRetryTiming WDGDefaultRetryTiming(void) {
    WDGRetryTiming t;
    t.createInterval=0.30;t.jitter=0.06;t.confirmInterval=0.30;t.preheatConfirmInterval=0.50;
    t.waveTimeout=8.0;t.confirmTimeout=3.0;t.maxCreateCalls=200;t.refreshEvery=5;
    return t;
}

typedef NS_ENUM(NSInteger, WGSStage) {
    WGSStageIdle=0,
    WGSStagePreheat,     // before due, no usable confirmation yet
    WGSStageReady,       // valid confirmation, waiting for due
    WGSStageNeedConfirm, // after due, (re)confirming before the next wave
    WGSStageWave,        // a CreateOrder wave is in flight
    WGSStageCooldown,    // waiting the retry interval before the next wave
    WGSStageDone
};

@interface WDGServiceLane : NSObject
@property(nonatomic,strong) id request;
@property(nonatomic,strong) id confirmation;
@property(nonatomic) NSUInteger wave;
@property(nonatomic) BOOL settled;
@property(nonatomic) BOOL success;
@property(nonatomic,copy) NSString *outcome;
@end
@implementation WDGServiceLane
@end
@interface WDGOrderService ()
@property(nonatomic,strong) id requestModel;
@property(nonatomic,strong) id confirmationModel;
@property(nonatomic,strong) NSData *requestBaseline;
@property(nonatomic,strong) NSData *confirmationBaseline;
@property(nonatomic,copy) NSString *sampleKey;
@property(nonatomic,strong,nullable) NSNumber *payType;
@property(nonatomic,copy) NSString *taskID;
@property(nonatomic) NSTimeInterval preparedMonotonic;
@property(nonatomic) BOOL preheatMode;
@property(nonatomic,strong) NSDate *dueAt;
@property(nonatomic,strong) NSDecimalNumber *maximumTotal;
@property(nonatomic,copy) WDGOrderReply reply;
@property(nonatomic) BOOL active;
@property(nonatomic) BOOL finished;
@property(nonatomic,copy) NSString *terminalState;
@property(nonatomic) BOOL createStarted;
@property(nonatomic) BOOL successSeen;
@property(nonatomic) NSUInteger concurrentLanes;
@property(nonatomic) BOOL retryEnabled;
@property(nonatomic) NSTimeInterval retryWindow;
@property(nonatomic) WDGRetryTiming timing;
@property(nonatomic) WGSStage stage;
@property(nonatomic,strong) NSTimer *stageTimer;
@property(nonatomic,strong) NSTimer *confirmTimer;
@property(nonatomic,strong) NSTimer *waveTimer;
@property(nonatomic) NSUInteger confirmSeq;
@property(nonatomic) NSUInteger confirmHandledSeq;
@property(nonatomic) BOOL confirmInFlight;
@property(nonatomic) NSUInteger confirmAttempts;
@property(nonatomic,strong) NSMutableArray<WDGServiceLane *> *lanes;
@property(nonatomic) NSUInteger currentWave;
@property(nonatomic) NSUInteger createCalls;
@property(nonatomic) NSUInteger failures;
@property(nonatomic) NSUInteger consecutiveFailures;
@property(nonatomic) BOOL needRefresh;
@property(nonatomic,copy) NSString *lastErrorText;
@property(nonatomic,strong) NSNumber *lastErrorCode;
- (NSString *)validateConfirmedModel:(id)model;
- (void)sendConfirm;
- (void)fireWave;
@end
@implementation WDGOrderService {
    WDGServiceState _state;
    uint64_t _generation;
}
- (instancetype)init {
    if ((self=[super init])) {
        _concurrentLanes=1;_retryEnabled=YES;_retryWindow=60;_timing=WDGDefaultRetryTiming();
        _lanes=[NSMutableArray array];
    }
    return self;
}
- (BOOL)configureRetryEnabled:(BOOL)enabled window:(NSTimeInterval)window error:(NSError **)error {
    if (self.active || self.finished || self.taskID.length) {if(error)*error=WGSError(17,@"任务已开始，不能再改重试设置");return NO;}
    if (!isfinite(window) || window<=0 || window>600) {if(error)*error=WGSError(18,@"重试时长只支持 600 秒以内");return NO;}
    self.retryEnabled=enabled;self.retryWindow=window;return YES;
}
- (BOOL)configureTiming:(WDGRetryTiming)t error:(NSError **)error {
    if (self.active || self.finished || self.taskID.length) {if(error)*error=WGSError(19,@"任务已开始，不能再改重试节奏");return NO;}
    BOOL ok=isfinite(t.createInterval)&&t.createInterval>=0.005&&t.createInterval<=10&&
        isfinite(t.jitter)&&t.jitter>=0&&t.jitter<=2&&
        isfinite(t.confirmInterval)&&t.confirmInterval>=0.005&&t.confirmInterval<=10&&
        isfinite(t.preheatConfirmInterval)&&t.preheatConfirmInterval>=0.005&&t.preheatConfirmInterval<=10&&
        isfinite(t.waveTimeout)&&t.waveTimeout>=0.01&&t.waveTimeout<=60&&
        isfinite(t.confirmTimeout)&&t.confirmTimeout>=0.01&&t.confirmTimeout<=60&&
        t.maxCreateCalls>=1&&t.maxCreateCalls<=200&&t.refreshEvery>=1;
    if (!ok) {if(error)*error=WGSError(20,@"重试节奏参数超出范围");return NO;}
    self.timing=t;return YES;
}
- (BOOL)configureConcurrentLanes:(NSUInteger)lanes error:(NSError **)error {
    if (self.active || self.finished || self.taskID.length) {if(error)*error=WGSError(12,@"任务已开始，不能再改并发路数");return NO;}
    if (lanes!=1 && lanes!=2 && lanes!=4) {if(error)*error=WGSError(13,@"并发只支持 1/2/4 路");return NO;}
    self.concurrentLanes=lanes;return YES;
}
// Kept for source compatibility. Execution no longer depends on the App being
// in the foreground, so the check is accepted and never consulted.
+ (void)setExecutionAllowedCheck:(BOOL (^)(void))check { (void)check; }
+ (BOOL)runtimeReady:(NSString **)reason { return WGSServiceABI(gCreateSelector,5,reason); }
+ (BOOL)preheatReady:(NSString **)reason { return WGSServiceABI(gConfirmSelector,4,reason); }
+ (instancetype)preparePreheatRequest:(id)request sampleKey:(NSString *)key payType:(NSNumber *)type error:(NSError **)error {
    NSString *reason=nil;Class cls=NSClassFromString(@"VDTradeConfirmOrderRequestDO");
    if (!NSThread.isMainThread || ![self preheatReady:&reason] || ![self runtimeReady:&reason] || !cls || ![request isKindOfClass:cls] || !key.length) {
        if (error) *error=WGSError(1,reason?:@"预热请求模型不完整");return nil;
    }
    if (!WGSRequestTuples(request)) {if(error)*error=WGSError(2,@"请求 items 必须是完整原生商品模型");return nil;}
    Method setter=class_getInstanceMethod(object_getClass(request),@selector(setPayButtonType:));
    if (!WGSTyped(setter,3,'v') || !WGSArg(setter,2,'Q') || !WGSUnsigned(request,@"payButtonType")) {
        if(error)*error=WGSError(3,@"支付字段 NSUInteger ABI 不匹配");return nil;
    }
    if (type) {
        const char *t=WGSType(type.objCType);
        if (![type isKindOfClass:NSNumber.class] || !t[0] || t[1] || !strchr("cCsSiIlLqQ",t[0]) || [type compare:@0]==NSOrderedAscending) {
            if(error)*error=WGSError(4,@"支付参数格式错误");return nil;
        }
    }
    NSData *baseline=WGSMemorySnapshot(request);
    if (!baseline) {if(error)*error=WGSError(5,@"请求参数内存快照失败");return nil;}
    WDGOrderService *s=[self new];s.requestModel=request;s.requestBaseline=baseline;
    s.sampleKey=key;s.payType=type;s.preheatMode=YES;s.preparedMonotonic=WGSMonotonic();
    s->_generation=++gGeneration;WDGServicePrepare(&s->_state,s->_generation);return s;
}
+ (instancetype)prepareRequest:(id)request confirmation:(id)confirmation sampleKey:(NSString *)key payType:(NSNumber *)type error:(NSError **)error {
    WDGOrderService *s=[self preparePreheatRequest:request sampleKey:key payType:type error:error];
    if (!s) return nil;
    Class cls=NSClassFromString(@"VDTradeConfirmOrderDO");
    if (!cls || ![confirmation isKindOfClass:cls] || !type) {if(error)*error=WGSError(6,@"确认模型或支付参数不完整");return nil;}
    NSData *baseline=WGSMemorySnapshot(confirmation);
    if (!baseline) {if(error)*error=WGSError(7,@"确认模型内存快照失败");return nil;}
    // Page-bound submissions keep the tested single CreateOrder: no retry.
    s.preheatMode=NO;s.retryEnabled=NO;s.confirmationModel=confirmation;s.confirmationBaseline=baseline;return s;
}
- (BOOL)configureCartDueAt:(NSDate *)due maximumTotal:(NSDecimalNumber *)maximum error:(NSError **)error {
    NSTimeInterval delay=[due isKindOfClass:NSDate.class]?due.timeIntervalSinceNow:-1;
    if (!self.preheatMode || self.active || self.finished || !isfinite(delay) || delay<=0 || delay>43200 || ![maximum isKindOfClass:NSDecimalNumber.class] || [maximum isEqualToNumber:NSDecimalNumber.notANumber] || [maximum compare:NSDecimalNumber.zero]!=NSOrderedDescending) {
        if(error)*error=WGSError(8,@"请设置未来十二小时内的时间与明确最高实付金额");return NO;
    }
    self.dueAt=due;self.maximumTotal=maximum;return YES;
}
- (BOOL)updateDueAt:(NSDate *)due {
    if (!self.preheatMode || self.finished || self.createStarted || ![due isKindOfClass:NSDate.class] || !isfinite(due.timeIntervalSince1970)) return NO;
    self.dueAt=due;
    // Re-arm only a pending due timer; an in-flight Confirm decides by itself.
    if (self.active && (self.stage==WGSStageReady || (self.stage==WGSStagePreheat && !self.confirmInFlight && self.stageTimer))) [self scheduleDue];
    return YES;
}
- (BOOL)retryActive { return self.preheatMode && self.retryEnabled; }
- (NSTimeInterval)windowEnd {
    // Retry off still allows the one CreateOrder (and its confirmations) for a
    // short grace after due, e.g. when the device woke a little late.
    return self.dueAt.timeIntervalSince1970+([self retryActive]?self.retryWindow:5.0);
}
- (NSUInteger)pendingCount {
    NSUInteger n=0;for (WDGServiceLane *lane in self.lanes) if(!lane.settled)++n;return n;
}
- (void)fillAggregateCounters:(NSMutableDictionary *)receipt {
    NSUInteger pending=0,successes=0,unknowns=0,total=self.lanes.count;
    for (WDGServiceLane *lane in self.lanes) {
        if(!lane.settled){++pending;continue;}
        if(lane.success)++successes;
        else if([lane.outcome isEqual:@"unknown"])++unknowns;
    }
    if (!receipt[@"apiSucceeded"]) receipt[@"apiSucceeded"]=@NO;
    if (!receipt[@"paymentInvoked"]) receipt[@"paymentInvoked"]=@NO;
    receipt[@"concurrentLanes"]=@(self.concurrentLanes);
    receipt[@"successCallbacks"]=@(successes);
    receipt[@"completedRequests"]=@(total-pending);
    receipt[@"pendingRequests"]=@(pending);
    receipt[@"unknownRequests"]=@(unknowns);
    receipt[@"attempt"]=@(self.currentWave);
    receipt[@"createCalls"]=@(self.createCalls);
    receipt[@"confirmCalls"]=@(self.confirmAttempts);
    receipt[@"retryEnabled"]=@([self retryActive]);
    if (self.preheatMode && self.dueAt) receipt[@"retryWindowEndsAt"]=@([self windowEnd]);
    if (self.lastErrorText.length) receipt[@"lastError"]=self.lastErrorText;
    if (self.lastErrorCode) receipt[@"lastErrorCode"]=self.lastErrorCode;
}
- (void)progress:(NSString *)state message:(NSString *)message {
    if (!self.reply || self.finished) return;
    NSMutableDictionary *r=[@{@"terminal":@NO,@"state":state,@"message":message} mutableCopy];
    [self fillAggregateCounters:r];self.reply([r copy]);
}
- (NSString *)remainingText {
    if (!self.preheatMode || !self.dueAt) return @"";
    NSTimeInterval left=[self windowEnd]-NSDate.date.timeIntervalSince1970;
    return left>0?[NSString stringWithFormat:@" · 剩余 %.0f 秒",ceil(left)]:@"";
}
- (void)invalidateTimers {
    [self.stageTimer invalidate];self.stageTimer=nil;
    [self.confirmTimer invalidate];self.confirmTimer=nil;
    [self.waveTimer invalidate];self.waveTimer=nil;
}
- (void)releaseModels {
    self.requestModel=nil;self.confirmationModel=nil;
    self.requestBaseline=nil;self.confirmationBaseline=nil;
}
- (NSTimer *)timerAfter:(NSTimeInterval)delay selector:(SEL)selector info:(id)info {
    NSTimer *timer=[NSTimer timerWithTimeInterval:MAX(0,delay) target:self selector:selector userInfo:info repeats:NO];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    return timer;
}
// The one terminal path. Any non-success with a request still in flight is
// reported as unknown: that request may still create an order, and its late
// callback stays registered to update the result.
- (void)end:(NSString *)message state:(NSString *)state {
    if (self.finished) return;
    NSUInteger pending=[self pendingCount];
    if (pending && ![state isEqual:@"apiSucceeded"]) {
        state=@"unknown";
        message=[message stringByAppendingFormat:@"；仍有 %lu 路请求未返回，可能已生成订单，请核对微店订单列表",(unsigned long)pending];
    }
    self.finished=YES;self.active=NO;self.stage=WGSStageDone;self.terminalState=state;
    [self invalidateTimers];[self releaseModels];
    NSMutableDictionary *r=[@{@"terminal":@YES,@"state":state,@"apiSucceeded":@([state isEqual:@"apiSucceeded"]),@"paymentInvoked":@NO,@"message":message} mutableCopy];
    [self fillAggregateCounters:r];
    WDGOrderReply callback=self.reply;
    // Unknown keeps the callback for exactly one late final update.
    if (![state isEqual:@"unknown"]) self.reply=nil;
    if (callback) callback([r copy]);
}
- (void)emitLateFinal:(NSString *)state message:(NSString *)message {
    if (!self.finished || ![self.terminalState isEqual:@"unknown"] || !self.reply) return;
    self.terminalState=state;
    NSMutableDictionary *r=[@{@"terminal":@YES,@"state":state,@"apiSucceeded":@([state isEqual:@"apiSucceeded"]),@"paymentInvoked":@NO,@"message":message} mutableCopy];
    [self fillAggregateCounters:r];
    WDGOrderReply callback=self.reply;self.reply=nil;callback([r copy]);
}
- (BOOL)submitTask:(NSString *)taskID completion:(WDGOrderReply)completion error:(NSError **)error {
    NSString *reason=nil;
    if (!NSThread.isMainThread || !taskID.length || !completion || self.taskID.length || self.finished || ![self.class runtimeReady:&reason]) {
        if(error)*error=WGSError(9,reason?:@"任务已使用或当前执行状态不可用");return NO;
    }
    if (self.preheatMode && (!self.dueAt || !self.maximumTotal)) {if(error)*error=WGSError(10,@"购物车任务尚未确认时间与最高金额");return NO;}
    NSTimeInterval age=WGSMonotonic()-self.preparedMonotonic;
    if (!isfinite(age) || age<0 || age>(self.preheatMode?43200:600) || ![WGSMemorySnapshot(self.requestModel) isEqual:self.requestBaseline]) {
        if(error)*error=WGSError(11,@"订单参数已变化或样本过期");return NO;
    }
    if (self.preheatMode && NSDate.date.timeIntervalSince1970>[self windowEnd]) {
        if(error)*error=WGSError(14,@"已超过重试窗口，未创建订单");return NO;
    }
    self.taskID=taskID;self.reply=[completion copy];self.active=YES;
    if (self.preheatMode) {self.stage=WGSStagePreheat;[self sendConfirm];}
    else [self fireWave];
    return YES;
}

#pragma mark - Confirm stage
- (BOOL)duePassed { return !self.preheatMode || self.dueAt.timeIntervalSinceNow<=0; }
- (void)scheduleDue {
    if (self.finished || !self.active) return;
    [self.stageTimer invalidate];self.stageTimer=nil;
    NSTimeInterval delay=self.dueAt.timeIntervalSinceNow;
    if (delay<=0) {[self dueReached:nil];return;}
    if (self.stage==WGSStageReady) [self progress:@"waitingSale" message:@"确认数据已就绪，等待设定时刻直接创建订单"];
    self.stageTimer=[self timerAfter:delay selector:@selector(dueReached:) info:nil];
}
- (void)dueReached:(NSTimer *)timer {
    if (timer && timer!=self.stageTimer) return;
    self.stageTimer=nil;
    if (!self.active || self.finished) return;
    if (NSDate.date.timeIntervalSince1970>[self windowEnd]) {[self endWindow];return;}
    if (self.stage==WGSStageReady && self.confirmationModel) {[self fireWave];return;}
    self.stage=WGSStageNeedConfirm;
    if (!self.confirmInFlight) [self sendConfirm];
}
- (void)sendConfirm {
    if (!self.active || self.finished || self.confirmInFlight) return;
    [self.stageTimer invalidate];self.stageTimer=nil;
    if (![WGSMemorySnapshot(self.requestModel) isEqual:self.requestBaseline]) {[self end:@"采集后参数已变化，未继续提交" state:@"failed"];return;}
    NSUInteger seq=++self.confirmSeq;self.confirmInFlight=YES;++self.confirmAttempts;++gConfirmCalls;
    if (!self.createStarted) {
        NSString *message=[self duePassed]?[NSString stringWithFormat:@"到点确认中（第 %lu 次确认）%@",(unsigned long)self.confirmAttempts,[self remainingText]]:
            (self.confirmAttempts>1?[NSString stringWithFormat:@"重新读取确认数据（第 %lu 次），尚未创建订单",(unsigned long)self.confirmAttempts]:@"只请求确认数据，尚未创建订单");
        [self progress:@"preheating" message:message];
    } else [self progress:@"sending" message:[NSString stringWithFormat:@"重新确认订单数据后继续提交%@",[self remainingText]]];
    if (self.finished) return;
    self.confirmTimer=[self timerAfter:self.timing.confirmTimeout selector:@selector(confirmTimedOut:) info:@(seq)];
    __weak WDGOrderService *weakSelf=self;
    void (^callback)(BOOL,id,id)=^(BOOL success,id payload,id nativeError) {
        dispatch_async(dispatch_get_main_queue(),^{[weakSelf confirmReturned:seq ok:success payload:payload error:nativeError];});
    };
    @try {
        ((void(*)(id,SEL,id,id))objc_msgSend)(NSClassFromString(@"VDTradeConfOrderService"),NSSelectorFromString(gConfirmSelector),self.requestModel,[callback copy]);
    } @catch (__unused NSException *e) { self.confirmInFlight=NO;[self end:@"确认接口调用异常，未创建订单" state:@"failed"]; }
}
- (void)confirmTimedOut:(NSTimer *)timer {
    if (timer!=self.confirmTimer) return;
    self.confirmTimer=nil;
    NSUInteger seq=[timer.userInfo unsignedIntegerValue];
    if (!self.active || self.finished || seq!=self.confirmSeq || seq<=self.confirmHandledSeq) return;
    self.confirmHandledSeq=seq;self.confirmInFlight=NO;
    [self confirmFailed:[NSString stringWithFormat:@"确认接口 %.0f 秒未返回",self.timing.confirmTimeout] code:nil terminal:NO];
}
- (void)confirmReturned:(NSUInteger)seq ok:(BOOL)success payload:(id)payload error:(id)nativeError {
    // Each Confirm is handled once; a duplicate or a reply after its timeout is
    // ignored (a newer Confirm has already been sent or scheduled).
    if (!self.active || self.finished || seq!=self.confirmSeq || seq<=self.confirmHandledSeq) return;
    self.confirmHandledSeq=seq;self.confirmInFlight=NO;
    [self.confirmTimer invalidate];self.confirmTimer=nil;
    if (!success || nativeError) {
        NSDictionary *err=WGSReadError(nativeError);
        BOOL terminal=![err[@"transport"] boolValue] && WGSMatches(err[@"msg"],WGSTerminalPattern);
        [self confirmFailed:[@"确认失败：" stringByAppendingString:err[@"text"]] code:err[@"code"] terminal:terminal];
        return;
    }
    if (![payload isKindOfClass:NSDictionary.class]) {[self end:@"确认响应结构未知，未创建订单" state:@"failed"];return;}
    id model=WGSConvertConfirmation(payload);
    if (!model) {[self end:@"确认模型转换失败，未创建订单" state:@"failed"];return;}
    NSNumber *blocked=WGSBool(model,@"cannot_submit");
    if (!blocked) {[self end:@"确认数据缺少已验证的提交状态" state:@"failed"];return;}
    if (blocked.boolValue) {[self confirmBlocked];return;}
    NSArray *requested=WGSRequestTuples(self.requestModel),*confirmed=WGSConfirmationTuples(model);
    if (!requested.count || ![requested isEqual:confirmed]) {[self end:@"确认的商品、规格或数量与选择不一致，未创建订单" state:@"failed"];return;}
    NSString *validation=[self validateConfirmedModel:model];
    if (validation) {[self end:validation state:@"failed"];return;}
    NSData *baseline=WGSMemorySnapshot(model);
    if (!baseline) {[self end:@"确认参数快照失败，未创建订单" state:@"failed"];return;}
    self.confirmationModel=model;self.confirmationBaseline=baseline;self.needRefresh=NO;
    if (self.stage==WGSStageWave || self.stage==WGSStageCooldown) return;
    if (![self duePassed]) {self.stage=WGSStageReady;[self scheduleDue];return;}
    [self fireWave];
}
- (void)confirmBlocked {
    self.confirmationModel=nil;self.confirmationBaseline=nil;
    if (![self duePassed]) {
        self.stage=WGSStagePreheat;
        [self progress:@"waitingSale" message:@"当前未开放，到设定时刻再确认"];
        [self scheduleDue];return;
    }
    self.stage=WGSStageNeedConfirm;
    [self scheduleConfirmRetry:@"商品尚未开放提交"];
}
- (void)confirmFailed:(NSString *)text code:(NSNumber *)code terminal:(BOOL)terminal {
    self.lastErrorText=text;self.lastErrorCode=code;
    if (terminal && [self duePassed]) {[self end:[text stringByAppendingString:@"，停止重试"] state:@"failed"];return;}
    // A refresh that failed falls back to the confirmation already in hand.
    if (self.createStarted && self.confirmationModel && self.stage==WGSStageNeedConfirm) {[self fireWave];return;}
    [self scheduleConfirmRetry:text];
}
- (void)scheduleConfirmRetry:(NSString *)text {
    if (!self.active || self.finished) return;
    [self.stageTimer invalidate];self.stageTimer=nil;
    NSTimeInterval now=NSDate.date.timeIntervalSince1970,due=self.dueAt.timeIntervalSince1970;
    if (now<due) {
        NSTimeInterval delay=self.timing.preheatConfirmInterval;
        if (now+delay>=due) {
            self.stage=WGSStagePreheat;
            [self progress:@"preheating" message:[NSString stringWithFormat:@"%@；到点再确认",text]];
            [self scheduleDue];return;
        }
        [self progress:@"preheating" message:[NSString stringWithFormat:@"%@；%.1f 秒后重试，尚未创建订单",text,delay]];
        if (self.finished) return;
        self.stageTimer=[self timerAfter:delay selector:@selector(confirmRetryFired:) info:nil];
        return;
    }
    NSTimeInterval delay=self.timing.confirmInterval;
    if (now+delay>[self windowEnd]) {[self endWindow];return;}
    [self progress:self.createStarted?@"sending":@"preheating" message:[NSString stringWithFormat:@"%@；继续确认%@",text,[self remainingText]]];
    if (self.finished) return;
    self.stageTimer=[self timerAfter:delay selector:@selector(confirmRetryFired:) info:nil];
}
- (void)confirmRetryFired:(NSTimer *)timer {
    if (timer!=self.stageTimer) return;
    self.stageTimer=nil;
    if (!self.active || self.finished) return;
    if ([self duePassed]) self.stage=WGSStageNeedConfirm;
    [self sendConfirm];
}
- (NSString *)validateConfirmedModel:(id)model {
    NSNumber *blocked=WGSBool(model,@"cannot_submit");if(!blocked || blocked.boolValue)return @"当前确认数据禁止提交";
    if ([WGSBool(model,@"need_add_address") boolValue]) return @"微店要求补充收件信息，本次停止";
    if (WGSGet(model,@"confSlideDO") && ![WGSBool(model,@"slideChecked") boolValue]) return @"微店要求完成页面验证，本次停止";
    // Native createOrderHelp: gates on getRealAgreementInfos, not the raw
    // agreement_info_list. Display-only entries may be filtered out. Never
    // set isAgreementChecked here: the native confirmation belongs to the user.
    NSArray *agreements=WGSArray(model,@"getRealAgreementInfos");
    if (!agreements) return @"交易协议状态尚未识别，请在微店确认页核对";
    if (agreements.count && ![WGSBool(model,@"isAgreementChecked") boolValue]) return @"此订单有交易协议待确认，请在微店确认页查看";
    NSDecimalNumber *price=WGSAmount(WGSString(model,@"total_pay_price"));
    if (!price) return @"确认金额格式未知，未创建订单";
    if (self.preheatMode && [price compare:self.maximumTotal]==NSOrderedDescending) return @"确认金额超过设置的最高实付金额，未创建订单";
    NSMutableArray *buttons=[NSMutableArray array];
    for (id option in WGSArray(model,@"pay_options")) {
        NSNumber *selected=WGSBool(option,@"selected"),*available=WGSBool(option,@"available");
        if (!selected || !available) return @"支付状态 getter ABI 未验证";
        if (!selected.boolValue || !available.boolValue) continue;
        for (id button in WGSArray(option,@"buttons")) {
            NSNumber *type=WGSUnsigned(button,@"type");NSString *title=WGSString(button,@"name");
            if (!type || !title.length) return @"支付按钮格式未知";
            if (!self.payType || [self.payType isEqualToNumber:type]) [buttons addObject:type];
        }
    }
    if (buttons.count!=1) return @"服务端未提供唯一匹配的可用支付按钮，本次停止";
    self.payType=buttons.firstObject;return nil;
}

#pragma mark - Create waves
// One function sends every wave (first and retries): typed per-lane clones,
// one wave timer, callbacks that stay registered after the wave times out.
- (void)fireWave {
    [self.stageTimer invalidate];self.stageTimer=nil;
    if (!self.active || self.finished || self.successSeen) return;
    if (self.createStarted && ![self retryActive]) {[self end:[NSString stringWithFormat:@"%@；未开启自动重试",self.lastErrorText?:@"创建未成功"] state:@"failed"];return;}
    if (self.preheatMode && NSDate.date.timeIntervalSince1970>[self windowEnd]) {[self endWindow];return;}
    NSUInteger laneCount=MIN(MAX(self.concurrentLanes,(NSUInteger)1),(NSUInteger)4);
    if (self.createCalls+laneCount>self.timing.maxCreateCalls) {
        [self end:[NSString stringWithFormat:@"已达 %lu 次创建请求安全上限，停止重试；最后错误：%@",(unsigned long)self.timing.maxCreateCalls,self.lastErrorText?:@"无"] state:@"failed"];return;
    }
    if (!self.confirmationModel) {self.stage=WGSStageNeedConfirm;if(!self.confirmInFlight)[self sendConfirm];return;}
    if (![WGSMemorySnapshot(self.requestModel) isEqual:self.requestBaseline] || ![WGSMemorySnapshot(self.confirmationModel) isEqual:self.confirmationBaseline]) {
        [self end:@"确认后参数已变化，未继续创建订单" state:@"failed"];return;
    }
    NSString *validation=[self validateConfirmedModel:self.confirmationModel];
    if (validation) {[self end:validation state:@"failed"];return;}
    if (!self.createStarted && !WDGServiceDispatch(&_state,_generation)) {[self end:@"任务已消费，不重复创建订单" state:@"failed"];return;}
    NSMutableArray<WDGServiceLane *> *wave=[NSMutableArray array];
    NSUInteger waveNumber=self.currentWave+1;
    for (NSUInteger i=0;i<laneCount;++i) {
        // Every lane owns typed copies. The native Service binds payButtonType
        // and serializes the Thor payload later, so sharing one model is unsafe.
        id request=WGSCloneRequest(self.requestModel);
        id confirmation=WGSCloneConfirmation(self.confirmationModel);
        if (!request || !confirmation || !WGSSetUnsigned(request,@"setPayButtonType:",self.payType.unsignedIntegerValue)) {
            [self end:self.createStarted?@"重发参数复制失败，停止继续创建订单":@"参数复制失败，未创建订单" state:@"failed"];return;
        }
        WDGServiceLane *lane=[WDGServiceLane new];lane.request=request;lane.confirmation=confirmation;lane.wave=waveNumber;
        [wave addObject:lane];
    }
    self.createStarted=YES;self.currentWave=waveNumber;self.stage=WGSStageWave;
    self.createCalls+=wave.count;gCreateCalls+=wave.count;
    [self.lanes addObjectsFromArray:wave];
    NSString *message=waveNumber==1?(wave.count>1?[NSString stringWithFormat:@"%lu 路请求已发出，可能生成重复订单",(unsigned long)wave.count]:@"已发出创建请求，等待真实响应"):
        [NSString stringWithFormat:@"第 %lu 次提交已发出%@%@",(unsigned long)waveNumber,self.lastErrorText.length?[@"（上次：" stringByAppendingFormat:@"%@）",self.lastErrorText]:@"",[self remainingText]];
    [self progress:@"sending" message:message];
    if (self.finished) return;
    self.waveTimer=[self timerAfter:self.timing.waveTimeout selector:@selector(waveTimedOut:) info:@(waveNumber)];
    __weak WDGOrderService *weakSelf=self;
    for (WDGServiceLane *lane in wave) {
        void (^callback)(BOOL,id,id)=^(BOOL success,id response,id nativeError) {
            dispatch_async(dispatch_get_main_queue(),^{[weakSelf lane:lane returned:success error:nativeError];});
        };
        @try {
            ((void(*)(id,SEL,id,id,id))objc_msgSend)(NSClassFromString(@"VDTradeConfOrderService"),NSSelectorFromString(gCreateSelector),lane.request,lane.confirmation,[callback copy]);
        } @catch (__unused NSException *e) {
            WDGServiceTimeout(&_state,_generation);
            lane.settled=YES;lane.outcome=@"unknown";
            [self end:@"创建接口调用异常，停止重试" state:@"failed"];return;
        }
        if (self.finished) return;
    }
}
- (BOOL)waveSettled:(NSUInteger)wave {
    for (WDGServiceLane *lane in self.lanes) if(lane.wave==wave&&!lane.settled)return NO;
    return YES;
}
- (void)lane:(WDGServiceLane *)lane returned:(BOOL)success error:(id)nativeError {
    if (lane.settled) return;
    lane.settled=YES;++gReplies;
    BOOL ok=success&&!nativeError;lane.success=ok;
    if (ok) {
        lane.outcome=@"success";
        if (self.successSeen) return;
        self.successSeen=YES;
        if (self.finished) {
            [self emitLateFinal:@"apiSucceeded" message:[NSString stringWithFormat:@"迟到结果：第 %lu 次提交创建接口返回成功；共发出 %lu 次创建请求，可能有多笔订单，请以微店订单列表为准",(unsigned long)lane.wave,(unsigned long)self.createCalls]];
            return;
        }
        NSUInteger pending=[self pendingCount];
        NSMutableString *message=[NSMutableString stringWithFormat:@"第 %lu 次提交：创建接口返回成功",(unsigned long)lane.wave];
        if (pending) [message appendFormat:@"；另有 %lu 路请求仍在途，可能产生额外订单",(unsigned long)pending];
        if (self.createCalls>1) [message appendFormat:@"；共发出 %lu 次创建请求，请以微店订单列表为准",(unsigned long)self.createCalls];
        [self end:message state:@"apiSucceeded"];
        return;
    }
    NSDictionary *err=WGSReadError(nativeError);
    BOOL transport=[err[@"transport"] boolValue];
    lane.outcome=transport?@"unknown":@"failed";
    NSString *text=[NSString stringWithFormat:@"第 %lu 次：%@",(unsigned long)lane.wave,err[@"text"]];
    if (self.finished) {
        if (!self.successSeen && [self.terminalState isEqual:@"unknown"] && ![self pendingCount])
            [self emitLateFinal:@"failed" message:[NSString stringWithFormat:@"迟到结果：%@；在途请求均未成功",text]];
        return;
    }
    ++self.failures;self.lastErrorText=text;self.lastErrorCode=err[@"code"];
    if (!transport && WGSMatches(err[@"msg"],WGSTerminalPattern)) {[self end:[text stringByAppendingString:@"，停止重试"] state:@"failed"];return;}
    if (WGSMatches(err[@"msg"],WGSRefreshPattern)) self.needRefresh=YES;
    // A late failure from an older (timed-out) wave is recorded only.
    if (lane.wave!=self.currentWave || self.stage!=WGSStageWave) return;
    if ([self waveSettled:lane.wave]) [self waveFailed];
    else [self progress:@"sending" message:[text stringByAppendingString:@"；等待同批其他请求"]];
}
- (void)waveTimedOut:(NSTimer *)timer {
    if (timer!=self.waveTimer) return;
    self.waveTimer=nil;
    if (!self.active || self.finished || self.stage!=WGSStageWave || [timer.userInfo unsignedIntegerValue]!=self.currentWave) return;
    if ([self waveSettled:self.currentWave]) return;
    // The hung requests stay registered: a late success still stops everything.
    self.lastErrorText=[NSString stringWithFormat:@"第 %lu 次：%.0f 秒未返回",(unsigned long)self.currentWave,self.timing.waveTimeout];self.lastErrorCode=nil;
    [self waveFailed];
}
- (void)waveFailed {
    [self.waveTimer invalidate];self.waveTimer=nil;
    ++self.consecutiveFailures;
    if (![self retryActive]) {[self end:[NSString stringWithFormat:@"%@；未开启自动重试",self.lastErrorText?:@"创建未成功"] state:@"failed"];return;}
    if (self.timing.refreshEvery && self.consecutiveFailures%self.timing.refreshEvery==0) self.needRefresh=YES;
    NSTimeInterval delay=self.timing.createInterval+(self.timing.jitter>0?self.timing.jitter*(double)arc4random_uniform(1001)/1000.0:0);
    if (NSDate.date.timeIntervalSince1970+delay>[self windowEnd]) {[self endWindow];return;}
    self.stage=WGSStageCooldown;
    [self progress:@"sending" message:[NSString stringWithFormat:@"%@；%.1f 秒后重试%@",self.lastErrorText?:@"未成功",delay,[self remainingText]]];
    if (self.finished) return;
    self.stageTimer=[self timerAfter:delay selector:@selector(cooldownDone:) info:nil];
}
- (void)cooldownDone:(NSTimer *)timer {
    if (timer!=self.stageTimer) return;
    self.stageTimer=nil;
    if (!self.active || self.finished) return;
    if (self.needRefresh && !self.confirmInFlight) {self.stage=WGSStageNeedConfirm;[self sendConfirm];return;}
    [self fireWave];
}
- (void)endWindow {
    NSString *window=[self retryActive]?[NSString stringWithFormat:@"%.0f 秒",self.retryWindow]:@"到点宽限";
    if (!self.createStarted) {
        [self end:[NSString stringWithFormat:@"重试窗口（%@）结束：未拿到可提交的确认数据，未创建订单；最后：%@",window,self.lastErrorText?:@"无"] state:@"failed"];return;
    }
    [self end:[NSString stringWithFormat:@"重试窗口（%@）结束：共提交 %lu 次（%lu 个请求）未成功；最后：%@",window,(unsigned long)self.currentWave,(unsigned long)self.createCalls,self.lastErrorText?:@"无"] state:@"failed"];
}
- (BOOL)cancelBeforeCreate {
    if (self.createStarted) return NO;
    WDGServiceCancelBeforeDispatch(&_state);[self end:@"用户或系统取消，未创建订单" state:@"cancelled"];return YES;
}
- (void)stopRetrying:(NSString *)reason {
    if (self.finished) return;
    if (!self.createStarted) {[self cancelBeforeCreate];return;}
    [self end:[NSString stringWithFormat:@"%@；已停止重试（共提交 %lu 次）",reason.length?reason:@"已取消",(unsigned long)self.currentWave] state:@"cancelled"];
}
- (void)expireUnresolvedTask:(NSString *)taskID {
    if (![self.taskID isEqual:taskID] || self.finished) return;
    if (self.createStarted) {
        WDGServiceTimeout(&_state,_generation);
        [self end:[NSString stringWithFormat:@"等待创建结果超时（共提交 %lu 次）",(unsigned long)self.currentWave] state:@"failed"];
    } else [self end:@"确认数据等待超时，未创建订单" state:@"failed"];
}
- (NSDictionary *)retryStatus {
    NSMutableDictionary *r=[NSMutableDictionary dictionary];[self fillAggregateCounters:r];
    return [r copy];
}
+ (NSDictionary *)diagnostics {
    return @{@"transport":@"native Service / Thor POST",@"route":@"vbuy/CreateOrder/1.0",@"serviceCalls":@(gCreateCalls),@"confirmCalls":@(gConfirmCalls),@"serviceReplies":@(gReplies),@"uiActionCalls":@0,@"pluginRetryCount":@0};
}
@end
