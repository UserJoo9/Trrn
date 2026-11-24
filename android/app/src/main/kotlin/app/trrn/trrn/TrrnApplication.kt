package app.trrn.trrn

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Application
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.CallLog
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.ContactsContract
import android.provider.Settings
import android.provider.Telephony
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Host side (the phone that holds the SIM).
 *
 * The Flutter engine belongs to the Application, not the Activity, so the
 * Dart WebSocket server keeps running after the user closes or swipes away
 * the app. [TrrnHostService] keeps the process alive in the background.
 *
 * Exposes call state, incoming SMS and a few call/SMS commands to Dart.
 * Call audio is NOT relayed here: it stays on this phone (earpiece,
 * speaker or Bluetooth earbuds). Audio relay comes later through the ESP32.
 */
class TrrnApplication : Application() {
    companion object {
        const val ENGINE_ID = "trrn"
    }

    private var events: EventChannel.EventSink? = null
    private var receiversRegistered = false

    /** The visible activity, for things that need one (permission prompts). */
    private var activity: Activity? = null

    val requiredPermissions: Array<String>
        get() {
            val list = mutableListOf(
                Manifest.permission.READ_PHONE_STATE,
                Manifest.permission.READ_CALL_LOG,
                Manifest.permission.READ_CONTACTS,
                Manifest.permission.CALL_PHONE,
                Manifest.permission.RECEIVE_SMS,
                Manifest.permission.SEND_SMS,
                Manifest.permission.ANSWER_PHONE_CALLS,
            )
            if (Build.VERSION.SDK_INT >= 33) list.add(Manifest.permission.POST_NOTIFICATIONS)
            return list.toTypedArray()
        }

    override fun onCreate() {
        super.onCreate()
        trackActivity()

        // Plugins are registered automatically by the FlutterEngine constructor.
        val engine = FlutterEngine(this)
        setUpChannels(engine)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    }

    private fun trackActivity() {
        registerActivityLifecycleCallbacks(object : ActivityLifecycleCallbacks {
            override fun onActivityResumed(a: Activity) { activity = a }
            override fun onActivityPaused(a: Activity) { if (activity === a) activity = null }
            override fun onActivityDestroyed(a: Activity) { if (activity === a) activity = null }
            override fun onActivityCreated(a: Activity, b: Bundle?) {}
            override fun onActivityStarted(a: Activity) {}
            override fun onActivityStopped(a: Activity) {}
            override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
        })
    }

    private fun setUpChannels(engine: FlutterEngine) {
        val messenger = engine.dartExecutor.binaryMessenger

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
                        // Without a screen (after boot) there is nobody to ask.
                        activity?.requestPermissions(requiredPermissions, 1)
                        result.success(null)
                    }
                    "missingPermissions" -> result.success(missingPermissions())
                    "startService" -> result.success(TrrnHostService.start(this))
                    "stopService" -> {
                        TrrnHostService.stop(this)
                        result.success(true)
                    }
                    "requestIgnoreBatteryOptimizations" -> result.success(requestIgnoreBatteryOptimizations())
                    "answer" -> result.success(answer())
                    "hangUp" -> result.success(hangUp())
                    "dial" -> result.success(dial(call.argument<String>("number") ?: ""))
                    "sendSms" -> result.success(
                        sendSms(call.argument<String>("to") ?: "", call.argument<String>("body") ?: "")
                    )
                    "setSpeaker" -> result.success(setSpeaker(call.argument<Boolean>("on") ?: false))
                    "battery" -> result.success(batteryLevel())
                    "contacts" -> result.success(contacts())
                    "recents" -> result.success(recents())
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

    /** Asks once to leave Trrn out of battery optimization, so it is not frozen in the background. */
    @SuppressLint("BatteryLife")
    private fun requestIgnoreBatteryOptimizations(): Boolean {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isIgnoringBatteryOptimizations(packageName)) return true
        val prefs = getSharedPreferences("trrn_native", Context.MODE_PRIVATE)
        if (prefs.getBoolean("asked_battery", false)) return false
        val current = activity ?: return false
        prefs.edit().putBoolean("asked_battery", true).apply()
        current.startActivity(
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
        )
        return false
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val recentsChanged = Runnable { events?.success(mapOf("t" to "recents_changed")) }
    private var callLogObserved = false

