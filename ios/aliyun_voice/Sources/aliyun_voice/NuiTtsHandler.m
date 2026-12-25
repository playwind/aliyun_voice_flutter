#import "NuiTtsHandler.h"
#import <nuisdk/NeoNuiTts.h>
#import <nuisdk/NeoNuiCode.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

#pragma mark - Audio Player (AudioUnit-based, following Aliyun demo pattern)

typedef enum {
    PLAYER_STATE_IDLE = 0,
    PLAYER_STATE_INIT,
    PLAYER_STATE_PLAYING,
    PLAYER_STATE_STOPPED,
    PLAYER_STATE_DRAINING,
} AudioPlayerState;

@interface NuiAudioPlayer : NSObject {
    AudioUnit _playUnit;
    NSMutableData *_buffer;
    int _writeOffset;
    int _readOffset;
    int _dataSize;
    int _capacity;
    int _sampleRate;
    AudioPlayerState _state;
    AudioStreamBasicDescription _format;
    dispatch_block_t _drainWatchdog;
}
@property (nonatomic, assign) BOOL draining;
/** END 登记的「播完」回调；缓冲读空（真正播完）后在主线程触发一次。 */
@property (nonatomic, copy) void (^onDrained)(void);
@end

/** pause 期间渲染回调停摆时的绝对上限（秒），对齐 Android DRAIN_PAUSED_TIMEOUT。 */
static const NSTimeInterval kDrainPausedTimeoutSec = 30.0;

static void finishDrainLocked(NuiAudioPlayer *player);

@implementation NuiAudioPlayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _capacity = 1024 * 1024; // 1MB ring buffer
        _buffer = [NSMutableData dataWithLength:_capacity];
        _writeOffset = 0;
        _readOffset = 0;
        _dataSize = 0;
        _sampleRate = 0;
        _state = PLAYER_STATE_IDLE;
        _draining = NO;
    }
    return self;
}

/**
 * 新语句开播前清场：只清缓冲 / 取消 drain，不调用 AudioOutputUnitStop。
 * Stop 会等渲染回调结束，在方法通道主线程上极易卡死；复用时让 unit
 * 继续跑（空缓冲输出静音），下一句 PCM 直接写入即可。
 */
- (void)prepareForReuse {
    @synchronized (self) {
        cancelDrainWatchdogLocked(self);
        _draining = NO;
        _onDrained = nil;
        _dataSize = 0;
        _writeOffset = 0;
        _readOffset = 0;
        // DRAINING → PLAYING：unit 仍在跑，TTS_EVENT_START 里 start 会早退
        if (_state == PLAYER_STATE_DRAINING) {
            _state = PLAYER_STATE_PLAYING;
        }
    }
    NSLog(@"TTSPlayer: prepared for reuse (no AudioOutputUnitStop)");
}

/**
 * 确保有可用 unit：同采样率直接复用；采样率变化或未创建则重建。
 * AVAudioSession 仅在真正新建 unit 时激活一次。
 */
- (BOOL)ensureCreatedWithSampleRate:(int)sampleRate {
    if (_playUnit != NULL && _sampleRate == sampleRate) {
        return YES;
    }
    if (_playUnit != NULL) {
        [self releasePlayer];
    }
    return [self createWithSampleRate:sampleRate];
}

