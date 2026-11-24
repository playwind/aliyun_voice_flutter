#import <Flutter/Flutter.h>
#import "NuiAsrHandler.h"
#import "NuiTtsHandler.h"

/// 一个 EventChannel 配一个 StreamHandler，sink 直接交给对应 handler。
///
/// 不能让插件实例同时充当两个通道的 handler：`onListen` 里拿不到通道身份，
/// 只能靠「哪个槽还空着」猜——ASR 没人监听时，TTS 的 sink 会被存进 ASR 槽，
/// TTS 事件（含 ttsEnd）全部丢失，Dart 侧永远等不到播完。
@interface AliyunVoiceStreamHandler : NSObject <FlutterStreamHandler>
@property (nonatomic, copy) void (^onSink)(FlutterEventSink sink);
- (instancetype)initWithOnSink:(void (^)(FlutterEventSink sink))onSink;
@end

@implementation AliyunVoiceStreamHandler

- (instancetype)initWithOnSink:(void (^)(FlutterEventSink sink))onSink {
    self = [super init];
    if (self) {
        _onSink = onSink;
    }
    return self;
}

- (FlutterError *)onListenWithArguments:(id)arguments eventSink:(FlutterEventSink)events {
    self.onSink(events);
    return nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
    self.onSink(nil);
    return nil;
}

@end

@interface AliyunVoicePlugin : NSObject <FlutterPlugin>
@property (nonatomic, strong) NuiAsrHandler *asrHandler;
@property (nonatomic, strong) NuiTtsHandler *ttsHandler;
@property (nonatomic, copy) FlutterEventSink asrEventSink;
@property (nonatomic, copy) FlutterEventSink ttsEventSink;
@end

@implementation AliyunVoicePlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    AliyunVoicePlugin *instance = [[AliyunVoicePlugin alloc] init];

    FlutterMethodChannel *asrChannel = [FlutterMethodChannel
        methodChannelWithName:@"com.p1aywind.aliyun_voice/asr"
              binaryMessenger:registrar.messenger];
    [registrar addMethodCallDelegate:instance channel:asrChannel];

    FlutterEventChannel *asrEventChannel = [FlutterEventChannel
        eventChannelWithName:@"com.p1aywind.aliyun_voice/asr_events"
             binaryMessenger:registrar.messenger];
    [asrEventChannel setStreamHandler:[[AliyunVoiceStreamHandler alloc]
        initWithOnSink:^(FlutterEventSink sink) {
            // handler 可能还没创建（Dart 先 listen 后 initialize）：先存槽，创建时取用
            instance.asrEventSink = sink;
            instance.asrHandler.eventSink = sink;
        }]];

    FlutterMethodChannel *ttsChannel = [FlutterMethodChannel
        methodChannelWithName:@"com.p1aywind.aliyun_voice/tts"
              binaryMessenger:registrar.messenger];
    [registrar addMethodCallDelegate:instance channel:ttsChannel];

    FlutterEventChannel *ttsEventChannel = [FlutterEventChannel
        eventChannelWithName:@"com.p1aywind.aliyun_voice/tts_events"
             binaryMessenger:registrar.messenger];
    [ttsEventChannel setStreamHandler:[[AliyunVoiceStreamHandler alloc]
        initWithOnSink:^(FlutterEventSink sink) {
            instance.ttsEventSink = sink;
            instance.ttsHandler.eventSink = sink;
        }]];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
    if ([call.method hasPrefix:@"asr_"]) {
        if (!_asrHandler) {
            _asrHandler = [[NuiAsrHandler alloc] initWithEventSink:self.asrEventSink];
        }
        [_asrHandler handleMethodCall:call result:result];
    } else if ([call.method hasPrefix:@"tts_"]) {
        if (!_ttsHandler) {
            _ttsHandler = [[NuiTtsHandler alloc] initWithEventSink:self.ttsEventSink];
        }
        [_ttsHandler handleMethodCall:call result:result];
    } else {
        result(FlutterMethodNotImplemented);
    }
}

@end
