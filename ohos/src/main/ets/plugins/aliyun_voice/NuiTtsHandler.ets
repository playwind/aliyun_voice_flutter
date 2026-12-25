import { NativeNui, Constants, NuiSdkTtsEvent, NuiTtsSdkListener } from 'neonui';
import { audio } from '@kit.AudioKit';
import { Uint8ArrayFIFOQueue, AudioRendererWrapper, IAudioRendererCallback } from './NuiAudioHelper';
import { ErrorResult, TaskIdData, ErrorWithTaskIdData, ErrorCodeData, createError, mergeEventData } from './types';

export type TtsEventSink = (event: Record<string, Object>) => void;

/** 队列排空后，停 renderer 前补写的静音块数（把 renderer 内部缓冲里的尾巴带出去）。 */
const FINISH_PAD_BUFFERS: number = 2;

export class NuiTtsHandler implements NuiTtsSdkListener, IAudioRendererCallback {
  private nuiTts: NativeNui | undefined;
  private audioQueue: Uint8ArrayFIFOQueue;
  private audioRenderer: AudioRendererWrapper;
  private eventSink: TtsEventSink;
  private initialized: boolean = false;
  private context: Context;
  /** 会话世代：start/cancel/release 及 SDK CANCEL/ERROR 递增，用来丢弃迟到的「播完」。 */
  private sessionGen: number = 0;
  /** END 已到、等 renderer 排空后上报的会话世代与任务号（-1 = 无待上报）。 */
  private pendingEndGen: number = -1;
  private pendingEndTaskId: string = '';
  /** 排空后已补写的静音块数。 */
  private finishPadCount: number = 0;
  /** pause 期间等不到 writeData 时的绝对超时（对齐 Android DRAIN_PAUSED_TIMEOUT）。 */
  private pendingEndTimer: number = -1;
  private static readonly PENDING_END_TIMEOUT_MS: number = 30000;

  constructor(eventSink: TtsEventSink, context: Context) {
    this.eventSink = eventSink;
    this.context = context;
    this.audioQueue = new Uint8ArrayFIFOQueue();
    this.audioRenderer = new AudioRendererWrapper(this);
  }

  handleMethodCall(method: string, args: Record<string, Object>): Object | null {
    switch (method) {
      case 'tts_initialize':
        return this.handleInitialize(args);
      case 'tts_cancel':
        return this.handleCancel();
      case 'tts_pause':
        return this.handlePause();
      case 'tts_resume':
        return this.handleResume();
      case 'tts_release':
        return this.handleRelease();
      default:
        return null;
    }
  }

  private handleInitialize(args: Record<string, Object>): Object {
    const appKey = args['appKey'] as string;
    const token = args['token'] as string;
    if (!appKey || !token) {
      return createError('INVALID_PARAMS', 'appKey and token are required');
    }

    this.nuiTts = new NativeNui(Constants.ModeType.MODE_TTS, 'tts_flutter');
    const workspace = this.context.resourceDir + '/resources_cloud';
    const deviceId = 'flutter_ohos_device';

    const ticket = JSON.stringify({
      'app_key': appKey,
      'token': token,
      'url': 'wss://nls-gateway.cn-shanghai.aliyuncs.com/ws/v1',
      'device_id': deviceId,
      'mode_type': '2',
      'workspace': workspace
    });

    const ret = this.nuiTts.tts_initialize(this, ticket, 1, false);
    if (ret === 0) {
      this.initialized = true;
      return true;
    } else {
      return createError('TTS_INIT_FAILED', `tts_initialize returned ${ret}`);
    }
  }