- (BOOL)createWithSampleRate:(int)sampleRate {
    NSError *error = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (![session setCategory:AVAudioSessionCategoryPlayback
                      mode:AVAudioSessionModeDefault
                   options:AVAudioSessionCategoryOptionMixWithOthers
                     error:&error]) {
        NSLog(@"TTSPlayer: set AVAudioSession category failed: %@", error);
        return NO;
    }
    if (![session setActive:YES error:&error]) {
        NSLog(@"TTSPlayer: activate AVAudioSession failed: %@", error);
        return NO;
    }

    memset(&_format, 0, sizeof(_format));
    _format.mSampleRate = sampleRate;
    _format.mFormatID = kAudioFormatLinearPCM;
    _format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    _format.mBytesPerPacket = 2;
    _format.mFramesPerPacket = 1;
    _format.mBytesPerFrame = 2;
    _format.mChannelsPerFrame = 1;
    _format.mBitsPerChannel = 16;

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    OSStatus status = AudioComponentInstanceNew(comp, &_playUnit);
    if (status != noErr) {
        NSLog(@"TTSPlayer: AudioComponentInstanceNew failed: %d", (int)status);
        return NO;
    }

    status = AudioUnitSetProperty(_playUnit,
                                  kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Input,
                                  0,
                                  &_format,
                                  sizeof(_format));
    if (status != noErr) {
        NSLog(@"TTSPlayer: set StreamFormat failed: %d", (int)status);
        return NO;
    }

    UInt32 playFlag = 1;
    AudioUnitSetProperty(_playUnit,
                         kAudioOutputUnitProperty_EnableIO,
                         kAudioUnitScope_Output,
                         0,
                         &playFlag,
                         sizeof(playFlag));

    AURenderCallbackStruct callback;
    callback.inputProc = PlayCallback;
    callback.inputProcRefCon = (__bridge void *)self;
    status = AudioUnitSetProperty(_playUnit,
                                  kAudioUnitProperty_SetRenderCallback,
                                  kAudioUnitScope_Global,
                                  0,
                                  &callback,
                                  sizeof(callback));
    if (status != noErr) {
        NSLog(@"TTSPlayer: set RenderCallback failed: %d", (int)status);
        return NO;
    }

    status = AudioUnitInitialize(_playUnit);
    if (status != noErr) {
        NSLog(@"TTSPlayer: AudioUnitInitialize failed: %d", (int)status);
        return NO;
    }

    _sampleRate = sampleRate;
    _state = PLAYER_STATE_INIT;
    NSLog(@"TTSPlayer: created with sampleRate=%d", sampleRate);
    return YES;
}

static void cancelDrainWatchdogLocked(NuiAudioPlayer *player) {
    if (player->_drainWatchdog) {
        dispatch_block_cancel(player->_drainWatchdog);
        player->_drainWatchdog = nil;
    }
}

static void armDrainWatchdogLocked(NuiAudioPlayer *player) {
    cancelDrainWatchdogLocked(player);
    __weak NuiAudioPlayer *weakPlayer = player;
    dispatch_block_t block = dispatch_block_create(0, ^{
        NuiAudioPlayer *strong = weakPlayer;
        if (!strong) return;
        @synchronized (strong) {
            if (strong->_state == PLAYER_STATE_DRAINING && strong.onDrained) {
                NSLog(@"TTSPlayer: drain absolute timeout");
                finishDrainLocked(strong);
            }
        }
    });
    player->_drainWatchdog = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDrainPausedTimeoutSec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(),
                   block);
}

/**
 * 调用方需已持有 @synchronized(player)。
 * 故意不调用 AudioOutputUnitStop：在主线程持锁 Stop 会等渲染回调，
 * 回调又要同锁 → 死锁，Sentry 报 fully-blocking App Hang。
 * unit 继续跑、空缓冲输出静音；下一句 start / prepareForReuse 直接写 PCM。
 */
static void finishDrainLocked(NuiAudioPlayer *player) {
    cancelDrainWatchdogLocked(player);
    player->_state = PLAYER_STATE_STOPPED;
    player->_draining = NO;
    void (^completion)(void) = player.onDrained;
    player.onDrained = nil;
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion();
        });
    }
}

static OSStatus PlayCallback(void *inRefCon,
                             AudioUnitRenderActionFlags *ioActionFlags,
                             const AudioTimeStamp *inTimeStamp,
                             UInt32 inBusNumber,
                             UInt32 inNumberFrames,
                             AudioBufferList *ioData) {
    NuiAudioPlayer *player = (__bridge NuiAudioPlayer *)inRefCon;
    UInt32 requestedBytes = ioData->mBuffers[0].mDataByteSize;
    char *output = (char *)ioData->mBuffers[0].mData;

    @synchronized (player) {
        int available = [player availableBytes];
        if (available > 0) {
            int toRead = (int)requestedBytes < available ? (int)requestedBytes : available;
            [player readBytes:output length:toRead];
            if (toRead < (int)requestedBytes) {
                memset(output + toRead, 0, requestedBytes - toRead);
            }
        } else {
            memset(output, 0, requestedBytes);
            if (player.draining && player->_state == PLAYER_STATE_DRAINING) {
                finishDrainLocked(player);
            }
        }
    }
    return noErr;
}

