package app.trrn.trrn

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer

/**
 * Call audio when an Android phone is the carried phone (the client): plays
 * the other person's voice and sends this phone's microphone, as voice
 * communication audio (with hardware/software echo cancellation).
 * Same "trrn/voice" channel as VoiceEngine on iOS.
 */
class VoiceEngine(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "trrn/voice")
    private val main = Handler(Looper.getMainLooper())
    private val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var track: AudioTrack? = null
    private var record: AudioRecord? = null
    private var aec: AcousticEchoCanceler? = null
    private var ns: NoiseSuppressor? = null
    private var previousAudioMode: Int? = null
    @Volatile private var running = false
    @Volatile private var muted = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> start(call.argument<Boolean>("mic") ?: false)
                "stop" -> stop()
                "play" -> play(call.arguments as ByteArray)
                "setSpeaker" -> result.success(
                    TrrnApplication.setCommunicationSpeaker(context, call.argument<Boolean>("on") ?: false)
                )
                "setMuted" -> {
                    muted = call.argument<Boolean>("on") ?: false
                    result.success(true)
                }
                else -> return@setMethodCallHandler result.notImplemented()
            }
            if (call.method != "setSpeaker" && call.method != "setMuted") {
                result.success(null)
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun start(wantMic: Boolean) {
        if (running) return
        running = true
        if (previousAudioMode == null) {
            previousAudioMode = audio.mode
        }
        try {
            audio.mode = AudioManager.MODE_IN_COMMUNICATION
        } catch (_: Exception) {}

        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build()
            )
            .setBufferSizeInBytes(FRAME * 8)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
            .also { it.play() }

        if (!wantMic) return
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return

        val rec = AudioRecord(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
            FRAME * 8,
        )
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            rec.release()
            return
        }
        record = rec
        try {
            if (AcousticEchoCanceler.isAvailable()) {
                aec = AcousticEchoCanceler.create(rec.audioSessionId)?.apply { enabled = true }
            }
            if (NoiseSuppressor.isAvailable()) {
                ns = NoiseSuppressor.create(rec.audioSessionId)?.apply { enabled = true }
            }
        } catch (_: Exception) {}

        rec.startRecording()
        Thread({
            val frame = ByteArray(FRAME)
            while (running) {
                var read = 0
                while (read < FRAME && running) {
                    val n = rec.read(frame, read, FRAME - read)
                    if (n <= 0) break
                    read += n
                }
                if (read == FRAME && !muted) {
                    val copy = frame.copyOf()
                    main.post { channel.invokeMethod("mic", copy) }
                }
            }
        }, "trrn-voice-mic").start()
    }

    private fun stop() {
        running = false
        muted = false
        try { aec?.release() } catch (_: Exception) {}
        aec = null
        try { ns?.release() } catch (_: Exception) {}
        ns = null
        record?.let {
            try { it.stop() } catch (_: Exception) {}
            it.release()
        }
        record = null
        track?.let {
            try { it.stop() } catch (_: Exception) {}
            it.release()
        }
        track = null
        TrrnApplication.setCommunicationSpeaker(context, false)
        previousAudioMode?.let { mode ->
            try { audio.mode = mode } catch (_: Exception) {}
        }
        previousAudioMode = null
    }

    private fun play(pcm: ByteArray) {
        try {
            track?.write(ByteBuffer.wrap(pcm), pcm.size, AudioTrack.WRITE_NON_BLOCKING)
        } catch (_: IllegalStateException) {
            // Track already stopped during teardown.
        }
    }

    companion object {
        private const val RATE = 16000
        private const val FRAME = 640
    }
}
