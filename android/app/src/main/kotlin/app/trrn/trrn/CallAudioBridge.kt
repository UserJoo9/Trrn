package app.trrn.trrn

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.DataInputStream
import java.io.File
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.ByteBuffer
import java.util.UUID
import rikka.shizuku.Shizuku

/**
 * Host side of call audio. Starts the privileged helper (CallAudioCapture)
 * through Shizuku or root, receives the call downlink from it over a
 * localhost socket and hands each 20 ms frame to Dart; plays the other
 * phone's microphone ("economy" uplink) through the call's audio output.
 *
 * Channels:
 *  - "trrn/audio" methods: status, requestShizuku, start {method, speaker}, stop, play (bytes)
 *  - "trrn/audio_frames" events: ByteArray frames of the downlink
 */
class CallAudioBridge(private val context: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private var frames: EventChannel.EventSink? = null

    private var server: ServerSocket? = null
    private var helperOut: OutputStream? = null
    private var rootProcess: java.lang.Process? = null
    private var shizukuConnection: ServiceConnection? = null
    private var shizukuArgs: Shizuku.UserServiceArgs? = null
    private var track: AudioTrack? = null
    @Volatile private var streaming = false

    init {
        EventChannel(messenger, "trrn/audio_frames").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) { frames = sink }
            override fun onCancel(arguments: Any?) { frames = null }
        })
        MethodChannel(messenger, "trrn/audio").setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(status())
                "requestShizuku" -> {
                    requestShizuku()
                    result.success(null)
                }
                "start" -> result.success(
                    start(call.argument<String>("method") ?: "", call.argument<Boolean>("speaker") ?: true)
                )
                "stop" -> {
                    stop()
                    result.success(null)
                }
                "play" -> {
                    play(call.arguments as ByteArray)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        Shizuku.addRequestPermissionResultListener { _, _ -> }
    }

    // MARK: status

    private fun shizukuState(): String = try {
        when {
            !Shizuku.pingBinder() -> if (shizukuInstalled()) "not_running" else "not_installed"
            Shizuku.isPreV11() -> "too_old"
            Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED -> "no_permission"
            else -> "ready"
        }
    } catch (e: Exception) {
        "not_running"
    }

    private fun shizukuInstalled(): Boolean = try {
        context.packageManager.getPackageInfo("moe.shizuku.privileged.api", 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    /** Whether an su binary exists; root access itself is only asked for when audio starts. */
    private fun rootAvailable(): Boolean =
        listOf("/system/bin/su", "/system/xbin/su", "/sbin/su", "/su/bin/su", "/debug_ramdisk/su")
            .any { File(it).exists() }

    private fun status(): Map<String, Any> = mapOf(
        "shizuku" to shizukuState(),
        "root" to rootAvailable(),
        "streaming" to streaming,
    )

    private fun requestShizuku() {
        try {
            if (Shizuku.pingBinder() && Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                Shizuku.requestPermission(1)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Shizuku permission request failed: $e")
        }
    }

    // MARK: start / stop

    /** Starts capturing the call downlink with [method] ("shizuku" or "root"). */
    private fun start(method: String, speaker: Boolean): Boolean {
        stop()
        val token = UUID.randomUUID().toString()
        val socket = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        server = socket
        val port = socket.localPort
        val launched = when (method) {
            "shizuku" -> startShizuku(port, token)
            "root" -> startRoot(port, token)
            else -> false
        }
        if (!launched) {
            stop()
            return false
        }
        streaming = true
        Thread({ accept(socket, token, speaker) }, "trrn-audio-accept").start()
        return true
    }

    private fun startShizuku(port: Int, token: String): Boolean {
        if (shizukuState() != "ready") return false
        val args = Shizuku.UserServiceArgs(ComponentName(context, CallAudioHelperService::class.java))
            .daemon(false)
            .processNameSuffix("audio")
            .debuggable(false)
            .version(1)
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                if (binder == null || !binder.pingBinder()) return
                try {
                    ICallAudioHelper.Stub.asInterface(binder).start(port, token)
                } catch (e: Exception) {
                    Log.w(TAG, "helper start failed: $e")
                }
            }

            override fun onServiceDisconnected(name: ComponentName?) {}
        }
        shizukuArgs = args
        shizukuConnection = connection
        Shizuku.bindUserService(args, connection)
        return true
    }

    private fun startRoot(port: Int, token: String): Boolean = try {
        val apk = context.applicationInfo.sourceDir
        rootProcess = Runtime.getRuntime().exec(
            arrayOf("su", "-c", "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioMain $port $token")
        )
        true
    } catch (e: Exception) {
        Log.w(TAG, "root start failed: $e")
        false
    }

    private fun accept(socket: ServerSocket, token: String, speaker: Boolean) {
        try {
            socket.soTimeout = 15000
            val client = socket.accept()
            client.tcpNoDelay = true
            val input = DataInputStream(client.getInputStream())
            val hello = StringBuilder()
            while (true) {
                val c = input.read()
                if (c == -1 || c == '\n'.code) break
                hello.append(c.toChar())
            }
            if (hello.toString() != token) {
                client.close()
                return
            }
            helperOut = client.getOutputStream()
            if (speaker) command('S')
            Log.i(TAG, "helper connected, streaming downlink")
            val frame = ByteArray(CallAudioCapture.FRAME_BYTES)
            while (streaming) {
                input.readFully(frame)
                val copy = frame.copyOf()
                main.post { frames?.success(copy) }
            }
        } catch (e: Exception) {
            Log.i(TAG, "downlink stream ended: $e")
        } finally {
            main.post { if (streaming) stop() }
        }
    }

    private fun command(c: Char) {
        try {
            helperOut?.write(c.code)
            helperOut?.flush()
        } catch (_: Exception) {
        }
    }

    fun stop() {
        if (helperOut != null) {
            command('s')
            command('Q')
        }
        streaming = false
        helperOut = null
        try { server?.close() } catch (_: Exception) {}
        server = null
        shizukuConnection?.let { connection ->
            try {
                shizukuArgs?.let { Shizuku.unbindUserService(it, connection, true) }
            } catch (_: Exception) {
            }
        }
        shizukuConnection = null
        shizukuArgs = null
        rootProcess?.destroy()
        rootProcess = null
        track?.let {
            try { it.stop() } catch (_: Exception) {}
            it.release()
        }
        track = null
    }

    // MARK: uplink (economy)

    /** Plays the other phone's microphone as call audio; with the speaker on, the call's microphone hears it. */
    private fun play(pcm: ByteArray) {
        if (!streaming) return
        val t = track ?: AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(CallAudioCapture.SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build()
            )
            .setBufferSizeInBytes(CallAudioCapture.FRAME_BYTES * 8)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
            .also {
                it.play()
                track = it
            }
        t.write(ByteBuffer.wrap(pcm), pcm.size, AudioTrack.WRITE_NON_BLOCKING)
    }

    companion object {
        private const val TAG = "TrrnAudio"
    }
}
