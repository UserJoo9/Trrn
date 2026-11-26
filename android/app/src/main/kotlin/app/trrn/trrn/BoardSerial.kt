package app.trrn.trrn

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Setup commands to the Trrn board over Bluetooth (Serial Port Profile),
 * using the pairing the phone already has with it for calls. Works when the
 * board is on no Wi-Fi network; same commands as over Wi-Fi (see
 * firmware bridge_spp.c).
 *
 * "trrn/board_bt": `available` -> bool (paired with a "Trrn Bridge"),
 * `command {text}` -> the board's one-line reply.
 */
class BoardSerial(private val context: Context, messenger: BinaryMessenger) {
    companion object {
        private const val TAG = "TrrnBoardBt"
        private val SPP = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB")
        private const val NAME = "Trrn Bridge"
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var socket: BluetoothSocket? = null

    init {
        MethodChannel(messenger, "trrn/board_bt").setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(device() != null)
                "command" -> {
                    val text = call.argument<String>("text") ?: ""
                    worker.execute {
                        val reply = try {
                            send(text)
                        } catch (e: Exception) {
                            Log.w(TAG, "command failed: $e")
                            close()
                            null
                        }
                        main.post { result.success(reply) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private val adapter: BluetoothAdapter?
        get() = (context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter

    @SuppressLint("MissingPermission")
    private fun device() = try {
        adapter?.bondedDevices?.firstOrNull { it.name == NAME }
    } catch (e: SecurityException) {
        null
    }

    @SuppressLint("MissingPermission")
    private fun send(text: String): String? {
        var s = socket
        if (s == null || !s.isConnected) {
            val dev = device() ?: return null
            try { adapter?.cancelDiscovery() } catch (_: SecurityException) {}
            s = dev.createRfcommSocketToServiceRecord(SPP)
            s.connect()
            socket = s
            Log.i(TAG, "setup channel connected")
        }
        s!!.outputStream.write((text + "\n").toByteArray(Charsets.UTF_8))
        s.outputStream.flush()
        // One reply line; SCAN takes a few seconds.
        val input = s.inputStream
        val out = java.io.ByteArrayOutputStream()
        val deadline = System.currentTimeMillis() + 15000
        while (System.currentTimeMillis() < deadline) {
            if (input.available() == 0) {
                Thread.sleep(20)
                continue
            }
            val c = input.read()
            if (c < 0) break
            if (c == '\n'.code) return out.toString("UTF-8")
            out.write(c)
        }
        throw java.io.IOException("no reply")
    }

    private fun close() {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
    }
}
