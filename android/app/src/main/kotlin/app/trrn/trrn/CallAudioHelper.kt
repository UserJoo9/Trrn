package app.trrn.trrn

import android.annotation.SuppressLint
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.Looper
import android.os.Process
import android.util.Log
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.ArrayBlockingQueue
import kotlin.system.exitProcess

/**
 * The part of call audio that needs more than a normal app may do. It runs
 * in a separate process as the shell user (through Shizuku) or as root, never
 * in the app process:
 * it records the call downlink (the other person's voice) with
 * MediaRecorder.AudioSource.VOICE_DOWNLINK, which shell and root may use.
 *
 * It talks to the app over a localhost socket:
 *  app <- helper: 16 kHz mono PCM16 frames, 640 bytes each (20 ms);
 *  app -> helper: 'M' keep this phone quiet and its screen off for the call,
 *                 'm' back to normal, 'Q' quit (also back to normal).
 *
 * Quiet: see [setQuiet].
 */
object CallAudioCapture {
    const val SAMPLE_RATE = 16000
    const val FRAME_BYTES = 640

    private const val TAG = "TrrnAudio"

    @Volatile private var running = false
    private var thread: Thread? = null
    private var uplinkThread: Thread? = null
    private val uplinkQueue = ArrayBlockingQueue<ByteArray>(6)

    /** A context that names the package the process really runs as (shell or root). */
    private class PrivilegedContext(base: Context) : ContextWrapper(base) {
        private val pkg = if (Process.myUid() == 0) "root" else "com.android.shell"
        override fun getPackageName(): String = pkg
        override fun getOpPackageName(): String = pkg
        override fun getApplicationContext(): Context = this

        @SuppressLint("NewApi")
        override fun getAttributionSource(): AttributionSource =
            AttributionSource.Builder(Process.myUid()).setPackageName(pkg).build()
    }

    @SuppressLint("PrivateApi", "DiscouragedPrivateApi")
    private fun systemContext(): Context {
        if (Looper.getMainLooper() == null) {
            @Suppress("DEPRECATION")
            Looper.prepareMainLooper()
        }
        val activityThread = Class.forName("android.app.ActivityThread")
        val current = activityThread.getMethod("currentActivityThread").invoke(null)
            ?: activityThread.getMethod("systemMain").invoke(null)
        return activityThread.getMethod("getSystemContext").invoke(current) as Context
    }

    fun start(port: Int, token: String) {
        stop()
        running = true
        uplinkQueue.clear()
        thread = Thread({ run(port, token) }, "trrn-call-audio").apply { start() }
    }

    fun stop() {
        running = false
        thread?.interrupt()
        thread = null
        uplinkThread?.interrupt()
        uplinkThread = null
        uplinkQueue.clear()
    }

