## 0.0.9

- Add iOS Swift Package Manager support alongside CocoaPods. Sources and the
  vendored `nuisdk.xcframework` now live under `ios/aliyun_voice/`, matching
  Flutter's plugin SPM layout.

## 0.0.8

- Migrate Android plugin to Flutter built-in Kotlin (remove Kotlin Gradle Plugin).
- Raise minimum Flutter version to 3.44.0.

## 0.0.7

- Strip unused offline SDK assets (embedded TTS model, `aijia` voice, `kws.bin`,
  `vad.bin`) from Android and iOS bundles. Cloud ASR/TTS only; local VAD/KWS
  flags in `cei.json` disabled. Saves ~20 MB across platforms.

## 0.0.6

- Android TTS: fix UI freeze on cancel/error — `AudioPlayer.release()` no longer
  `join`s the play thread on the NUI callback (often main) thread; teardown runs
  on a background executor after synchronously detaching the old `AudioTrack`.
- Android TTS: on `TTS_EVENT_END`, mark finish-send so the play loop drains and
  exits (aligned with iOS `drain` / OHOS `setFinishSend`). Previously the play
  thread could spin forever and block the next `start`.
- Android TTS: `startTts` always clears the previous session before creating a
  new `AudioTrack` (aligned with iOS/OHOS), so cancel→start is race-safe.
- Android TTS: `waitAndRelease()` / async dispose call `AudioTrack.release`
  **before** `join`, so a play thread blocked in `write()` (e.g. after `pause`)
  unblocks immediately instead of stalling the caller for up to the join timeout.
- **Breaking (event semantics), all platforms**: `ttsEnd` now means *playback
  finished*, not *synthesis finished*. The SDK's `TTS_EVENT_END` fires while the
  player still holds undrained PCM; emitting `ttsEnd` right then made callers
  `start` the next utterance and cut off the tail of the current one. Android
  waits for the `AudioTrack` playback head before stopping, iOS reports after
  the render callback drains the ring buffer, OHOS pads two silent buffers
  before stopping the renderer.
- All platforms: a session generation counter guards the deferred `ttsEnd` —
  a `start` / `cancel` / `release` (or an SDK CANCEL/ERROR) that happens while
  draining invalidates it, so a late "finished" is never delivered for the
  next utterance.
- Android TTS: the END callback handed off to the play thread can no longer be
  lost when the play loop already exited (write/play failure), and a superseded
  play thread no longer clobbers the new session's state.
- **iOS TTS: events never reached Dart** when the TTS event stream was the only
  one listened to. The plugin object served as the stream handler of *both* the
  ASR and the TTS event channels and guessed the channel by "which sink is still
  unset", so the TTS sink was stored in the ASR slot and every TTS event
  (including `ttsEnd`) was silently dropped. Each event channel now has its own
  stream handler that hands the sink to the matching handler.
- iOS: TTS events are dispatched to the main thread before being sent (the
  `FlutterEventSink` must not be called from the SDK callback thread).
- Android TTS: when the SDK rejects `startTts`, the play thread is released
  immediately instead of polling an empty queue until the next start.
- Pause during drain: `ttsEnd` waits for resume, with a ~30s absolute timeout
  on all platforms so a never-resumed pause cannot hang continuous playback
  forever. iOS finishes immediately if the ring buffer is already empty when
  paused while draining.
- OHOS: `TTS_EVENT_END` no longer fires `ttsEnd` early when the renderer is
  paused or the PCM queue is non-empty; pause uses `AudioRenderer.pause` (not
  `stop`), and resume preserves `finishSend` so drain can complete.
- iOS: failed `nui_tts_play` / player create releases the new player; session
  generation bumps are synchronized; deferred `ttsEnd` always hops to the main
  thread.

## 0.0.5

- Previous published release on pub.dev.

## 0.0.1

- Initial release.
- Speech recognition (ASR) via Aliyun NUI SDK `MODE_DIALOG`.
- Text-to-speech (TTS) via Aliyun NUI SDK `MODE_TTS`.
- Platform support: Android, iOS, HarmonyOS (OHOS).
- Event streams for real-time ASR partial/final results and TTS playback state.