- (void)start {
    @synchronized (self) {
        // 复用路径下 unit 常已在跑（drain 后不停机）；只恢复状态，避免无谓 Start
        if (_state == PLAYER_STATE_PLAYING) return;
        _state = PLAYER_STATE_PLAYING;
        _draining = NO;
        _onDrained = nil;
        _writeOffset = 0;
        _readOffset = 0;
        _dataSize = 0;
    }
    OSStatus status = AudioOutputUnitStart(_playUnit);
    if (status != noErr) {
        NSLog(@"TTSPlayer: AudioOutputUnitStart failed: %d", (int)status);
    } else {
        NSLog(@"TTSPlayer: started");
    }
}

- (void)writeData:(const char *)data length:(int)len {
    @synchronized (self) {
        int remaining = _capacity - _dataSize;
        if (len > remaining) {
            NSLog(@"TTSPlayer: buffer overflow, dropping %d bytes", len - remaining);
            len = remaining;
        }
        if (len <= 0) return;

        // Wrap-around write to circular buffer
        char *buf = (char *)_buffer.mutableBytes;
        int firstWrite = _writeOffset + len <= _capacity ? len : _capacity - _writeOffset;
        memcpy(buf + _writeOffset, data, firstWrite);
        if (firstWrite < len) {
            memcpy(buf, data + firstWrite, len - firstWrite);
        }
        _writeOffset = (_writeOffset + len) % _capacity;
        _dataSize += len;
    }
}

- (int)readBytes:(char *)out length:(int)len {
    int toRead = _dataSize < len ? _dataSize : len;
    if (toRead <= 0) return 0;

    char *buf = (char *)_buffer.mutableBytes;
    int firstRead = _readOffset + toRead <= _capacity ? toRead : _capacity - _readOffset;
    memcpy(out, buf + _readOffset, firstRead);
    if (firstRead < toRead) {
        memcpy(out + firstRead, buf, toRead - firstRead);
    }
    _readOffset = (_readOffset + toRead) % _capacity;
    _dataSize -= toRead;
    return toRead;
}

- (int)availableBytes {
    return _dataSize;
}

/**
 * END：排空缓冲后在主线程回调 completion（真正的「播完」）。
 * SDK 的 END 只表示合成结束，此时缓冲里通常还有没播的 PCM。
 * pause 期间渲染回调停摆：有余量则等 resume，并挂绝对超时兜底。
 */
- (void)drainWithCompletion:(void (^)(void))completion {
    @synchronized (self) {
        _draining = YES;
        cancelDrainWatchdogLocked(self);
        BOOL hasData = _dataSize > 0;
        BOOL canDrain = (_state == PLAYER_STATE_PLAYING || _state == PLAYER_STATE_DRAINING);
        if (hasData && canDrain) {
            _onDrained = completion;
            _state = PLAYER_STATE_DRAINING;
            // pause 时 unit 已停，resume 后继续；绝对超时避免永远无 ttsEnd
            armDrainWatchdogLocked(self);
        } else {
            // 没有可播的数据：等不到渲染回调，当场完成（必须先挂上 completion）
            _onDrained = completion;
            finishDrainLocked(self);
        }
    }
    NSLog(@"TTSPlayer: draining, remaining=%d bytes", _dataSize);
}

- (void)stop {
    // 日常打断只用 prepareForReuse。此处 Stop 仅给最终 releasePlayer 用。
    @synchronized (self) {
        cancelDrainWatchdogLocked(self);
        _state = PLAYER_STATE_STOPPED;
        _draining = NO;
        _onDrained = nil;
        _dataSize = 0;
        _writeOffset = 0;
        _readOffset = 0;
    }
    // 绝不在持锁时 Stop；且勿在主线程调用（release 已在 sdkQueue）
    if (_playUnit) {
        AudioOutputUnitStop(_playUnit);
    }
    NSLog(@"TTSPlayer: stopped");
}

