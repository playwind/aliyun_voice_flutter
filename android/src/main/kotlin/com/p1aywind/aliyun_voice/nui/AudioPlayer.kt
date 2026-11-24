package com.p1aywind.aliyun_voice.nui

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.SystemClock
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * PCM 播放器。
 *
 * 设计约束（对齐 iOS / OHOS）：
 * - END：只 [setFinish]，让播放线程排空后自行退出，不在回调里 join。
 *   SDK 的 END 只表示合成结束，播放器里通常还压着未播的 PCM；
 *   [setFinish] 登记的回调在排空、停掉 track **之后**才触发（即真正的
 *   「播完」），下一句 start 才不会截断本句。
 * - CANCEL/ERROR：[release] 同步摘掉当前 track/thread 引用，join/dispose 丢后台，
 *   避免 NUI 回调（常在主线程）上 join 卡死 Flutter UI 1～2s，
 *   且随后 start 可立刻建新 AudioTrack，不会被晚到的 release 误杀。
 * - start 前由 [NativeTtsWrapper] 调用 [prepareForStart] 清场。
 */
class AudioPlayer {

    companion object {
        private const val TAG = "AudioPlayer"
        private const val SAMPLE_RATE = 16000

        /** 16-bit 单声道：每帧 2 字节。 */
        private const val BYTES_PER_FRAME = 2

        /** 排空后等播放头追上已写入帧数的上限与轮询间隔。 */
        private const val DRAIN_TIMEOUT_MS = 500L
        /** pause 期间播放头不动：绝对上限，避免永远等不到 ttsEnd。 */
        private const val DRAIN_PAUSED_TIMEOUT_MS = 30_000L
        private const val DRAIN_POLL_MS = 10L

        private val releaseExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "aliyun-tts-audio-release").apply { isDaemon = true }
        }
    }

    private val generation = AtomicInteger(0)

    @Volatile private var audioTrack: AudioTrack? = null
    @Volatile private var isPlaying = false
    @Volatile private var playThread: Thread? = null
    @Volatile private var finishSending = false
    private val audioQueue = LinkedBlockingQueue<ByteArray>()

    /** 当前会话世代；后台 dispose 只清理匹配世代的资源。 */
    @Volatile private var sessionGen = 0

    /** 本会话 SDK 送来的 PCM 总字节数（诊断用）。 */
    private val receivedCounter = AtomicLong(0)

    /**
     * END 登记的「播完」回调及其交接状态。[finishLock] 下 [setFinish] 与
     * 播放线程退出互斥：[loopExited] 为 true 表示没有播放循环会来取回调，
     * 此时 END 当场回调。保证回调不丢不重。
     */
    private val finishLock = Any()
    private var drainedCallback: (() -> Unit)? = null
    private var loopExited = true

    fun create(sampleRate: Int = SAMPLE_RATE): Boolean {
        if (audioTrack != null) return true

        val bufferSize = AudioTrack.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        if (bufferSize == AudioTrack.ERROR || bufferSize == AudioTrack.ERROR_BAD_VALUE) {
            Log.e(TAG, "Failed to get minimum buffer size")
            return false
        }

        audioTrack = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(bufferSize)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()

        return true
    }

    fun play() {
        if (isPlaying) return
        isPlaying = true
        finishSending = false
        audioQueue.clear()
        receivedCounter.set(0)
        val gen = sessionGen
        synchronized(finishLock) {
            loopExited = false
            drainedCallback = null
        }

        playThread = Thread({
            try {
                playLoop(gen)
            } finally {
                markLoopExited(gen)
            }
        }, "aliyun-tts-audio-play").also { it.start() }
    }

    private fun playLoop(gen: Int) {
        val track = audioTrack
        var framesWritten = 0L
        try {
            track?.play()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "play failed: ${e.message}")
            isPlaying = false
            return
        }
        Log.i(TAG, "AudioTrack playing gen=$gen")

        while (sessionGen == gen && (isPlaying || audioQueue.isNotEmpty())) {
            val data = if (finishSending) {
                audioQueue.poll()
            } else {
                audioQueue.poll(20, TimeUnit.MILLISECONDS)
            }
            if (data != null) {
                try {
                    val written = track?.write(data, 0, data.size) ?: 0
                    if (written > 0) framesWritten += written / BYTES_PER_FRAME
                } catch (e: IllegalStateException) {
                    Log.w(TAG, "write failed: ${e.message}")
                    break
                }
            } else if (finishSending) {
                break
            }
        }

        // 会话已被新的 start / cancel / release 顶掉：旧 track 已交给后台释放，
        // 不能再碰共享状态（否则会把新会话的 isPlaying 清掉）
        if (sessionGen != gen) return

        awaitDrained(track, framesWritten, gen)
        if (sessionGen != gen) return
        isPlaying = false
        try {
            track?.stop()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "stop after play failed: ${e.message}")
        }
        Log.i(TAG, "AudioTrack stopped gen=$gen frames=$framesWritten")
    }

    /**
     * 等已写入的帧真正播完再停。`stop()` 文档上会排空剩余缓冲，但部分 ROM
     * 会立刻截断；这里轮询播放头位置。pause 期间播放头不动，等 resume；
     * 活跃播放超时 [DRAIN_TIMEOUT_MS]，pause 绝对上限 [DRAIN_PAUSED_TIMEOUT_MS]，
     * 避免永远等不到「播完」回调。
     */
    private fun awaitDrained(track: AudioTrack?, framesWritten: Long, gen: Int) {
        if (track == null || framesWritten <= 0) return
        val absoluteDeadline = SystemClock.uptimeMillis() + DRAIN_PAUSED_TIMEOUT_MS
        var activeDeadline = SystemClock.uptimeMillis() + DRAIN_TIMEOUT_MS
        try {
            while (sessionGen == gen) {
                val head = track.playbackHeadPosition.toLong() and 0xffffffffL
                if (head >= framesWritten) return
                val now = SystemClock.uptimeMillis()
                val paused = track.playState == AudioTrack.PLAYSTATE_PAUSED
                if (now >= absoluteDeadline) {
                    Log.w(TAG, "drain absolute timeout: head=$head frames=$framesWritten paused=$paused")
                    return
                }
                if (paused) {
                    // pause 期间不消耗活跃超时；resume 后再给一段活跃窗口
                    activeDeadline = now + DRAIN_TIMEOUT_MS
                } else if (now >= activeDeadline) {
                    Log.w(TAG, "drain timeout: head=$head frames=$framesWritten")
                    return
                }
                Thread.sleep(DRAIN_POLL_MS)
            }
        } catch (e: IllegalStateException) {
            // 期间被 cancel/release 顶掉时 track 可能已释放
            Log.w(TAG, "drain poll failed: ${e.message}")
        } catch (_: InterruptedException) {
        }
    }

    /**
     * 播放循环退出：取走 END 登记的回调并触发（排空之后，即真正的「播完」）。
     * 被顶掉的旧会话不动当前会话的交接状态，其回调由 [abandonDrained] 清掉。
     */
    private fun markLoopExited(gen: Int) {
        if (sessionGen != gen) return
        val drained = synchronized(finishLock) {
            loopExited = true
            drainedCallback.also { drainedCallback = null }
        }
        drained?.invoke()
    }

    /** 会话作废：丢弃 END 登记的回调（迟到的「播完」不再上报）。 */
    private fun abandonDrained() {
        synchronized(finishLock) { drainedCallback = null }
    }

    fun pause() {
        try {
            audioTrack?.pause()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "pause failed: ${e.message}")
        }
    }

    fun resume() {
        try {
            audioTrack?.play()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "resume failed: ${e.message}")
        }
    }

    fun setAudioData(data: ByteArray) {
        receivedCounter.addAndGet(data.size.toLong())
        audioQueue.add(data)
    }

    /** 尚未写入 AudioTrack 的 PCM 字节数（诊断：END 时还压着多少没播）。 */
    fun pendingBytes(): Int = audioQueue.sumOf { it.size }

    val receivedBytes: Long get() = receivedCounter.get()

    /**
     * END：排空队列后退出播放循环（对齐 OHOS setFinishSend / iOS drain）。
     * [onDrained] 在排空、停掉 track **之后**回调（播放线程）——即真正的
     * 「播完」；播放循环已退出（play/write 失败）则当场回调。
     */
    fun setFinish(onDrained: (() -> Unit)? = null) {
        val fireNow = synchronized(finishLock) {
            finishSending = true
            if (loopExited) {
                // 没有播放循环会来取：不留引用，当场回调
                drainedCallback = null
                true
            } else {
                drainedCallback = onDrained
                false
            }
        }
        if (fireNow) onDrained?.invoke()
    }

    /**
     * start 前清场：同步摘掉旧会话引用，后台 dispose 旧 track。
     * 调用后 [create] 一定新建 AudioTrack。
     */
    fun prepareForStart() {
        detachAndDisposeAsync(reason = "prepareForStart")
    }

    /**
     * CANCEL/ERROR：立即摘引用并返回；join/release 在后台。
     * 不阻塞 NUI 回调线程 / 主线程。
     */
    fun release() {
        detachAndDisposeAsync(reason = "release")
    }

    /**
     * 插件整体 teardown：同步释放。
     * 必须先 disposeTrack 再 join——pause 后 write() 可能堵在满缓冲上，
     * 先 release track 才能让 write 立刻失败返回，否则主线程 join 白等数秒。
     */
    fun waitAndRelease() {
        isPlaying = false
        finishSending = true
        val gen = generation.incrementAndGet()
        sessionGen = gen
        val thread = playThread
        val track = audioTrack
        playThread = null
        audioTrack = null
        audioQueue.clear()
        abandonDrained()
        disposeTrack(track)
        try {
            thread?.join(3000)
        } catch (_: InterruptedException) {
        }
        Log.i(TAG, "AudioTrack waitAndRelease done")
    }

    private fun detachAndDisposeAsync(reason: String) {
        isPlaying = false
        finishSending = true
        val gen = generation.incrementAndGet()
        sessionGen = gen
        val thread = playThread
        val track = audioTrack
        playThread = null
        audioTrack = null
        audioQueue.clear()
        abandonDrained()
        if (thread == null && track == null) {
            Log.d(TAG, "$reason: nothing to dispose")
            return
        }
        releaseExecutor.execute {
            // 同 waitAndRelease：先 dispose 解开可能堵在 write 上的播放线程。
            disposeTrack(track)
            try {
                thread?.join(1000)
            } catch (e: InterruptedException) {
                Log.w(TAG, "join interrupted: ${e.message}")
            }
            Log.i(TAG, "AudioTrack disposed async ($reason)")
        }
    }

    private fun disposeTrack(track: AudioTrack?) {
        if (track == null) return
        try {
            track.stop()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "stop failed: ${e.message}")
        }
        try {
            track.release()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "release failed: ${e.message}")
        }
    }
}
