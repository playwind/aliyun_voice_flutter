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
 * - 跨语句复用同一 [AudioTrack]：start 只信号清场，**方法通道绝不 join / stop 轨**；
 *   pause/flush/stop 与旧线程 join 都在播放线程或 releaseExecutor。
 * - END：只 [setFinish]，让播放线程排空后自行退出。
 * - CANCEL/ERROR：[stopAndClear] 信号清场，保留 track。
 * - teardown：[release] 摘引用，dispose 丢后台。
 */
class AudioPlayer {

    companion object {
        private const val TAG = "AudioPlayer"
        private const val SAMPLE_RATE = 16000
        private const val BYTES_PER_FRAME = 2
        private const val DRAIN_TIMEOUT_MS = 500L
        private const val DRAIN_PAUSED_TIMEOUT_MS = 30_000L
        private const val DRAIN_POLL_MS = 10L
        private const val REUSE_JOIN_MS = 1000L

        private val releaseExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "aliyun-tts-audio-release").apply { isDaemon = true }
        }
    }

    private val generation = AtomicInteger(0)

    @Volatile private var audioTrack: AudioTrack? = null
    @Volatile private var currentSampleRate: Int = 0
    @Volatile private var isPlaying = false
    @Volatile private var playThread: Thread? = null
    /** 已被顶掉、尚待新 play 线程 join 的旧播放线程。 */
    @Volatile private var outgoingPlayThread: Thread? = null
    @Volatile private var finishSending = false
    private val audioQueue = LinkedBlockingQueue<ByteArray>()

    @Volatile private var sessionGen = 0
    private val receivedCounter = AtomicLong(0)

    private val finishLock = Any()
    private var drainedCallback: (() -> Unit)? = null
    private var loopExited = true

    fun resetForNextUtterance(sampleRate: Int): Boolean {
        val track = audioTrack
        if (track != null && currentSampleRate == sampleRate) {
            signalStopKeepTrack()
            Log.i(TAG, "resetForNextUtterance: reuse track sampleRate=$sampleRate")
            return true
        }
        if (track != null) {
            detachAndDisposeAsync(reason = "resetSampleRateChange")
        } else {
            sessionGen = generation.incrementAndGet()
        }
        return create(sampleRate)
    }

    fun stopAndClear() {
        signalStopKeepTrack()
        // 后台解开可能堵在 write 上的旧线程，不阻塞方法通道
        val track = audioTrack
        releaseExecutor.execute { softResetTrack(track) }
        Log.i(TAG, "stopAndClear: track kept")
    }

    fun create(sampleRate: Int = SAMPLE_RATE): Boolean {
        if (audioTrack != null && currentSampleRate == sampleRate) return true
        if (audioTrack != null) {
            detachAndDisposeAsync(reason = "createRateMismatch")
        }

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

        currentSampleRate = sampleRate
        Log.i(TAG, "AudioTrack created sampleRate=$sampleRate")
        return true
    }

    fun play() {
        // 方法通道立即返回：join / softReset 放在新播放线程里
        val previous = playThread ?: outgoingPlayThread
        outgoingPlayThread = null
        playThread = null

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
                // 串行化：先等旧循环退出，再复位轨，再开写——绝不在主线程做这些
                if (previous != null && previous.isAlive) {
                    softResetTrack(audioTrack)
                    try {
                        previous.join(REUSE_JOIN_MS)
                    } catch (_: InterruptedException) {
                    }
                    if (previous.isAlive) {
                        Log.e(TAG, "play: previous playLoop stuck; recreating track off-main")
                        val rate = if (currentSampleRate > 0) currentSampleRate else SAMPLE_RATE
                        detachAndDisposeAsync(reason = "stuckPlayLoop")
                        if (!create(rate) || sessionGen != gen) return@Thread
                    }
                } else {
                    softResetTrack(audioTrack)
                }
                if (sessionGen != gen) return@Thread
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
        val headBase = unsignedHead(track)
        Log.i(TAG, "AudioTrack playing gen=$gen headBase=$headBase")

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

        if (sessionGen != gen) return

        awaitDrained(track, headBase, framesWritten, gen)
        if (sessionGen != gen) return
        isPlaying = false
        try {
            track?.stop()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "stop after play failed: ${e.message}")
        }
        Log.i(TAG, "AudioTrack stopped gen=$gen frames=$framesWritten")
    }

    private fun unsignedHead(track: AudioTrack?): Long {
        if (track == null) return 0L
        return try {
            track.playbackHeadPosition.toLong() and 0xffffffffL
        } catch (_: IllegalStateException) {
            0L
        }
    }

    private fun framesSince(headBase: Long, headNow: Long): Long {
        return (headNow - headBase) and 0xffffffffL
    }

    private fun awaitDrained(
        track: AudioTrack?,
        headBase: Long,
        framesWritten: Long,
        gen: Int
    ) {
        if (track == null || framesWritten <= 0) return
        val absoluteDeadline = SystemClock.uptimeMillis() + DRAIN_PAUSED_TIMEOUT_MS
        var activeDeadline = SystemClock.uptimeMillis() + DRAIN_TIMEOUT_MS
        try {
            while (sessionGen == gen) {
                val head = unsignedHead(track)
                val played = framesSince(headBase, head)
                if (played >= framesWritten) return
                val now = SystemClock.uptimeMillis()
                val paused = track.playState == AudioTrack.PLAYSTATE_PAUSED
                if (now >= absoluteDeadline) {
                    Log.w(
                        TAG,
                        "drain absolute timeout: played=$played frames=$framesWritten " +
                            "head=$head base=$headBase paused=$paused"
                    )
                    return
                }
                if (paused) {
                    activeDeadline = now + DRAIN_TIMEOUT_MS
                } else if (now >= activeDeadline) {
                    Log.w(
                        TAG,
                        "drain timeout: played=$played frames=$framesWritten " +
                            "head=$head base=$headBase"
                    )
                    return
                }
                Thread.sleep(DRAIN_POLL_MS)
            }
        } catch (e: IllegalStateException) {
            Log.w(TAG, "drain poll failed: ${e.message}")
        } catch (_: InterruptedException) {
        }
    }

    private fun markLoopExited(gen: Int) {
        if (sessionGen != gen) return
        val drained = synchronized(finishLock) {
            loopExited = true
            drainedCallback.also { drainedCallback = null }
        }
        drained?.invoke()
    }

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

    fun pendingBytes(): Int = audioQueue.sumOf { it.size }

    val receivedBytes: Long get() = receivedCounter.get()

    fun setFinish(onDrained: (() -> Unit)? = null) {
        val fireNow = synchronized(finishLock) {
            finishSending = true
            if (loopExited) {
                drainedCallback = null
                true
            } else {
                drainedCallback = onDrained
                false
            }
        }
        if (fireNow) onDrained?.invoke()
    }

    fun release() {
        detachAndDisposeAsync(reason = "release")
    }

    /**
     * 方法通道上只做信号：推进世代、清队列。不 join、不动 AudioTrack I/O。
     */
    private fun signalStopKeepTrack() {
        isPlaying = false
        finishSending = true
        sessionGen = generation.incrementAndGet()
        val thread = playThread
        playThread = null
        if (thread != null) {
            outgoingPlayThread = thread
        }
        audioQueue.clear()
        abandonDrained()
    }

    /** 在后台线程调用：解开 write，复位轨供下一句 play()。 */
    private fun softResetTrack(track: AudioTrack?) {
        if (track == null) return
        try {
            track.pause()
        } catch (_: IllegalStateException) {
        }
        try {
            track.flush()
        } catch (_: IllegalStateException) {
        }
        try {
            track.stop()
        } catch (_: IllegalStateException) {
        }
    }

    private fun detachAndDisposeAsync(reason: String) {
        isPlaying = false
        finishSending = true
        sessionGen = generation.incrementAndGet()
        val thread = playThread ?: outgoingPlayThread
        val track = audioTrack
        playThread = null
        outgoingPlayThread = null
        audioTrack = null
        currentSampleRate = 0
        audioQueue.clear()
        abandonDrained()
        if (thread == null && track == null) {
            Log.d(TAG, "$reason: nothing to dispose")
            return
        }
        releaseExecutor.execute {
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