- (void)pausePlayback {
    BOOL shouldStop = NO;
    @synchronized (self) {
        if (_state == PLAYER_STATE_PLAYING || _state == PLAYER_STATE_DRAINING) {
            shouldStop = YES;
            // 已在排空且缓冲已空：渲染不会再跑，当场完成，避免漏 ttsEnd
            if (_state == PLAYER_STATE_DRAINING && _dataSize <= 0) {
                finishDrainLocked(self);
                shouldStop = NO;
            }
        }
    }
    // pause 必须停 unit；放到后台队列，避免主线程 / 持锁死锁
    if (shouldStop && _playUnit) {
        AudioUnit unit = _playUnit;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            AudioOutputUnitStop(unit);
        });
    }
}

- (void)resumePlayback {
    BOOL shouldStart = NO;
    @synchronized (self) {
        if (_state == PLAYER_STATE_PLAYING || _state == PLAYER_STATE_DRAINING) {
            shouldStart = YES;
        }
    }
    if (shouldStart) {
        AudioOutputUnitStart(_playUnit);
    }
}

- (void)releasePlayer {
    [self stop];
    if (_playUnit) {
        AudioOutputUnitStop(_playUnit);
        AudioUnitUninitialize(_playUnit);
        AudioComponentInstanceDispose(_playUnit);
        _playUnit = NULL;
    }
    _sampleRate = 0;
    _state = PLAYER_STATE_IDLE;
    NSLog(@"TTSPlayer: released");
}

/**
 * 最终 teardown 时异步去激活会话；勿在采样率重建路径调用，
 * 否则会与紧接着的 setActive:YES 竞态。
 */
- (void)deactivateSessionAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:&error];
        if (error) {
            NSLog(@"TTSPlayer: deactivate AVAudioSession failed: %@", error);
        }
    });
}

- (void)dealloc {
    [self releasePlayer];
}

@end

#pragma mark - NuiTtsHandler

@interface NuiTtsHandler ()
@property (nonatomic, strong) NeoNuiTts *nuiTts;
@property (nonatomic, strong) NuiAudioPlayer *audioPlayer;
@property (nonatomic, assign) BOOL initialized;
/**
 * 会话世代：每次 start / cancel / release 以及 SDK 的 CANCEL / ERROR 递增。
 * END 之后迟到的「播完」只有世代仍一致才上报，避免把下一句误判成已播完。
 * 通过 [bumpSessionGen] 在 @synchronized 下自增，避免回调线程与主线程丢更新。
 */
@property (assign) NSUInteger sessionGen;
/**
 * 所有 NeoNuiTts / 播放器控制串行执行。
 * nui_tts_play 等会在 SDK 内部 wait（TtsThreadMgr "no task active, wait here"），
 * 若跑在 Flutter 方法通道主线程会直接 Sentry App Hang。
 */
@property (nonatomic, strong) dispatch_queue_t sdkQueue;
@end

@implementation NuiTtsHandler

