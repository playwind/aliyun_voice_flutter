import { audio } from '@kit.AudioKit';

// FIFO queue for PCM audio data (from demo Common.ets)
export class Uint8ArrayFIFOQueue {
  private queue: Uint8Array[] = [];
  private totalLength: number = 0;

  enqueue(data: Uint8Array) {
    this.queue.push(data);
    this.totalLength += data.length;
  }

  dequeue(length: number): Uint8Array | undefined {
    if (length <= 0 || this.totalLength === 0) {
      return undefined;
    }
    if (length >= this.totalLength) {
      const result = new Uint8Array(this.totalLength);
      let offset = 0;
      for (const chunk of this.queue) {
        result.set(chunk, offset);
        offset += chunk.length;
      }
      this.clear();
      return result;
    }
    const result = new Uint8Array(length);
    let bytesRead = 0;
    while (bytesRead < length && this.queue.length > 0) {
      const chunk = this.queue[0];
      const bytesToCopy = Math.min(chunk.length, length - bytesRead);
      result.set(chunk.subarray(0, bytesToCopy), bytesRead);
      bytesRead += bytesToCopy;
      if (bytesToCopy < chunk.length) {
        this.queue[0] = chunk.subarray(bytesToCopy);
      } else {
        this.queue.shift();
      }
    }
    this.totalLength -= bytesRead;
    return result;
  }

  getTotalLength(): number {
    return this.totalLength;
  }

  clear() {
    this.queue = [];
    this.totalLength = 0;
  }
}

// AudioRenderer callback interface
export interface IAudioRendererCallback {
  onPlayerData(data: ArrayBuffer): audio.AudioDataCallbackResult;
  onStateChanged(state: audio.AudioState): void;
}

// AudioCapturer callback interface
export interface IAudioCapturerCallback {
  onRecorderData(buffer: ArrayBuffer): void;
  onStateChanged(state: audio.AudioState): void;
}

// AudioRenderer wrapper for TTS playback
export class AudioRendererWrapper {
  private renderer: audio.AudioRenderer | undefined;
  private callback: IAudioRendererCallback;
  private finishSend: boolean = false;
  /** 异步 create 完成前的挂起开播请求：0=无 1=start(清 finish) 2=resume(保留 finish)。 */
  private pendingStartMode: number = 0;
  private state: audio.AudioState = audio.AudioState.STATE_NEW;
  private sampleRate: number = 0;

  constructor(callback: IAudioRendererCallback) {
    this.callback = callback;
  }

  /**
   * 新语句开播前清场：停播并清 finish，不销毁 renderer。
   */
  prepareForReuse(): void {
    this.pendingStartMode = 0;
    this.finishSend = false;
    try {
      this.renderer?.stop();
    } catch (e) {
      console.error(`AudioRenderer prepareForReuse stop failed: ${e}`);
    }
  }

  /**
   * 同采样率复用；采样率变化或未创建则重建。
   */
  async ensureCreated(sampleRate: number): Promise<boolean> {
    if (this.renderer && this.sampleRate === sampleRate) {
      return true;
    }
    if (this.renderer) {
      this.release();
    }
    return this.create(sampleRate);
  }

  create(sampleRate: number): boolean {
    this.sampleRate = sampleRate;
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: sampleRate as audio.AudioSamplingRate,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const rendererInfo: audio.AudioRendererInfo = {
      usage: audio.StreamUsage.STREAM_USAGE_VOICE_ASSISTANT,
      rendererFlags: 0
    };
    const options: audio.AudioRendererOptions = {
      streamInfo: streamInfo,
      rendererInfo: rendererInfo
    };
    try {
      audio.createAudioRenderer(options, (err, data) => {
        if (err) {
          console.error(`AudioRenderer Created Error: ${err}`);
          return;
        }
        this.renderer = data;
        this.renderer.on('writeData', (buffer: ArrayBuffer) => {
          return this.callback.onPlayerData(buffer);
        });
        this.renderer.on('stateChange', (state: audio.AudioState) => {
          this.state = state;
          this.callback.onStateChanged(state);
        });
        if (this.pendingStartMode !== 0) {
          const mode = this.pendingStartMode;
          this.pendingStartMode = 0;
          this.doStart(mode === 1);
        }
      });
      return true;
    } catch (e) {
      console.error(`AudioRenderer create failed: ${e}`);
      return false;
    }
  }