    @SuppressLint("MissingPermission")
    private fun openDownlink(context: Context): AudioRecord {
        val format = AudioFormat.Builder()
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .build()
        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_DOWNLINK,
            MediaRecorder.AudioSource.VOICE_CALL,
        )
        var lastError: Exception? = null
        for (source in sources) {
            try {
                val builder = AudioRecord.Builder()
                    .setAudioSource(source)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(FRAME_BYTES * 10)
                if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
                val record = builder.build()
                if (record.state == AudioRecord.STATE_INITIALIZED) {
                    record.startRecording()
                    if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                        Log.i(TAG, "downlink source=$source ready")
                        return record
                    }
                }
                record.release()
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "downlink source=$source failed: $e")
            }
        }
        throw lastError ?: IllegalStateException("No call downlink audio source available")
    }

    private fun openTelephonyUplink(context: Context): AudioTrack? {
        if (Process.myUid() != 0) return null
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        var telephonyOut: AudioDeviceInfo? = null
        for (attempt in 0 until 4) {
            telephonyOut = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
            if (telephonyOut != null) break
            if (attempt < 3) Thread.sleep(150)
        }
        if (telephonyOut == null) {
            val types = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { "${it.type}:${it.productName}" }
            Log.w(TAG, "no TYPE_TELEPHONY output device found; outputs=$types")
            return null
        }
        return try {
            val builder = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .build()
                )
                .setBufferSizeInBytes(FRAME_BYTES * 6)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            val track = builder.build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                Log.w(TAG, "uplink AudioTrack init failed")
                track.release()
                return null
            }
            val preferredOk = track.setPreferredDevice(telephonyOut)
            track.play()
            Log.i(TAG, "uplink AudioTrack opened: preferredOk=$preferredOk routed=${track.routedDevice?.type}")
            if (!preferredOk) {
                track.stop()
                track.release()
                null
            } else {
                track
            }
        } catch (e: Exception) {
            Log.w(TAG, "uplink AudioTrack failed: $e")
            null
        }
    }

    @SuppressLint("MissingPermission")
    private fun run(port: Int, token: String) {
        var record: AudioRecord? = null
        var uplink: AudioTrack? = null
        var socket: Socket? = null
        try {
            val context = PrivilegedContext(systemContext())
            uplink = openTelephonyUplink(context)
            if (uplink != null) {
                val track = uplink
                uplinkThread = Thread({
                    try {
                        while (running) {
                            val pcm = uplinkQueue.take()
                            track.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING)
                        }
                    } catch (_: InterruptedException) {
                    } catch (e: Exception) {
                        Log.w(TAG, "uplink writer stopped: $e")
                    }
                }, "trrn-call-uplink").apply { start() }
            }

            socket = Socket(InetAddress.getLoopbackAddress(), port)
            socket.tcpNoDelay = true
            val out: OutputStream = socket.getOutputStream()
            val uplinkFlag = if (uplink != null) 1 else 0
            out.write("$token|uplink=$uplinkFlag\n".toByteArray())
            out.flush()
            listenForCommands(DataInputStream(socket.getInputStream()))

            record = openDownlink(context)
            Log.i(TAG, "capturing call downlink, state=${record.recordingState}, uplink=$uplinkFlag")
            val frame = ByteArray(FRAME_BYTES)
            var sent = 0
            while (running) {
                var read = 0
                while (read < FRAME_BYTES && running) {
                    val n = record.read(frame, read, FRAME_BYTES - read)
                    if (n <= 0) break
                    read += n
                }
                if (read == FRAME_BYTES) {
                    out.write(frame)
                    if (++sent % 250 == 0) Log.i(TAG, "sent $sent frames, peak ${peak(frame)}")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "call audio stopped: $e")
        } finally {
            running = false
            setQuiet(false)
            uplinkThread?.interrupt()
            uplinkThread = null
            try { uplink?.stop() } catch (_: Exception) {}
            uplink?.release()
            try { record?.stop() } catch (_: Exception) {}
            record?.release()
            try { socket?.close() } catch (_: Exception) {}
        }
    }

    private fun peak(frame: ByteArray): Int {
        var max = 0
        for (i in 0 until frame.size / 2) {
            val v = (frame[2 * i].toInt() and 0xff) or (frame[2 * i + 1].toInt() shl 8)
            max = maxOf(max, kotlin.math.abs(v.toShort().toInt()))
        }
        return max
    }

    private fun listenForCommands(input: DataInputStream) {
        Thread({
            try {
                while (running) {
                    when (input.read()) {
                        -1, 'Q'.code -> {
                            running = false
                            return@Thread
                        }
                        'M'.code -> setQuiet(true)
                        'm'.code -> setQuiet(false)
                        'U'.code -> {
                            val lo = input.read()
                            val hi = input.read()
                            if (lo < 0 || hi < 0) {
                                running = false
                                return@Thread
                            }
                            val len = lo or (hi shl 8)
                            if (len <= 0 || len > 4096) {
                                running = false
                                return@Thread
                            }
                            val pcm = ByteArray(len)
                            input.readFully(pcm)
                            while (!uplinkQueue.offer(pcm)) {
                                uplinkQueue.poll()
                            }
                        }
                    }
                }
            } catch (_: Exception) {
                running = false
            }
        }, "trrn-call-audio-commands").start()
    }

    // MARK: quiet phone

    @Volatile private var quiet = false
    private var quietThread: Thread? = null
    private var savedIndex = -1
    private var rangeMin = 1
    private var rangeMax = 8

    private fun shell(command: String): String = try {
        val p = Runtime.getRuntime().exec(arrayOf("sh", "-c", command))
        val out = p.inputStream.bufferedReader().readText()
        p.waitFor()
        out
    } catch (e: Exception) {
        ""
    }

    /**
     * Quiet: Samsung's call audio ignores the audio-policy volume (index 0
     * there still played at full level: the HAL kept "voice volume index 8"),
     * and only follows the voice-call volume set through Android's audio
     * service, whose lowest step is 1. So the call volume is held at that
     * lowest step for the call (re-applied if something raises it), and the
     * user's own volume is put back afterwards. VOICE_DOWNLINK is captured
     * before that volume, so the other phone still gets full level.
     */
    @Synchronized
    private fun setQuiet(on: Boolean) {
        if (on == quiet) return
        quiet = on
        if (on) {
            val info = shell("cmd media_session volume --stream 0 --get")
            Regex("volume is (\\d+) in range \\[(\\d+)\\.\\.(\\d+)\\]").find(info)?.groupValues?.let {
                savedIndex = it[1].toInt()
                rangeMin = it[2].toInt()
                rangeMax = it[3].toInt()
            }
            Log.i(TAG, "quiet on (voice-call index $savedIndex in $rangeMin..$rangeMax)")
            quietThread = Thread({
                while (quiet) {
                    val now = Regex("volume is (\\d+)").find(shell("cmd media_session volume --stream 0 --get"))
                        ?.groupValues?.get(1)?.toIntOrNull()
                    if (now != rangeMin) shell("cmd media_session volume --stream 0 --set $rangeMin")
                    try { Thread.sleep(1000) } catch (_: InterruptedException) { break }
                }
            }, "trrn-quiet").apply { start() }
        } else {
            quietThread?.interrupt()
            quietThread = null
            if (savedIndex > 0) shell("cmd media_session volume --stream 0 --set $savedIndex")
            Log.i(TAG, "quiet off (voice-call index $savedIndex)")
        }
    }

    /** Entry point when started as root: `su -c "CLASSPATH=<apk> app_process /system/bin app.trrn.trrn.CallAudioMain <port> <token>"`. */
    @JvmStatic
    fun main(args: Array<String>) {
        if (args.size < 2) exitProcess(2)
        start(args[0].toInt(), args[1])
        thread?.join()
        exitProcess(0)
    }

    /** Probes root permissions, call companion setup, and Telephony TX availability. */
    @JvmStatic
    fun probe(pkg: String) {
        val uid = Process.myUid()
        if (uid == 0 && pkg.isNotEmpty()) {
            shell(
                "appops set $pkg MANAGE_ONGOING_CALLS allow && " +
                    "cmd telecom add-or-remove-call-companion-app $pkg 1 && " +
                    "appops set $pkg SYSTEM_ALERT_WINDOW allow"
            )
        }
        val context = PrivilegedContext(systemContext())
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        val outs = audio?.getDevices(AudioManager.GET_DEVICES_OUTPUTS)?.toList().orEmpty()
        val hasTx = outs.any { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
        val outList = outs.joinToString(",") { "${it.type}:${it.productName}" }
        val pcm = shell("grep -iE 'incall|voice|call|modem|mm' /proc/asound/pcm 2>/dev/null | head -n 6 | tr '\\n' ';'")
        println("uid=$uid")
        println("telephony_tx=${if (hasTx) 1 else 0}")
        println("outputs=$outList")
        if (pcm.isNotBlank()) println("pcm=$pcm")
    }
}

/** Root entry point (a class with a static main for app_process). */
object CallAudioMain {
    @JvmStatic
    fun main(args: Array<String>) = CallAudioCapture.main(args)
}

/** Root diagnostic probe entry point. */
object CallAudioProbe {
    @JvmStatic
    fun main(args: Array<String>) {
        CallAudioCapture.probe(args.firstOrNull() ?: "")
        exitProcess(0)
    }
}

/** Shizuku user service: Shizuku starts it in a process running as the shell user. */
class CallAudioHelperService() : ICallAudioHelper.Stub() {
    @Suppress("unused")
    constructor(context: Context) : this()

    override fun destroy() {
        CallAudioCapture.stop()
        exitProcess(0)
    }

    override fun start(port: Int, token: String) = CallAudioCapture.start(port, token)

    override fun stop() = CallAudioCapture.stop()

    override fun run(command: Array<String>): Int = try {
        Runtime.getRuntime().exec(command).waitFor()
    } catch (e: Exception) {
        Log.w("TrrnAudio", "run failed: $e")
        -1
    }
}