- (instancetype)initWithEventSink:(FlutterEventSink)eventSink {
    self = [super init];
    if (self) {
        _eventSink = eventSink;
        _nuiTts = [[NeoNuiTts alloc] init];
        _nuiTts.delegate = self;
        _audioPlayer = [[NuiAudioPlayer alloc] init];
        _initialized = NO;
        _sessionGen = 0;
        _sdkQueue = dispatch_queue_create("com.p1aywind.aliyun_voice.tts.sdk", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
    if ([call.method isEqualToString:@"tts_initialize"]) {
        [self handleInitialize:call result:result];
    } else if ([call.method isEqualToString:@"tts_start"]) {
        [self handleStart:call result:result];
    } else if ([call.method isEqualToString:@"tts_cancel"]) {
        [self handleCancel:result];
    } else if ([call.method isEqualToString:@"tts_pause"]) {
        [self handlePause:result];
    } else if ([call.method isEqualToString:@"tts_resume"]) {
        [self handleResume:result];
    } else if ([call.method isEqualToString:@"tts_release"]) {
        [self handleRelease:result];
    } else {
        result(FlutterMethodNotImplemented);
    }
}

#pragma mark - Methods

- (void)handleInitialize:(FlutterMethodCall *)call result:(FlutterResult)result {
    NSString *appKey = call.arguments[@"appKey"];
    NSString *token = call.arguments[@"token"];

    if (!appKey.length || !token.length) {
        result([FlutterError errorWithCode:@"INVALID_PARAMS" message:@"appKey and token are required" details:nil]);
        return;
    }

    NSString *deviceId = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"unknown";
    NSString *workPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    workPath = [workPath stringByAppendingPathComponent:@"nui_tts_workspace"];

    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;

        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:workPath withIntermediateDirectories:YES attributes:nil error:nil];
        [self copySDKResources:workPath];

        NSString *params = [NSString stringWithFormat:
            @"{\"app_key\":\"%@\",\"token\":\"%@\",\"device_id\":\"%@\","
            "\"url\":\"wss://nls-gateway.cn-shanghai.aliyuncs.com:443/ws/v1\","
            "\"workspace\":\"%@\",\"mode_type\":\"2\",\"service_protocol\":\"0\"}",
            appKey, token, deviceId, workPath];

        int ret = [self.nuiTts nui_tts_initialize:[params UTF8String]
                                          logLevel:NUI_LOG_LEVEL_VERBOSE
                                           saveLog:YES];
        if (ret == 0) {
            self.initialized = YES;
            result(@(YES));
        } else {
            result([FlutterError errorWithCode:@"TTS_INIT_FAILED"
                                       message:[NSString stringWithFormat:@"tts_initialize returned %d", ret]
                                       details:nil]);
        }
    });
}

- (void)handleStart:(FlutterMethodCall *)call result:(FlutterResult)result {
    NSString *text = call.arguments[@"text"];
    NSString *voice = call.arguments[@"voice"] ?: @"xiaoyun";
    int sampleRate = [call.arguments[@"sampleRate"] intValue] ?: 16000;
    float speed = [call.arguments[@"speed"] floatValue] ?: 1.0;
    float volume = [call.arguments[@"volume"] floatValue] ?: 1.0;

    if (!text.length) {
        result([FlutterError errorWithCode:@"INVALID_PARAMS" message:@"text is required" details:nil]);
        return;
    }

    // 立刻回主线程：nui_tts_play 可能在 TtsThreadMgr 上阻塞等待，绝不能占方法通道。
    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;

        if (!self.initialized) {
            result([FlutterError errorWithCode:@"NOT_INITIALIZED" message:@"TTS not initialized" details:nil]);
            return;
        }

        // 复用播放器：清缓冲（不停 unit）；仅采样率变化或未创建时才建 AudioUnit。
        // 不要在此 nui_tts_cancel——CANCEL 回调会再 bumpSessionGen，把本句会话作废。
        [self bumpSessionGen];
        [self.audioPlayer prepareForReuse];
        if (![self.audioPlayer ensureCreatedWithSampleRate:sampleRate]) {
            [self.audioPlayer releasePlayer];
            result([FlutterError errorWithCode:@"TTS_PLAYER_ERROR" message:@"Failed to create audio player" details:nil]);
            return;
        }

        [self.nuiTts nui_tts_set_param:"font_name" value:[voice UTF8String]];
        [self.nuiTts nui_tts_set_param:"sample_rate" value:[[NSString stringWithFormat:@"%d", sampleRate] UTF8String]];
        [self.nuiTts nui_tts_set_param:"speed_level" value:[[NSString stringWithFormat:@"%f", speed] UTF8String]];
        [self.nuiTts nui_tts_set_param:"volume" value:[[NSString stringWithFormat:@"%f", volume] UTF8String]];
        [self.nuiTts nui_tts_set_param:"play_audio" value:"0"];

        int charNum = [self.nuiTts nui_tts_get_num_of_chars:[text UTF8String]];
        [self.nuiTts nui_tts_set_param:"tts_version" value:charNum > 300 ? "1" : "0"];

        int ret = [self.nuiTts nui_tts_play:"1" taskId:"" text:[text UTF8String]];
        if (ret == 0) {
            result(@(YES));
        } else {
            [self.audioPlayer prepareForReuse];
            result([FlutterError errorWithCode:@"TTS_START_FAILED"
                                         message:[NSString stringWithFormat:@"startTts returned %d", ret]
                                         details:nil]);
        }
    });
}