    /** Tells Dart when the call log changes, at most once a second. */
    private val callLogObserver = object : ContentObserver(mainHandler) {
        override fun onChange(selfChange: Boolean) {
            mainHandler.removeCallbacks(recentsChanged)
            mainHandler.postDelayed(recentsChanged, 1000)
        }
    }

    private fun observeCallLog() {
        if (callLogObserved) return
        if (checkSelfPermission(Manifest.permission.READ_CALL_LOG) != PackageManager.PERMISSION_GRANTED) return
        try {
            contentResolver.registerContentObserver(CallLog.Calls.CONTENT_URI, true, callLogObserver)
            callLogObserved = true
        } catch (e: SecurityException) {
            // Tried again on the next recents request.
        }
    }

    /** The last 200 calls from the system call log, newest first. */
    private fun recents(): List<Map<String, Any>> {
        if (checkSelfPermission(Manifest.permission.READ_CALL_LOG) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("READ_CALL_LOG not granted")
        }
        observeCallLog()
        val list = mutableListOf<Map<String, Any>>()
        contentResolver.query(
            CallLog.Calls.CONTENT_URI.buildUpon().appendQueryParameter(CallLog.Calls.LIMIT_PARAM_KEY, "200").build(),
            arrayOf(
                CallLog.Calls._ID,
                CallLog.Calls.NUMBER,
                CallLog.Calls.CACHED_NAME,
                CallLog.Calls.TYPE,
                CallLog.Calls.DATE,
                CallLog.Calls.DURATION,
            ),
            null,
            null,
            CallLog.Calls.DATE + " DESC",
        )?.use { c ->
            while (c.moveToNext() && list.size < 200) {
                val type = when (c.getInt(3)) {
                    CallLog.Calls.INCOMING_TYPE, CallLog.Calls.ANSWERED_EXTERNALLY_TYPE -> "incoming"
                    CallLog.Calls.OUTGOING_TYPE -> "outgoing"
                    CallLog.Calls.MISSED_TYPE, CallLog.Calls.VOICEMAIL_TYPE -> "missed"
                    CallLog.Calls.REJECTED_TYPE, CallLog.Calls.BLOCKED_TYPE -> "rejected"
                    else -> "incoming"
                }
                list.add(
                    mapOf(
                        "id" to c.getLong(0),
                        "number" to (c.getString(1) ?: ""),
                        "name" to (c.getString(2) ?: ""),
                        "type" to type,
                        "ts" to c.getLong(4),
                        "duration" to c.getLong(5),
                    )
                )
            }
        }
        return list
    }

    private fun registerReceivers() {
        observeCallLog()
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

    /** Places the call through Telecom, which works with no Trrn screen open. */
    @SuppressLint("MissingPermission")
    private fun dial(number: String): Boolean {
        if (number.isBlank()) return false
        telecom.placeCall(Uri.fromParts("tel", number, null), Bundle())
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

    /** Contacts that have at least one number, as [{name, numbers}]. */
    private fun contacts(): List<Map<String, Any>> {
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("READ_CONTACTS not granted")
        }
        val byContact = LinkedHashMap<Long, Pair<String, LinkedHashMap<String, String>>>()
        contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            arrayOf(
                ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Phone.NUMBER,
            ),
            null,
            null,
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME + " COLLATE LOCALIZED ASC",
        )?.use { c ->
            while (c.moveToNext()) {
                val id = c.getLong(0)
                val name = c.getString(1)?.trim().orEmpty()
                val number = c.getString(2)?.trim().orEmpty()
                if (number.isEmpty()) continue
                val entry = byContact.getOrPut(id) { Pair(name, LinkedHashMap()) }
                // The same number is often stored twice (with and without +20).
                val digits = number.filter { it.isDigit() }
                entry.second.putIfAbsent(digits.takeLast(10), number)
            }
        }
        return byContact.values
            .filter { it.second.isNotEmpty() }
            .map { mapOf("name" to it.first.ifEmpty { it.second.values.first() }, "numbers" to it.second.values.toList()) }
    }

    private fun batteryLevel(): Int {
        val bm = getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        return bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
    }
}
