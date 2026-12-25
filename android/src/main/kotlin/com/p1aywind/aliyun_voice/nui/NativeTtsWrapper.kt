package com.p1aywind.aliyun_voice.nui

import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.alibaba.idst.nui.CommonUtils
import com.alibaba.idst.nui.Constants
import com.alibaba.idst.nui.INativeTtsCallback
import com.alibaba.idst.nui.NativeNui
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicInteger

/**
 * 阿里云 NUI TTS 封装。
 *
 * 播放器生命周期对齐 iOS [NuiTtsHandler] / OHOS [NuiTtsHandler]：
 * - start 复用 AudioTrack（[AudioPlayer.resetForNextUtterance]），仅采样率变化才重建；
 * - END 只标记排空，不在回调里 join；
 * - CANCEL/ERROR 停播清缓冲，保留 track；teardown 异步 dispose，避免卡主线程。
 *
 * 事件语义：SDK 的 END 只表示合成结束，此时播放器里通常还压着未播的 PCM。
 * 上报给 Flutter 的 `ttsEnd` 统一等播放器排空（真正播完）之后才发，
 * 调用方收到 `ttsEnd` 再 start 下一句才不会截断本句。
 */
class NativeTtsWrapper(
    private val context: Context,
    private val onEvent: (String, Bundle?) -> Unit
) : INativeTtsCallback {

    companion object {
        private const val TAG = "NativeTtsWrapper"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val nui = NativeNui(Constants.ModeType.MODE_TTS)
    private var audioPlayer = AudioPlayer()
    private var initialized = false

    /**
     * 会话世代：每次 start / cancel / release 以及 SDK 的 CANCEL / ERROR 递增。
     * END 之后迟到的「播完」只有世代仍一致才上报，避免把下一句误判成已播完。
     */
    private val sessionGen = AtomicInteger(0)

    fun initialize(appKey: String, token: String, deviceId: String): Int {
        val workPath = CommonUtils.getModelPath(context)
        if (!CommonUtils.copyAssetsData(context)) {
            Log.e(TAG, "copyAssetsData failed")
            return -1
        }

        val ticket = buildTicket(appKey, token, deviceId, workPath)
        val ret = nui.tts_initialize(this, ticket, Constants.LogLevel.LOG_LEVEL_VERBOSE, true)

        if (ret == 0) {
            initialized = true
            Log.i(TAG, "TTS SDK initialized successfully")
        } else {
            Log.e(TAG, "TTS SDK initialize failed: $ret")
        }
        return ret
    }

    fun setParam(param: String, value: String): Int {
        return nui.setparamTts(param, value)
    }

    fun startTts(text: String, voice: String, sampleRate: Int, speed: Float, volume: Float): Int {
        sessionGen.incrementAndGet()
        // 复用 AudioTrack：方法通道只发信号，不 join / 不停轨。
        // 不要在此 cancelTts——CANCEL 回调会再 bump sessionGen，把本句会话作废。
        if (!audioPlayer.resetForNextUtterance(sampleRate)) {
            return -1
        }

        audioPlayer.play()

        nui.setparamTts("font_name", voice)
        nui.setparamTts("sample_rate", sampleRate.toString())
        nui.setparamTts("speed_level", speed.toString())
        nui.setparamTts("volume", volume.toString())

        val charNum = nui.getUtf8CharsNum(text)
        nui.setparamTts("tts_version", if (charNum > 300) "1" else "0")

        val ret = nui.startTts("1", "", text)
        if (ret != 0) {
            // SDK 没接下这次合成：停播清缓冲，保留 track 供下一句复用
            audioPlayer.stopAndClear()
        }
        return ret
    }

    fun cancelTts(): Int {
        sessionGen.incrementAndGet()
        // 对齐 iOS：方法通道 cancel 立刻停播清缓冲，保留 track。
        audioPlayer.stopAndClear()
        return nui.cancelTts("")
    }

    fun pauseTts(): Int {
        audioPlayer.pause()
        return nui.pauseTts()
    }

    fun resumeTts(): Int {
        audioPlayer.resume()
        return nui.resumeTts()
    }

    fun release(): Int {
        sessionGen.incrementAndGet()
        // 同步摘引用，join/dispose 在后台，避免方法通道主线程 join 卡死。
        audioPlayer.release()
        val ret = nui.tts_release()
        if (ret == 0) {
            initialized = false
        }
        return ret
    }

    // INativeTtsCallback

    override fun onTtsEventCallback(
        event: INativeTtsCallback.TtsEvent?,
        taskId: String?,
        retCode: Int
    ) {
        Log.i(TAG, "onTtsEventCallback: event=$event taskId=$taskId retCode=$retCode")
        when (event) {
            INativeTtsCallback.TtsEvent.TTS_EVENT_START -> {
                sendEvent("ttsStart", Bundle().apply { putString("taskId", taskId ?: "") })
            }
            INativeTtsCallback.TtsEvent.TTS_EVENT_END -> {
                // 合成结束 ≠ 播放结束：等播放器排空、停掉 track 后再上报 ttsEnd。
                // 下一句 start 会清场，过早上报就会把本句还没播的尾巴截掉。
                val gen = sessionGen.get()
                Log.i(
                    TAG,
                    "TTS_EVENT_END pending=${audioPlayer.pendingBytes()}B " +
                        "received=${audioPlayer.receivedBytes}B"
                )
                audioPlayer.setFinish { emitTtsEnd(gen, taskId) }
            }
            INativeTtsCallback.TtsEvent.TTS_EVENT_CANCEL -> {
                sessionGen.incrementAndGet()
                // 停播清缓冲，保留 track（对齐 iOS）。
                audioPlayer.stopAndClear()
                sendEvent("ttsCancel", null)
            }
            INativeTtsCallback.TtsEvent.TTS_EVENT_PAUSE -> {
                sendEvent("ttsPause", null)
            }
            INativeTtsCallback.TtsEvent.TTS_EVENT_RESUME -> {
                sendEvent("ttsResume", null)
            }
            INativeTtsCallback.TtsEvent.TTS_EVENT_ERROR -> {
                sessionGen.incrementAndGet()
                val errorMsg = nui.getparamTts("error_msg")
                audioPlayer.stopAndClear()
                sendEvent("ttsError", Bundle().apply {
                    putInt("code", retCode)
                    putString("message", errorMsg ?: "TTS error")
                    putString("taskId", taskId ?: "")
                })
            }
            else -> {}
        }
    }

    override fun onTtsDataCallback(info: String?, infoLen: Int, data: ByteArray?) {
        if (!info.isNullOrEmpty()) {
            Log.d(TAG, "tts info: $info")
        }
        if (data != null && data.isNotEmpty()) {
            audioPlayer.setAudioData(data)
        }
    }

    override fun onTtsVolCallback(p0: Int) {
        // volume callback not used
    }

    private fun sendEvent(type: String, data: Bundle?) {
        mainHandler.post {
            onEvent(type, data)
        }
    }

    /**
     * 播放器排空后上报 ttsEnd（来自播放线程）。主线程上再校验会话世代：
     * 期间发生过 start / cancel / error 的话，这次「播完」已作废，丢弃。
     */
    private fun emitTtsEnd(gen: Int, taskId: String?) {
        mainHandler.post {
            if (sessionGen.get() != gen) return@post
            sendEvent("ttsEnd", Bundle().apply { putString("taskId", taskId ?: "") })
        }
    }

    private fun buildTicket(
        appKey: String,
        token: String,
        deviceId: String,
        workPath: String
    ): String {
        return JSONObject().apply {
            put("app_key", appKey)
            put("token", token)
            put("device_id", deviceId)
            put("url", "wss://nls-gateway.cn-shanghai.aliyuncs.com:443/ws/v1")
            put("workspace", workPath)
            put("mode_type", Constants.TtsModeTypeCloud)
        }.toString()
    }
}
