import 'dart:async';

import 'package:flutter/services.dart';

import 'models/tts_event.dart';

export 'models/tts_event.dart';

class AliyunTtsService {
  static const _method = MethodChannel('com.p1aywind.aliyun_voice/tts');
  static const _event = EventChannel('com.p1aywind.aliyun_voice/tts_events');

  Stream<TtsEvent>? _stream;

  /// 事件流，监听 TTS 所有回调事件
  ///
  /// `ttsEnd` 表示**播放完成**（三端一致）：SDK 合成结束且播放器把剩余
  /// PCM 播完之后才上报，不是「合成结束」。连续播报时，收到 `ttsEnd`
  /// 再 `start` 下一句才不会截断本句。
  ///
  /// 若在尾声 [pause] 且迟迟不 [resume]，`ttsEnd` 会推迟到 resume 之后
  /// （或约 30s 绝对超时），连续播报请勿在等 `ttsEnd` 时长期停在 pause。
  Stream<TtsEvent> get eventStream {
    return _stream ??= _event.receiveBroadcastStream().map(
          (e) => TtsEvent.fromMap(e as Map<dynamic, dynamic>),
        );
  }

  /// 初始化 TTS SDK
  ///
  /// [appKey] 阿里云项目 AppKey
  /// [token] 访问 Token
  Future<void> initialize({
    required String appKey,
    required String token,
  }) async {
    await _method.invokeMethod<bool>('tts_initialize', {
      'appKey': appKey,
      'token': token,
    });
  }

  /// 开始语音合成
  ///
  /// 会打断当前正在播放的一句：native 侧复用同一播放器，只清缓冲后开新会话
  /// （仅采样率变化或 [release] 后才重建）。连续播报时，下一句仍应在上一句的
  /// `ttsEnd` 之后再 start，否则会截断本句尾巴。
  /// [text] 合成文本
  /// [voice] 发音人，默认 xiaoyun，可选值参见 https://help.aliyun.com/document_detail/84435.html
  /// [sampleRate] 采样率，默认 16000
  /// [speed] 语速，默认 1.0
  /// [volume] 音量，默认 1.0
  Future<void> start({
    required String text,
    String voice = 'xiaoyun',
    int sampleRate = 16000,
    double speed = 1.0,
    double volume = 1.0,
  }) async {
    await _method.invokeMethod<bool>('tts_start', {
      'text': text,
      'voice': voice,
      'sampleRate': sampleRate,
      'speed': speed,
      'volume': volume,
    });
  }

  /// 取消语音合成
  Future<void> cancel() async {
    await _method.invokeMethod<bool>('tts_cancel');
  }

  /// 暂停语音合成与播放
  ///
  /// 若合成已 END、播放器正在排空，pause 会推迟 `ttsEnd` 直到 [resume]
  /// （或约 30s 超时）。
  Future<void> pause() async {
    await _method.invokeMethod<bool>('tts_pause');
  }

  /// 恢复语音合成与播放；排空中的一句会继续播完并补发 `ttsEnd`。
  Future<void> resume() async {
    await _method.invokeMethod<bool>('tts_resume');
  }

  /// 释放 TTS SDK 资源
  Future<void> release() async {
    await _method.invokeMethod<bool>('tts_release');
    _stream = null;
  }
}
