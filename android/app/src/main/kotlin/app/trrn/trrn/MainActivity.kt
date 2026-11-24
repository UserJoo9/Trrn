package app.trrn.trrn

import android.Manifest
import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.provider.Telephony
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Host side (the phone that holds the SIM).
 *
 * Exposes call state, incoming SMS and a few call/SMS commands to Dart.
 * Call audio is NOT relayed here: it stays on this phone (earpiece,
 * speaker or Bluetooth earbuds). Audio relay comes later through the ESP32.
 */
class MainActivity : FlutterActivity() {
    private var events: EventChannel.EventSink? = null
    private var receiversRegistered = false

    private val requiredPermissions: Array<String>
        get() {
            val list = mutableListOf(
                Manifest.permission.READ_PHONE_STATE,
                Manifest.permission.READ_CALL_LOG,
                Manifest.permission.CALL_PHONE,
                Manifest.permission.RECEIVE_SMS,
                Manifest.permission.SEND_SMS,
                Manifest.permission.ANSWER_PHONE_CALLS,
            )
            if (Build.VERSION.SDK_INT >= 33) list.add(Manifest.permission.POST_NOTIFICATIONS)
            return list.toTypedArray()
        }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        EventChannel(messenger, "trrn/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                events = sink
                registerReceivers()
            }

            override fun onCancel(arguments: Any?) {
                events = null
            }
        })

        MethodChannel(messenger, "trrn/telephony").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "requestPermissions" -> {
                        requestPermissions(requiredPermissions, 1)
                        result.success(null)
                    }
                    "missingPermissions" -> result.success(missingPermissions())
                    "answer" -> result.success(answer())
                    "hangUp" -> result.success(hangUp())
                    "dial" -> result.success(dial(call.argument<String>("number") ?: ""))
                    "sendSms" -> result.success(
                        sendSms(call.argument<String>("to") ?: "", call.argument<String>("body") ?: "")
                    )
                    "setSpeaker" -> result.success(setSpeaker(call.argument<Boolean>("on") ?: false))
                    "battery" -> result.success(batteryLevel())
                    "deviceName" -> result.success("${Build.MANUFACTURER} ${Build.MODEL}")
                    else -> result.notImplemented()
                }
            } catch (e: SecurityException) {
                result.error("permission", e.message, null)
            } catch (e: Exception) {
                result.error("failed", e.message, null)
            }
        }
    }

    private fun missingPermissions(): List<String> =
        requiredPermissions.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }

    private fun registerReceivers() {
        if (receiversRegistered) return
        receiversRegistered = true
        val callFilter = IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED)
        val smsFilter = IntentFilter(Telephony.Sms.Intents.SMS_RECEIVED_ACTION)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(callReceiver, callFilter, Context.RECEIVER_EXPORTED)
            registerReceiver(smsReceiver, smsFilter, Context.RECEIVER_EXPORTED)
        } else {
            registerReceiver(callReceiver, callFilter)
            registerReceiver(smsReceiver, smsFilter)
        }
    }

    private val callReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val state = when (intent.getStringExtra(TelephonyManager.EXTRA_STATE)) {
                TelephonyManager.EXTRA_STATE_RINGING -> "ringing"
                TelephonyManager.EXTRA_STATE_OFFHOOK -> "active"
                else -> "idle"
            }
            // The number is only filled in when READ_CALL_LOG is granted.
            // Android sends this broadcast twice (with and without the number).
            @Suppress("DEPRECATION")
            val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)
            if (state == "ringing" && number == null) return
            events?.success(mapOf("t" to "call", "state" to state, "number" to (number ?: "")))
        }
    }

    private val smsReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val parts = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
            if (parts.isEmpty()) return
            val from = parts[0].displayOriginatingAddress ?: ""
            val body = parts.joinToString("") { it.displayMessageBody ?: "" }
            events?.success(
                mapOf("t" to "sms", "from" to from, "body" to body, "ts" to parts[0].timestampMillis)
            )
        }
    }

    private val telecom: TelecomManager
        get() = getSystemService(Context.TELECOM_SERVICE) as TelecomManager

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun answer(): Boolean {
        telecom.acceptRingingCall()
        return true
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun hangUp(): Boolean {
        if (Build.VERSION.SDK_INT < 28) return false
        return telecom.endCall()
    }

    @SuppressLint("MissingPermission")
    private fun dial(number: String): Boolean {
        if (number.isBlank()) return false
        val intent = Intent(Intent.ACTION_CALL, Uri.fromParts("tel", number, null))
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
        return true
    }

    @Suppress("DEPRECATION")
    private fun sendSms(to: String, body: String): Boolean {
        if (to.isBlank() || body.isBlank()) return false
        val sms: SmsManager = if (Build.VERSION.SDK_INT >= 31) {
            getSystemService(SmsManager::class.java)
        } else {
            SmsManager.getDefault()
        }
        val parts = sms.divideMessage(body)
        sms.sendMultipartTextMessage(to, null, parts, null, null)
        return true
    }

    @Suppress("DEPRECATION")
    private fun setSpeaker(on: Boolean): Boolean {
        val audio = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= 31) {
            if (!on) {
                audio.clearCommunicationDevice()
                return true
            }
            val speaker = audio.availableCommunicationDevices
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER } ?: return false
            return audio.setCommunicationDevice(speaker)
        }
        audio.isSpeakerphoneOn = on
        return true
    }

    private fun batteryLevel(): Int {
        val bm = getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        return bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
    }

    override fun onDestroy() {
        if (receiversRegistered) {
            unregisterReceiver(callReceiver)
            unregisterReceiver(smsReceiver)
            receiversRegistered = false
        }
        super.onDestroy()
    }
}
