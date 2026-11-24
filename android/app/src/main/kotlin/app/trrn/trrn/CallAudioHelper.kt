package app.trrn.trrn

import android.annotation.SuppressLint
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Build
import android.os.Looper
import android.os.Process
import android.util.Log
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.Socket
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
 *  app -> helper: 'Q' to quit.
 */
object CallAudioCapture {
    const val SAMPLE_RATE = 16000
    const val FRAME_BYTES = 640
    private const val TAG = "TrrnAudio"

    @Volatile private var running = false
    private var thread: Thread? = null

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
        thread = Thread({ run(port, token) }, "trrn-call-audio").apply { start() }
    }

    fun stop() {
        running = false
        thread?.interrupt()
        thread = null
    }

    @SuppressLint("MissingPermission")
    private fun run(port: Int, token: String) {
        var record: AudioRecord? = null
        var socket: Socket? = null
        try {
            val context = PrivilegedContext(systemContext())
            socket = Socket(InetAddress.getLoopbackAddress(), port)
            socket.tcpNoDelay = true
            val out: OutputStream = socket.getOutputStream()
            out.write((token + "\n").toByteArray())
            out.flush()
            listenForCommands(DataInputStream(socket.getInputStream()))

            val format = AudioFormat.Builder()
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .build()
            val builder = AudioRecord.Builder()
                .setAudioSource(MediaRecorder.AudioSource.VOICE_DOWNLINK)
                .setAudioFormat(format)
                .setBufferSizeInBytes(FRAME_BYTES * 10)
            if (Build.VERSION.SDK_INT >= 31) builder.setContext(context)
            record = builder.build()
            record.startRecording()
            Log.i(TAG, "capturing call downlink, state=${record.recordingState}")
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
                    val c = input.read()
                    if (c == -1 || c == 'Q'.code) {
                        running = false
                        return@Thread
                    }
                }
            } catch (_: Exception) {
                running = false
            }
        }, "trrn-call-audio-commands").start()
    }

    /** Entry point when started as root: `su -c "CLASSPATH=<apk> app_process / app.trrn.trrn.CallAudioMain <port> <token>"`. */
    @JvmStatic
    fun main(args: Array<String>) {
        if (args.size < 2) exitProcess(2)
        start(args[0].toInt(), args[1])
        thread?.join()
        exitProcess(0)
    }
}

/** Root entry point (a class with a static main for app_process). */
object CallAudioMain {
    @JvmStatic
    fun main(args: Array<String>) = CallAudioCapture.main(args)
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
