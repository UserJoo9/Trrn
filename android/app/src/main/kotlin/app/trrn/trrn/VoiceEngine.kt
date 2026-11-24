package app.trrn.trrn

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer

/**
 * Call audio when an Android phone is the carried phone (the client): plays
 * the other person's voice and sends this phone's microphone, as voice
 * communication audio (echo cancellation on most phones).
 * Same "trrn/voice" channel as VoiceEngine on iOS.
 */
class VoiceEngine(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "trrn/voice")
    private val main = Handler(Looper.getMainLooper())
    private var track: AudioTrack? = null
    private var record: AudioRecord? = null
    @Volatile private var running = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> start()
                "stop" -> stop()
                "play" -> play(call.arguments as ByteArray)
                else -> return@setMethodCallHandler result.notImplemented()
            }
            result.success(null)
        }
    }

    @SuppressLint("MissingPermission")
    private fun start() {
        if (running) return
        running = true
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
            .build()
            .also { it.play() }
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return
        val rec = AudioRecord(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
            FRAME * 8,
        )
        record = rec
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
                if (read == FRAME) {
                    val copy = frame.copyOf()
                    main.post { channel.invokeMethod("mic", copy) }
                }
            }
        }, "trrn-voice-mic").start()
    }

    private fun stop() {
        running = false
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
    }

    private fun play(pcm: ByteArray) {
        track?.write(ByteBuffer.wrap(pcm), pcm.size, AudioTrack.WRITE_NON_BLOCKING)
    }

    companion object {
        private const val RATE = 16000
        private const val FRAME = 640
    }
}
