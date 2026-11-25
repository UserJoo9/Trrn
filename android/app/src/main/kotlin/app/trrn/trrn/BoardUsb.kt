package app.trrn.trrn

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.hoho.android.usbserial.driver.UsbSerialPort
import com.hoho.android.usbserial.driver.UsbSerialProber
import com.hoho.android.usbserial.util.SerialInputOutputManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * The Trrn board on a USB OTG cable (its CP2102 serial bridge). Carries the
 * same packets as UDP, in frames: A5 5A, length (2 bytes LE), packet, CRC-8
 * (see firmware bridge_usb.c). With the cable the board's radio is left to
 * the Bluetooth call alone, and the phone powers the board.
 *
 * "trrn/board_usb": `send {data}`, `open`; events "trrn/board_usb_events":
 * a packet (bytes) or {usb: open|closed|no_permission|none}.
 */
class BoardUsb(private val context: Context, messenger: BinaryMessenger) {
    companion object {
        private const val TAG = "TrrnBoardUsb"
        private const val ACTION_PERMISSION = "app.trrn.trrn.USB_PERMISSION"
        private const val BAUD = 921600
        private const val CP210X_VENDOR = 0x10C4
    }

    private val main = Handler(Looper.getMainLooper())
    private val writer = Executors.newSingleThreadExecutor()
    private var events: EventChannel.EventSink? = null
    private var port: UsbSerialPort? = null
    private var io: SerialInputOutputManager? = null
    private var state = "none"

    private val usb: UsbManager get() = context.getSystemService(Context.USB_SERVICE) as UsbManager

    init {
        EventChannel(messenger, "trrn/board_usb_events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                events = sink
                emitState()
                open()
            }

            override fun onCancel(arguments: Any?) {
                events = null
            }
        })
        MethodChannel(messenger, "trrn/board_usb").setMethodCallHandler { call, result ->
            when (call.method) {
                "send" -> {
                    val data = call.argument<ByteArray>("data")
                    if (data != null) send(data)
                    result.success(port != null)
                }
                "open" -> {
                    open()
                    result.success(null)
                }
                "reopenIfPermitted" -> {
                    open(askPermission = false)
                    result.success(port != null)
                }
                else -> result.notImplemented()
            }
        }
        val filter = IntentFilter().apply {
            addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
            addAction(ACTION_PERMISSION)
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                when (intent?.action) {
                    UsbManager.ACTION_USB_DEVICE_DETACHED -> close()
                    else -> main.postDelayed({ open() }, 300)
                }
            }
        }
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
    }

    private fun setState(s: String) {
        if (s == state) return
        state = s
        Log.i(TAG, "board cable: $s")
        emitState()
    }

    private fun emitState() {
        main.post { events?.success(mapOf("usb" to state)) }
    }

    /** Opens the board's serial port if it is plugged in (asks permission once when [askPermission]). */
    fun open(askPermission: Boolean = true) {
        if (port != null) return
        val driver = UsbSerialProber.getDefaultProber().findAllDrivers(usb)
            .firstOrNull { it.device.vendorId == CP210X_VENDOR }
        if (driver == null) {
            setState("none")
            return
        }
        if (!usb.hasPermission(driver.device)) {
            if (!askPermission) return
            setState("no_permission")
            val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
            val intent = Intent(ACTION_PERMISSION).setPackage(context.packageName)
            usb.requestPermission(driver.device, PendingIntent.getBroadcast(context, 0, intent, flags))
            return
        }
        try {
            val conn = usb.openDevice(driver.device) ?: return setState("no_permission")
            val p = driver.ports[0]
            p.open(conn)
            p.setParameters(BAUD, 8, UsbSerialPort.STOPBITS_1, UsbSerialPort.PARITY_NONE)
            // DTR/RTS reset the board through its auto-reset circuit: keep them off.
            try {
                p.dtr = false
                p.rts = false
            } catch (_: Exception) {
            }
            port = p
            val parser = FrameParser()
            io = SerialInputOutputManager(p, object : SerialInputOutputManager.Listener {
                override fun onNewData(data: ByteArray) {
                    parser.feed(data) { packet -> main.post { events?.success(packet) } }
                }

                override fun onRunError(e: Exception) {
                    Log.w(TAG, "read failed: $e")
                    main.post { close() }
                }
            }).apply {
                readBufferSize = 4096
                start()
            }
            setState("open")
        } catch (e: Exception) {
            Log.w(TAG, "open failed: $e")
            close()
        }
    }

    private fun close() {
        try {
            io?.stop()
        } catch (_: Exception) {
        }
        io = null
        try {
            port?.close()
        } catch (_: Exception) {
        }
        port = null
        setState("none")
    }

    private fun send(packet: ByteArray) {
        val p = port ?: return
        val frame = ByteArray(packet.size + 5)
        frame[0] = 0xA5.toByte()
        frame[1] = 0x5A
        frame[2] = (packet.size and 0xff).toByte()
        frame[3] = (packet.size shr 8).toByte()
        System.arraycopy(packet, 0, frame, 4, packet.size)
        frame[frame.size - 1] = crc8(packet, packet.size)
        writer.execute {
            try {
                p.write(frame, 200)
            } catch (e: Exception) {
                Log.w(TAG, "write failed: $e")
            }
        }
    }

    private class FrameParser {
        private var st = 0
        private var want = 0
        private var got = 0
        private val buf = ByteArray(2800)

        fun feed(data: ByteArray, onPacket: (ByteArray) -> Unit) {
            for (b in data) {
                val c = b.toInt() and 0xff
                when (st) {
                    0 -> if (c == 0xA5) st = 1
                    1 -> st = if (c == 0x5A) 2 else 0
                    2 -> { want = c; st = 3 }
                    3 -> {
                        want = want or (c shl 8)
                        got = 0
                        st = if (want in 1..2700) 4 else 0
                    }
                    4 -> {
                        buf[got++] = b
                        if (got == want) st = 5
                    }
                    5 -> {
                        st = 0
                        if (crc8(buf, want) == b) onPacket(buf.copyOf(want))
                    }
                }
            }
        }
    }
}

private fun crc8(d: ByteArray, n: Int): Byte {
    var c = 0
    for (i in 0 until n) {
        c = c xor (d[i].toInt() and 0xff)
        repeat(8) { c = if (c and 0x80 != 0) ((c shl 1) xor 0x07) and 0xff else (c shl 1) and 0xff }
    }
    return c.toByte()
}