- (void)handleCancel:(FlutterResult)result {
    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;
        if (!self.initialized) {
            result([FlutterError errorWithCode:@"NOT_INITIALIZED" message:@"TTS not initialized" details:nil]);
            return;
        }
        [self bumpSessionGen];
        // 不用 stop()：AudioOutputUnitStop 可能阻塞；清缓冲即可
        [self.audioPlayer prepareForReuse];
        int ret = [self.nuiTts nui_tts_cancel:""];
        if (ret == 0) result(@(YES));
        else result([FlutterError errorWithCode:@"TTS_CANCEL_FAILED"
                                         message:[NSString stringWithFormat:@"cancelTts returned %d", ret]
                                         details:nil]);
    });
}

- (void)handlePause:(FlutterResult)result {
    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;
        if (!self.initialized) {
            result([FlutterError errorWithCode:@"NOT_INITIALIZED" message:@"TTS not initialized" details:nil]);
            return;
        }
        [self.audioPlayer pausePlayback];
        int ret = [self.nuiTts nui_tts_pause];
        if (ret == 0) result(@(YES));
        else result([FlutterError errorWithCode:@"TTS_PAUSE_FAILED"
                                         message:[NSString stringWithFormat:@"pauseTts returned %d", ret]
                                         details:nil]);
    });
}

- (void)handleResume:(FlutterResult)result {
    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;
        if (!self.initialized) {
            result([FlutterError errorWithCode:@"NOT_INITIALIZED" message:@"TTS not initialized" details:nil]);
            return;
        }
        [self.audioPlayer resumePlayback];
        int ret = [self.nuiTts nui_tts_resume];
        if (ret == 0) result(@(YES));
        else result([FlutterError errorWithCode:@"TTS_RESUME_FAILED"
                                         message:[NSString stringWithFormat:@"resumeTts returned %d", ret]
                                         details:nil]);
    });
}

- (void)handleRelease:(FlutterResult)result {
    __weak NuiTtsHandler *weakSelf = self;
    dispatch_async(_sdkQueue, ^{
        NuiTtsHandler *self = weakSelf;
        if (!self) return;
        if (!self.initialized) {
            result(@(YES));
            return;
        }
        [self bumpSessionGen];
        [self.audioPlayer releasePlayer];
        [self.audioPlayer deactivateSessionAsync];
        int ret = [self.nuiTts nui_tts_release];
        self.initialized = NO;
        if (ret == 0) result(@(YES));
        else result([FlutterError errorWithCode:@"TTS_RELEASE_FAILED"
                                         message:[NSString stringWithFormat:@"tts_release returned %d", ret]
                                         details:nil]);
    });
}

#pragma mark - NeoNuiTtsDelegate

