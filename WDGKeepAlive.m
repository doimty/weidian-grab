#import "WDGKeepAlive.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

static BOOL gRunning;
// UIBackgroundTaskInvalid is not a compile-time constant; track validity apart.
static UIBackgroundTaskIdentifier gTask;
static BOOL gHasTask;
static NSUInteger gRenewals;
static AVAudioPlayer *gPlayer;
static NSString *gAudioReason = @"";
static id gInterruptionObserver, gBackgroundObserver, gForegroundObserver;

static BOOL WDGAudioDeclared(void) {
    id modes=[NSBundle.mainBundle objectForInfoDictionaryKey:@"UIBackgroundModes"];
    return [modes isKindOfClass:NSArray.class] && [(NSArray *)modes containsObject:@"audio"];
}
// One second of 8 kHz mono 16-bit silence as an in-memory WAV.
static NSData *WDGSilentWAV(void) {
    const uint32_t rate=8000, samples=8000, dataBytes=samples*2;
    NSMutableData *d=[NSMutableData dataWithCapacity:44+dataBytes];
    void (^u32)(uint32_t)=^(uint32_t v){uint8_t b[4]={(uint8_t)v,(uint8_t)(v>>8),(uint8_t)(v>>16),(uint8_t)(v>>24)};[d appendBytes:b length:4];};
    void (^u16)(uint16_t)=^(uint16_t v){uint8_t b[2]={(uint8_t)v,(uint8_t)(v>>8)};[d appendBytes:b length:2];};
    [d appendBytes:"RIFF" length:4];u32(36+dataBytes);[d appendBytes:"WAVE" length:4];
    [d appendBytes:"fmt " length:4];u32(16);u16(1);u16(1);u32(rate);u32(rate*2);u16(2);u16(16);
    [d appendBytes:"data" length:4];u32(dataBytes);
    [d increaseLengthBy:dataBytes];
    return d;
}
static void WDGEndTask(void) {
    if (gHasTask) {
        UIBackgroundTaskIdentifier task=gTask;gHasTask=NO;gTask=UIBackgroundTaskInvalid;
        [UIApplication.sharedApplication endBackgroundTask:task];
    }
}
static void WDGBeginTask(void) {
    if (!gRunning || gHasTask) return;
    gTask=[UIApplication.sharedApplication beginBackgroundTaskWithName:@"WeidianGrab.task" expirationHandler:^{
        // Expiring: end it (required) and immediately ask for a new one. iOS
        // may or may not grant more time; with audio the process stays alive.
        dispatch_async(dispatch_get_main_queue(),^{
            WDGEndTask();
            if (gRunning) {++gRenewals;WDGBeginTask();}
        });
    }];
    gHasTask=gTask!=UIBackgroundTaskInvalid;
}
static void WDGStartAudio(void) {
    if (gPlayer.playing) return;
    if (!WDGAudioDeclared()) {gAudioReason=@"微店未声明后台音频";return;}
    NSError *error=nil;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    if (![session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error] ||
        ![session setActive:YES error:&error]) {
        gAudioReason=[NSString stringWithFormat:@"音频会话启动失败 %ld",(long)error.code];return;
    }
    if (!gPlayer) {
        gPlayer=[[AVAudioPlayer alloc] initWithData:WDGSilentWAV() error:&error];
        gPlayer.numberOfLoops=-1;gPlayer.volume=1.0f; // the samples themselves are silent
    }
    if (!gPlayer || ![gPlayer prepareToPlay] || ![gPlayer play]) {
        gAudioReason=[NSString stringWithFormat:@"静音播放启动失败 %ld",(long)error.code];return;
    }
    gAudioReason=@"";
}
static void WDGStopAudio(void) {
    if (!gPlayer) return;
    [gPlayer stop];gPlayer=nil;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
}
void WDGKeepAliveStart(void) {
    if (!NSThread.isMainThread) {dispatch_async(dispatch_get_main_queue(),^{WDGKeepAliveStart();});return;}
    if (gRunning) {WDGBeginTask();if(WDGAudioDeclared()&&!gPlayer.playing)WDGStartAudio();return;}
    gRunning=YES;gRenewals=0;
    WDGBeginTask();
    WDGStartAudio();
    NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
    gInterruptionObserver=[nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSNumber *type=note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (gRunning && type.unsignedIntegerValue==AVAudioSessionInterruptionTypeEnded) {[gPlayer play];if(!gPlayer.playing)WDGStartAudio();}
    }];
    gBackgroundObserver=[nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (!gRunning) return;
        WDGBeginTask();
        if (WDGAudioDeclared() && !gPlayer.playing) WDGStartAudio();
    }];
    gForegroundObserver=[nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (gRunning && WDGAudioDeclared() && !gPlayer.playing) WDGStartAudio();
    }];
}
void WDGKeepAliveStop(void) {
    if (!NSThread.isMainThread) {dispatch_async(dispatch_get_main_queue(),^{WDGKeepAliveStop();});return;}
    if (!gRunning) return;
    gRunning=NO;
    NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
    for (id observer in @[gInterruptionObserver?:NSNull.null,gBackgroundObserver?:NSNull.null,gForegroundObserver?:NSNull.null])
        if (observer!=NSNull.null) [nc removeObserver:observer];
    gInterruptionObserver=gBackgroundObserver=gForegroundObserver=nil;
    WDGStopAudio();
    WDGEndTask();
}
NSDictionary *WDGKeepAliveStatus(void) {
    BOOL declared=WDGAudioDeclared(),playing=gPlayer.playing,task=gHasTask;
    NSString *mode=!gRunning?@"off":(playing?@"audio":@"backgroundTask");
    NSString *reason=!gRunning?@"":(playing?@"后台保活：静音音频":
        [NSString stringWithFormat:@"后台保活受限，约 30 秒%@",gAudioReason.length?[NSString stringWithFormat:@"（%@）",gAudioReason]:@""]);
    return @{@"mode":mode,@"running":@(gRunning),@"audioDeclared":@(declared),@"audioPlaying":@(playing),
             @"backgroundTaskActive":@(task),@"renewals":@(gRenewals),@"reason":reason,@"audioIssue":gAudioReason?:@""};
}