  async handleStartAsync(args: Record<string, Object>): Promise<Object> {
    if (!this.initialized || !this.nuiTts) {
      return createError('NOT_INITIALIZED', 'TTS not initialized');
    }
    const text = args['text'] as string;
    const voice = (args['voice'] as string) || 'xiaoyun';
    const sampleRate = (args['sampleRate'] as number) || 16000;
    const speed = (args['speed'] as number) || 1.0;
    const volume = (args['volume'] as number) || 1.0;

    if (!text) {
      return createError('INVALID_PARAMS', 'text is required');
    }

    // 复用 renderer：打断上一句并清缓冲；仅采样率变化或未创建时重建。
    this.sessionGen++;
    this.clearPendingEnd();
    this.audioQueue.clear();
    this.finishPadCount = 0;
    this.audioRenderer.prepareForReuse();
    const ok = await this.audioRenderer.ensureCreated(sampleRate);
    if (!ok) {
      return createError('TTS_PLAYER_ERROR', 'Failed to create audio renderer');
    }

    this.nuiTts.setParamTts('font_name', voice);
    this.nuiTts.setParamTts('encode_type', 'pcm');
    this.nuiTts.setParamTts('sample_rate', String(sampleRate));
    this.nuiTts.setParamTts('speed_level', String(speed));
    this.nuiTts.setParamTts('volume', String(volume));

    const charNum = this.nuiTts.getUtf8CharsNum(text);
    this.nuiTts.setParamTts('tts_version', charNum > 300 ? '1' : '0');

    // Start renderer and TTS
    this.audioRenderer.start();
    this.nuiTts.startTts('1', '', text);
    return true;
  }

  private handleCancel(): Object {
    if (!this.nuiTts) {
      return createError('NOT_INITIALIZED', 'TTS not initialized');
    }
    this.sessionGen++;
    this.clearPendingEnd();
    this.audioRenderer.stop();
    this.audioQueue.clear();
    const ret = this.nuiTts.cancelTts('');
    return ret === 0 ? true : createError('TTS_CANCEL_FAILED', `cancelTts returned ${ret}`);
  }

  private handlePause(): Object {
    if (!this.nuiTts) {
      return createError('NOT_INITIALIZED', 'TTS not initialized');
    }
    // 对齐 Android/iOS：pause 轨道，不 stop；已挂起的 pendingEnd 在 resume 后继续排空。
    this.audioRenderer.pause();
    const ret = this.nuiTts.pauseTts();
    return ret === 0 ? true : createError('TTS_PAUSE_FAILED', `pauseTts returned ${ret}`);
  }

  private handleResume(): Object {
    if (!this.nuiTts) {
      return createError('NOT_INITIALIZED', 'TTS not initialized');
    }
    // resume 不能清 finishSend，否则 END 后 pause→resume 会丢排空标记。
    this.audioRenderer.resume();
    const ret = this.nuiTts.resumeTts();
    return ret === 0 ? true : createError('TTS_RESUME_FAILED', `resumeTts returned ${ret}`);
  }

  private handleRelease(): Object {
    if (!this.nuiTts) {
      return true;
    }
    this.sessionGen++;
    this.clearPendingEnd();
    this.audioRenderer.stop();
    this.audioRenderer.release();
    const ret = this.nuiTts.tts_release();
    this.initialized = false;
    return ret === 0 ? true : createError('TTS_RELEASE_FAILED', `tts_release returned ${ret}`);
  }

  // NuiTtsSdkListener
  onTtsEventCallback(event: NuiSdkTtsEvent, taskId: string, code: number): void {
    if (event === NuiSdkTtsEvent.TTS_EVENT_START) {
      const data: Record<string, Object> = {};
      data['taskId'] = taskId || '';
      this.sendEvent('ttsStart', data);
    } else if (event === NuiSdkTtsEvent.TTS_EVENT_END) {
      // 合成结束 ≠ 播放结束：等 renderer 排空停掉后再上报 ttsEnd，
      // 否则下一句 start 会把本句还没播的尾巴截掉。
      this.finishPadCount = 0;
      this.audioRenderer.setFinishSend(true);
      this.armPendingEnd(taskId || '');
      // 仅在「没在跑、也不是 pause、队列已空」时当场上报——pause 时 writeData
      // 会停，但 resume 后仍会靠 finishSend 走补尾；队列非空时早发会截断尾巴。
      const canFireNow = !this.audioRenderer.isRunning()
        && !this.audioRenderer.isPaused()
        && this.audioQueue.getTotalLength() === 0;
      if (canFireNow) {
        this.flushPendingEnd();
      }
    } else if (event === NuiSdkTtsEvent.TTS_EVENT_CANCEL) {
      this.sessionGen++;
      this.clearPendingEnd();
      this.audioRenderer.stop();
      this.audioQueue.clear();
      this.sendEvent('ttsCancel', {});
    } else if (event === NuiSdkTtsEvent.TTS_EVENT_PAUSE) {
      this.audioRenderer.pause();
      this.sendEvent('ttsPause', {});
    } else if (event === NuiSdkTtsEvent.TTS_EVENT_RESUME) {
      this.audioRenderer.resume();
      this.sendEvent('ttsResume', {});
    } else if (event === NuiSdkTtsEvent.TTS_EVENT_ERROR) {
      this.sessionGen++;
      this.clearPendingEnd();
      const errMsg = this.nuiTts ? '' : 'TTS error';
      this.audioRenderer.stop();
      this.audioQueue.clear();
      const data: Record<string, Object> = {};
      data['code'] = code;
      data['message'] = errMsg;
      data['taskId'] = taskId || '';
      this.sendEvent('ttsError', data);
    }
  }