- (void)onNuiTtsEventCallback:(NuiSdkTtsEvent)event taskId:(char *)taskid code:(int)code {
    switch (event) {
        case TTS_EVENT_START:
            // Start player when TTS stream begins (matching demo pattern)
            [_audioPlayer start];
            [self sendEventOnMain:@"ttsStart" data:@{@"taskId": taskid ? @(taskid) : @""}];
            break;
        case TTS_EVENT_END: {
            // 合成结束 ≠ 播放结束：等缓冲播空后再上报 ttsEnd，
            // 否则下一句 start 会把本句还没播的尾巴截掉。
            // taskid 是 SDK 回调里的 C 字符串，回调返回后可能失效，先拷贝。
            NSString *endTaskId = taskid ? @(taskid) : @"";
            NSUInteger gen = self.sessionGen;
            __weak NuiTtsHandler *weakSelf = self;
            [_audioPlayer drainWithCompletion:^{
                [weakSelf emitTtsEndForGeneration:gen taskId:endTaskId];
            }];
            break;
        }
        case TTS_EVENT_CANCEL:
            [self bumpSessionGen];
            // 回调线程也可能落到主线程：勿 AudioOutputUnitStop，只清缓冲
            [_audioPlayer prepareForReuse];
            [self sendEventOnMain:@"ttsCancel" data:nil];
            break;
        case TTS_EVENT_PAUSE:
            [_audioPlayer pausePlayback];
            [self sendEventOnMain:@"ttsPause" data:nil];
            break;
        case TTS_EVENT_RESUME:
            [_audioPlayer resumePlayback];
            [self sendEventOnMain:@"ttsResume" data:nil];
            break;
        case TTS_EVENT_ERROR: {
            [self bumpSessionGen];
            const char *errMsg = [_nuiTts nui_tts_get_param:"error_msg"];
            [_audioPlayer prepareForReuse];
            [self sendEventOnMain:@"ttsError" data:@{
                @"code": @(code),
                @"message": errMsg ? @(errMsg) : @"TTS error",
                @"taskId": taskid ? @(taskid) : @""}
            ];
            break;
        }
        default:
            break;
    }
}

- (void)onNuiTtsUserdataCallback:(char *)info infoLen:(int)info_len buffer:(char *)buffer len:(int)len taskId:(char *)task_id {
    if (buffer && len > 0) {
        [_audioPlayer writeData:buffer length:len];
    }
}

- (void)onNuiTtsVolumeCallback:(int)volume taskId:(char *)task_id {
    // not used
}

#pragma mark - Helpers

/** 缓冲播空后上报 ttsEnd；统一走主线程，期间发生过 start/cancel/error 则丢弃。 */
- (void)emitTtsEndForGeneration:(NSUInteger)gen taskId:(NSString *)taskId {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.sessionGen != gen) return;
        [self sendEvent:@"ttsEnd" data:@{@"taskId": taskId ?: @""}];
    });
}

- (NSUInteger)bumpSessionGen {
    @synchronized (self) {
        return ++_sessionGen;
    }
}

- (void)sendEvent:(NSString *)type data:(NSDictionary *)data {
    NSMutableDictionary *event = [NSMutableDictionary dictionaryWithObject:type forKey:@"type"];
    if (data) [event addEntriesFromDictionary:data];
    if (_eventSink) _eventSink(event);
}

/// FlutterEventSink 只能在主线程调；SDK 回调落在哪个线程不确定，统一切主线程再发。
- (void)sendEventOnMain:(NSString *)type data:(NSDictionary *)data {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self sendEvent:type data:data];
    });
}

- (void)copySDKResources:(NSString *)workPath {
    NSBundle *sdkBundle = [NSBundle bundleForClass:[NeoNuiTts class]];
    NSString *resourcePath = [sdkBundle pathForResource:@"Resources" ofType:@"bundle"];
    if (!resourcePath) return;

    NSBundle *resBundle = [NSBundle bundleWithPath:resourcePath];
    if (!resBundle) return;

    NSString *copylistPath = [resBundle pathForResource:@"copylist" ofType:@"txt"];
    if (!copylistPath) return;

    NSString *copylist = [NSString stringWithContentsOfFile:copylistPath encoding:NSUTF8StringEncoding error:nil];
    NSArray *items = [copylist componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *item in items) {
        NSString *trimmed = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length == 0) continue;

        NSString *srcPath = [resBundle.resourcePath stringByAppendingPathComponent:trimmed];
        NSString *dstPath = [workPath stringByAppendingPathComponent:trimmed];

        if ([fm fileExistsAtPath:dstPath]) continue;

        NSString *dstDir = [dstPath stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm copyItemAtPath:srcPath toPath:dstPath error:nil];
    }
}

@end