  private doStart(resetFinish: boolean) {
    if (resetFinish) {
      this.finishSend = false;
    }
    this.renderer?.start();
  }

  /** 新会话开播：清空 finishSend。 */
  start() {
    if (this.renderer) {
      this.doStart(true);
    } else {
      this.pendingStartMode = 1;
    }
  }

  /**
   * pause 之后恢复：不碰 finishSend。
   * END 已到时必须保留 finish 标记，resume 后才能继续补尾并上报 ttsEnd。
   */
  resume() {
    if (this.renderer) {
      this.doStart(false);
    } else {
      // 勿覆盖已有的 start(1)：新会话 start 优先于 resume
      if (this.pendingStartMode === 0) {
        this.pendingStartMode = 2;
      }
    }
  }

  /** 暂停播放（对齐 Android AudioTrack.pause / iOS AudioOutputUnitStop）。 */
  pause() {
    try {
      this.renderer?.pause();
    } catch (e) {
      console.error(`AudioRenderer pause failed: ${e}`);
    }
  }

  stop() {
    this.pendingStartMode = 0;
    this.renderer?.stop();
  }

  release() {
    this.pendingStartMode = 0;
    this.finishSend = false;
    this.sampleRate = 0;
    this.renderer?.release();
    this.renderer = undefined;
  }

  /**
   * 最终 teardown：若仍在排空则短等再释放。日常 start 不再走此路径。
   */
  async waitAndRelease(): Promise<void> {
    if (!this.renderer) {
      return;
    }
    const isPlaying = this.state === audio.AudioState.STATE_RUNNING ||
      this.state === audio.AudioState.STATE_PAUSED;
    if (isPlaying && this.finishSend) {
      await this.waitForState(audio.AudioState.STATE_STOPPED, 3000);
    }
    this.release();
  }

  private waitForState(targetState: audio.AudioState, timeoutMs: number): Promise<void> {
    return new Promise((resolve) => {
      if (this.state === targetState || !this.renderer) {
        resolve();
        return;
      }
      const timer = setTimeout(() => {
        resolve();
      }, timeoutMs);
      const handler = (state: audio.AudioState) => {
        if (state === targetState) {
          clearTimeout(timer);
          resolve();
        }
      };
      this.renderer?.on('stateChange', handler);
    });
  }

  setFinishSend(finish: boolean) {
    this.finishSend = finish;
  }

  checkFinish(): boolean {
    return this.finishSend;
  }

  /** renderer 是否处于运行态（没在跑就不会再来 writeData 回调）。 */
  isRunning(): boolean {
    return this.state === audio.AudioState.STATE_RUNNING;
  }

  /** 是否处于 pause（resume/start 后 writeData 会继续）。 */
  isPaused(): boolean {
    return this.state === audio.AudioState.STATE_PAUSED;
  }
}

// AudioCapturer wrapper for ASR recording
export class AudioCapturerWrapper {
  private capturer: audio.AudioCapturer | undefined;
  private callback: IAudioCapturerCallback;
  private pendingStart: boolean = false;

  constructor(callback: IAudioCapturerCallback) {
    this.callback = callback;
  }

  create(): boolean {
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo
    };
    try {
      audio.createAudioCapturer(options).then((data) => {
        this.capturer = data;
        this.capturer.on('readData', (buffer: ArrayBuffer) => {
          this.callback.onRecorderData(buffer);
        });
        this.capturer.on('stateChange', (state: audio.AudioState) => {
          this.callback.onStateChanged(state);
        });
        if (this.pendingStart) {
          this.pendingStart = false;
          this.capturer.start();
        }
      }).catch((err: Error) => {
        console.error(`AudioCapturer Created Error: ${err}`);
        this.capturer = undefined;
      });
      return true;
    } catch (e) {
      console.error(`AudioCapturer create failed: ${e}`);
      return false;
    }
  }

  start() {
    if (this.capturer) {
      this.capturer.start();
    } else {
      this.pendingStart = true;
    }
  }

  stop() {
    this.pendingStart = false;
    this.capturer?.stop();
  }

  release() {
    this.pendingStart = false;
    this.capturer?.release();
    this.capturer = undefined;
  }
}