  onTtsDataCallback(info: string, infoLen: number, buffer: ArrayBuffer | null): void {
    if (buffer && buffer.byteLength > 0) {
      this.audioQueue.enqueue(new Uint8Array(buffer));
    }
  }

  onTtsVolCallback(vol: number): void {
    // not used
  }

  // IAudioRendererCallback
  onPlayerData(data: ArrayBuffer): audio.AudioDataCallbackResult {
    const chunk = this.audioQueue.dequeue(data.byteLength);
    if (chunk) {
      const target = new Uint8Array(data);
      target.set(chunk);
      return audio.AudioDataCallbackResult.VALID;
    } else {
      if (this.audioRenderer.checkFinish()) {
        return this.finishWithTailPadding(data);
      }
      return audio.AudioDataCallbackResult.INVALID;
    }
  }

  /**
   * 队列已空，但 renderer 内部还压着最后一块没播：先补 [FINISH_PAD_BUFFERS] 块
   * 静音把尾巴带出去再停，否则 stop() 会把它丢掉，听感仍是「播一半」。
   */
  private finishWithTailPadding(data: ArrayBuffer): audio.AudioDataCallbackResult {
    if (this.finishPadCount < FINISH_PAD_BUFFERS) {
      this.finishPadCount += 1;
      new Uint8Array(data).fill(0);
      return audio.AudioDataCallbackResult.VALID;
    }
    this.audioRenderer.stop();
    this.audioRenderer.setFinishSend(false);
    this.flushPendingEnd();
    return audio.AudioDataCallbackResult.INVALID;
  }

  /** 登记待上报的 ttsEnd，并启动 pause 场景下的绝对超时。 */
  private armPendingEnd(taskId: string): void {
    this.clearPendingEndTimer();
    this.pendingEndGen = this.sessionGen;
    this.pendingEndTaskId = taskId;
    this.pendingEndTimer = setTimeout(() => {
      this.pendingEndTimer = -1;
      console.warn('TTS pendingEnd absolute timeout; flushing ttsEnd');
      // 对齐 Android/iOS：超时也要停轨清 finish，避免后续 start 复用时状态脏。
      this.audioRenderer.setFinishSend(false);
      this.audioRenderer.stop();
      this.flushPendingEnd();
    }, NuiTtsHandler.PENDING_END_TIMEOUT_MS) as number;
  }

  private clearPendingEndTimer(): void {
    if (this.pendingEndTimer >= 0) {
      clearTimeout(this.pendingEndTimer);
      this.pendingEndTimer = -1;
    }
  }

  private clearPendingEnd(): void {
    this.clearPendingEndTimer();
    this.pendingEndGen = -1;
    this.pendingEndTaskId = '';
  }

  /** renderer 排空停掉后上报 ttsEnd；会话已被新的 start/cancel/error 顶掉则丢弃。 */
  private flushPendingEnd(): void {
    if (this.pendingEndGen < 0) {
      return;
    }
    const gen = this.pendingEndGen;
    const taskId = this.pendingEndTaskId;
    this.clearPendingEnd();
    if (gen !== this.sessionGen) {
      return;
    }
    this.sendTtsEnd(taskId);
  }

  private sendTtsEnd(taskId: string): void {
    const data: Record<string, Object> = {};
    data['taskId'] = taskId || '';
    this.sendEvent('ttsEnd', data);
  }

  onStateChanged(state: audio.AudioState): void {
    console.info(`TTS AudioRenderer state: ${state}`);
  }

  private sendEvent(type: string, data: Record<string, Object>) {
    const event = mergeEventData(type, data);
    this.eventSink(event);
  }
}
