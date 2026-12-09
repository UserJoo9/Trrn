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
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.ContactsContract
import android.provider.Settings
import android.provider.Telephony
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telephony.SubscriptionManager
import android.telephony.PhoneStateListener
import android.telephony.TelephonyCallback
import android.telephony.SmsManager
import android.telephony.TelephonyManager
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File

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

        @Suppress("DEPRECATION")
        fun setCommunicationSpeaker(context: Context, on: Boolean): Boolean {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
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
                Manifest.permission.WRITE_CALL_LOG,
                Manifest.permission.READ_CONTACTS,
                Manifest.permission.CALL_PHONE,
                Manifest.permission.RECEIVE_SMS,
                Manifest.permission.SEND_SMS,
                Manifest.permission.READ_SMS,
                Manifest.permission.ANSWER_PHONE_CALLS,
            )
            // Needed to read a SIM's own number on Android 11+.
            if (Build.VERSION.SDK_INT >= 30) list.add(Manifest.permission.READ_PHONE_NUMBERS)
            if (Build.VERSION.SDK_INT >= 31) {
                list.add(Manifest.permission.BLUETOOTH_ADVERTISE)
                list.add(Manifest.permission.BLUETOOTH_CONNECT)
            }
            if (Build.VERSION.SDK_INT >= 33) list.add(Manifest.permission.POST_NOTIFICATIONS)
            return list.toTypedArray()
        }

    override fun onCreate() {
        super.onCreate()
        trackActivity()

        // Plugins are registered automatically by the FlutterEngine constructor.
        val engine = FlutterEngine(this)
        setUpChannels(engine)
        CallAudioBridge(this, engine.dartExecutor.binaryMessenger)
        BoardSerial(this, engine.dartExecutor.binaryMessenger)
        BoardUsb(this, engine.dartExecutor.binaryMessenger)
        val ble = BleBeacon(
            this,
            onCommand = { command ->
                mainHandler.post {
                    // Dart first: a call answered from the iPhone is relayed
                    // (audio through the board), not one taken on this phone.
                    // Events reach Dart in order, so this lands before off-hook.
                    events?.success(mapOf("t" to "ble_command", "command" to command))
                    when (command) {
                        "A" -> TrrnInCallService.instance?.answer() ?: answer()
                        "E" -> TrrnInCallService.instance?.end() ?: hangUp()
                    }
                }
            },
            onLink = { linked ->
                mainHandler.post { events?.success(mapOf("t" to "ble", "linked" to linked)) }
            },
        )
        MethodChannel(engine.dartExecutor.binaryMessenger, "trrn/ble").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(ble.start(call.argument<String>("pin") ?: ""))
                "stop" -> {
                    ble.stop()
                    result.success(null)
                }
                "notify" -> {
                    ble.notify(call.argument<String>("payload") ?: "")
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        TrrnInCallService.onIncomingNumber = { number ->
            if (number != lastNumber || System.currentTimeMillis() - lastNumberAt > 5000) {
                lastNumber = number
                lastNumberAt = System.currentTimeMillis()
                val sub = pendingRingSub ?: ringWithoutNumberSub
                if (sub != null) {
                    pendingRingSub = null
                    emitCall("ringing", sub, number)
                }
            }
        }
        TrrnInCallService.onStateChanged = { muted, held ->
            mainHandler.post {
                events?.success(mapOf("t" to "controls", "muted" to muted, "held" to held))
            }
        }
        VoiceEngine(this, engine.dartExecutor.binaryMessenger)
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
                    "audioRoute" -> result.success(
                        TrrnInCallService.instance?.route(call.argument<Boolean>("bluetooth") ?: false) ?: false
                    )
                    "openBluetoothSettings" -> {
                        val intent = Intent(Settings.ACTION_BLUETOOTH_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        (activity ?: this).startActivity(intent)
                        result.success(true)
                    }
                    "wifiName" -> result.success(wifiName())
                    "callNetLock" -> {
                        callNetLock(call.argument<Boolean>("on") ?: false)
                        result.success(null)
                    }
                    "answer" -> result.success(TrrnInCallService.instance?.answer() ?: answer())
                    "hangUp" -> result.success(TrrnInCallService.instance?.end() ?: hangUp())
                    "dtmf" -> result.success(
                        TrrnInCallService.instance?.dtmf((call.argument<String>("digit") ?: "").firstOrNull() ?: ' ')
                            ?: false
                    )
                    "mute" -> result.success(TrrnInCallService.instance?.mute(call.argument<Boolean>("on") ?: false) ?: false)
                    "hold" -> result.success(TrrnInCallService.instance?.hold(call.argument<Boolean>("on") ?: false) ?: false)
                    "callControls" -> result.success(
                        TrrnInCallService.instance.let {
                            mapOf(
                                "bound" to (it != null),
                                "muted" to (it?.muted ?: false),
                                "held" to (it?.held ?: false),
                                "canHold" to (it?.canHold ?: false),
                                "phase" to (it?.phase ?: ""),
                            )
                        }
                    )
                    "dial" -> result.success(
                        dial(call.argument<String>("number") ?: "", call.argument<Int>("subId") ?: -1)
                    )
                    "ussd" -> sendUssd(
                        call.argument<String>("code") ?: "",
                        call.argument<Int>("subId") ?: -1,
                        result,
                    )
                    "sendSms" -> result.success(
                        sendSms(
                            call.argument<String>("to") ?: "",
                            call.argument<String>("body") ?: "",
                            call.argument<Int>("subId") ?: -1,
                            call.argument<String>("ref") ?: "",
                        )
                    )
                    "threads" -> result.success(threads())
                    "thread" -> result.success(
                        thread(
                            call.argument<Number>("threadId")?.toLong() ?: -1L,
                            call.argument<String>("address") ?: "",
                            call.argument<Number>("before")?.toLong() ?: Long.MAX_VALUE,
                        )
                    )
                    "sims" -> result.success(sims())
                    "setSpeaker" -> result.success(setSpeaker(call.argument<Boolean>("on") ?: false))
                    "battery" -> result.success(batteryLevel())
                    "contacts" -> result.success(contacts())
                    "recents" -> result.success(recents())
                    "deleteRecents" -> result.success(
                        deleteRecents(call.argument<List<Number>>("ids")?.map { it.toLong() } ?: emptyList())
                    )
                    "deviceName" -> result.success("${Build.MANUFACTURER} ${Build.MODEL}")
                    else -> result.notImplemented()
                }
            } catch (e: SecurityException) {
                result.error("permission", e.message, null)
            } catch (e: Exception) {
                result.error("failed", e.message, null)
            }
        }

        MethodChannel(messenger, "trrn/contacts").setMethodCallHandler { call, result ->
            when (call.method) {
                "list" -> {
                    if (checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED) {
                        result.success(contacts())
                    } else {
                        result.success(emptyList<Map<String, Any>>())
                    }
                }
                "hideKeyboard" -> result.success(null)
                else -> result.notImplemented()
            }
        }

        val clientChannel = MethodChannel(messenger, "trrn/client")
        TrrnClientService.onCallAction = { action ->
            mainHandler.post { clientChannel.invokeMethod(action, null) }
        }
        MainActivity.onOpenMessages = { address ->
            mainHandler.post { clientChannel.invokeMethod("openMessages", address) }
        }
        clientChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "requestPermissions" -> {
                        activity?.requestPermissions(clientPermissions, 2)
                        result.success(null)
                    }
                    "missingPermissions" -> result.success(missingClientPermissions())
                    "requestIgnoreBatteryOptimizations" -> result.success(requestIgnoreBatteryOptimizations())
                    "startService" -> result.success(TrrnClientService.start(this))
                    "stopService" -> {
                        TrrnClientService.stop(this)
                        result.success(true)
                    }
                    "updateService" -> {
                        TrrnClientService.updateStatus(
                            this,
                            call.argument<Boolean>("connected") ?: false,
                            call.argument<String>("host") ?: "",
                            call.argument<Boolean>("inCall") ?: false,
                        )
                        result.success(true)
                    }
                    "incomingCall" -> {
                        TrrnClientService.showIncomingCall(
                            this,
                            call.argument<String>("number") ?: "",
                            call.argument<String>("name") ?: "",
                            call.argument<String>("sim") ?: "",
                        )
                        result.success(true)
                    }
                    "activeCall" -> {
                        TrrnClientService.showActiveCall(
                            this,
                            call.argument<String>("number") ?: "",
                            call.argument<String>("name") ?: "",
                            call.argument<String>("sim") ?: "",
                        )
                        result.success(true)
                    }
                    "endCall" -> {
                        TrrnClientService.endCall(this)
                        result.success(true)
                    }
                    "smsNotify" -> {
                        TrrnClientService.showSmsNotification(
                            this,
                            call.argument<String>("address") ?: "",
                            call.argument<String>("name") ?: "",
                            call.argument<String>("body") ?: "",
                        )
                        result.success(true)
                    }
                    "callNetLock" -> {
                        callNetLock(call.argument<Boolean>("on") ?: false)
                        result.success(null)
                    }
                    "setCallWindowFlags" -> {
                        MainActivity.setCallWindowFlags(call.argument<Boolean>("on") ?: false)
                        result.success(true)
                    }
                    "consumeOpenAddress" -> {
                        val addr = MainActivity.pendingOpenAddress
                        MainActivity.pendingOpenAddress = null
                        result.success(addr)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("failed", e.message, null)
            }
        }

        val recordingsChannel = MethodChannel(messenger, "trrn/recordings")
        recordingsChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "dir" -> {
                        val dir = File(filesDir, "recordings").apply { mkdirs() }
                        result.success(dir.absolutePath)
                    }
                    "play" -> {
                        val path = call.argument<String>("path") ?: ""
                        stopRecordingPlayer()
                        val player = MediaPlayer().apply {
                            setAudioAttributes(
                                AudioAttributes.Builder()
                                    .setUsage(AudioAttributes.USAGE_MEDIA)
                                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                    .build()
                            )
                            setDataSource(path)
                            prepare()
                            setOnCompletionListener {
                                stopRecordingPlayer()
                                mainHandler.post { recordingsChannel.invokeMethod("playbackEnded", null) }
                            }
                            start()
                        }
                        recordingPlayer = player
                        result.success(player.duration)
                    }
                    "pause" -> {
                        recordingPlayer?.let { if (it.isPlaying) it.pause() }
                        result.success(true)
                    }
                    "resume" -> {
                        recordingPlayer?.let { if (!it.isPlaying) it.start() }
                        result.success(true)
                    }
                    "stopPlay" -> {
                        stopRecordingPlayer()
                        result.success(true)
                    }
                    "seek" -> {
                        val ms = call.argument<Int>("ms") ?: 0
                        recordingPlayer?.seekTo(ms)
                        result.success(true)
                    }
                    "position" -> result.success(recordingPlayer?.currentPosition ?: 0)
                    "share" -> {
                        val path = call.argument<String>("path") ?: ""
                        val title = call.argument<String>("title") ?: "تسجيل مكالمة"
                        val file = File(path)
                        val uri = FileProvider.getUriForFile(this, "$packageName.files", file)
                        val intent = Intent(Intent.ACTION_SEND)
                            .setType("audio/wav")
                            .putExtra(Intent.EXTRA_STREAM, uri)
                            .putExtra(Intent.EXTRA_SUBJECT, title)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        val chooser = Intent.createChooser(intent, title)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        (activity ?: this).startActivity(chooser)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("failed", e.message, null)
            }
        }
    }

    private var recordingPlayer: MediaPlayer? = null

    private fun stopRecordingPlayer() {
        recordingPlayer?.let {
            try { it.stop() } catch (_: Exception) {}
            try { it.release() } catch (_: Exception) {}
        }
        recordingPlayer = null
    }

    private val clientPermissions: Array<String>
        get() {
            val list = mutableListOf(
                Manifest.permission.RECORD_AUDIO,
                Manifest.permission.READ_CONTACTS,
            )
            if (Build.VERSION.SDK_INT >= 33) list.add(Manifest.permission.POST_NOTIFICATIONS)
            return list.toTypedArray()
        }

    private fun missingClientPermissions(): List<String> =
        clientPermissions.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }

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

    /** Deletes calls from the system call log by id; returns how many went. */
    private fun deleteRecents(ids: List<Long>): Int {
        if (checkSelfPermission(Manifest.permission.WRITE_CALL_LOG) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("WRITE_CALL_LOG not granted")
        }
        var deleted = 0
        // SQLite caps bound arguments, so delete in chunks.
        for (chunk in ids.distinct().chunked(400)) {
            val where = CallLog.Calls._ID + " IN (" + chunk.joinToString(",") { "?" } + ")"
            deleted += contentResolver.delete(
                CallLog.Calls.CONTENT_URI,
                where,
                chunk.map { it.toString() }.toTypedArray(),
            )
        }
        return deleted
    }

    /** The last 200 calls from the system call log, newest first. */
    private fun recents(): List<Map<String, Any>> {
        if (checkSelfPermission(Manifest.permission.READ_CALL_LOG) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("READ_CALL_LOG not granted")
        }
        observeCallLog()
        val list = mutableListOf<Map<String, Any>>()
        val accounts = subIdsByAccount()
        contentResolver.query(
            CallLog.Calls.CONTENT_URI.buildUpon().appendQueryParameter(CallLog.Calls.LIMIT_PARAM_KEY, "200").build(),
            arrayOf(
                CallLog.Calls._ID,
                CallLog.Calls.NUMBER,
                CallLog.Calls.CACHED_NAME,
                CallLog.Calls.TYPE,
                CallLog.Calls.DATE,
                CallLog.Calls.DURATION,
                CallLog.Calls.PHONE_ACCOUNT_ID,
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
                        "subId" to (c.getString(6)?.let { accounts[it] ?: it.toIntOrNull() } ?: -1),
                    )
                )
            }
        }
        return list
    }

    // MARK: SIMs

    private val subscriptions: SubscriptionManager
        get() = getSystemService(SubscriptionManager::class.java)

    private var simsWatched = false

    /** Active SIMs as [{subId, slot, carrier, name, number}]. */
    @SuppressLint("MissingPermission", "HardwareIds")
    private fun sims(): List<Map<String, Any>> {
        if (checkSelfPermission(Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("READ_PHONE_STATE not granted")
        }
        watchSims()
        val list = subscriptions.activeSubscriptionInfoList ?: return emptyList()
        return list.sortedBy { it.simSlotIndex }.map { info ->
            val number = try {
                if (Build.VERSION.SDK_INT >= 33) subscriptions.getPhoneNumber(info.subscriptionId)
                else @Suppress("DEPRECATION") info.number ?: ""
            } catch (e: SecurityException) {
                ""
            }
            mapOf(
                "subId" to info.subscriptionId,
                "slot" to info.simSlotIndex,
                "carrier" to (info.carrierName?.toString() ?: ""),
                "name" to (info.displayName?.toString() ?: ""),
                "number" to number,
            )
        }
    }

    /** Tells Dart when SIMs are added or removed, and listens to each SIM's calls. */
    @SuppressLint("MissingPermission")
    private fun watchSims() {
        if (simsWatched) return
        if (checkSelfPermission(Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) return
        simsWatched = true
        val listener = object : SubscriptionManager.OnSubscriptionsChangedListener() {
            override fun onSubscriptionsChanged() {
                registerCallCallbacks()
                events?.success(mapOf("t" to "sims_changed"))
            }
        }
        if (Build.VERSION.SDK_INT >= 30) {
            subscriptions.addOnSubscriptionsChangedListener(mainExecutor, listener)
        } else {
            // Before Android 11 the listener runs on the calling thread's looper (main here).
            @Suppress("DEPRECATION")
            subscriptions.addOnSubscriptionsChangedListener(listener)
        }
        registerCallCallbacks()
    }

    /** The PhoneAccountHandle Telecom uses for a SIM, to place a call on it. */
    @SuppressLint("MissingPermission")
    private fun accountFor(subId: Int): PhoneAccountHandle? {
        if (subId < 0) return null
        return telecom.callCapablePhoneAccounts.firstOrNull { subIdOf(it) == subId }
    }

    /** The subscription id behind a SIM's PhoneAccountHandle, or null. */
    @SuppressLint("MissingPermission", "HardwareIds")
    private fun subIdOf(handle: PhoneAccountHandle): Int? {
        if (Build.VERSION.SDK_INT >= 30) {
            val id = getSystemService(TelephonyManager::class.java).getSubscriptionId(handle)
            return if (id == SubscriptionManager.INVALID_SUBSCRIPTION_ID) null else id
        }
        // Before Android 11 the handle id is the SIM's ICCID on most phones,
        // and the subscription id on some.
        val infos = subscriptions.activeSubscriptionInfoList ?: return null
        @Suppress("DEPRECATION")
        return infos.firstOrNull { it.iccId == handle.id || it.subscriptionId.toString() == handle.id }
            ?.subscriptionId
    }

    /** Maps the call log's PHONE_ACCOUNT_ID to a subscription id. */
    @SuppressLint("MissingPermission")
    private fun subIdsByAccount(): Map<String, Int> {
        return try {
            telecom.callCapablePhoneAccounts.mapNotNull { h -> subIdOf(h)?.let { h.id to it } }.toMap()
        } catch (e: SecurityException) {
            emptyMap()
        }
    }

    // MARK: Call state per SIM

    /** TelephonyCallback on Android 12+, PhoneStateListener before. */
    private val callCallbacks = mutableMapOf<Int, Any>()
    private var lastNumber = ""
    private var lastNumberAt = 0L
    private var pendingRingSub: Int? = null

    /** The SIM of a ringing call already sent without its number, or null. */
    private var ringWithoutNumberSub: Int? = null

    private fun emitCall(state: String, subId: Int, number: String) {
        ringWithoutNumberSub = if (state == "ringing" && number.isEmpty()) subId else null
        events?.success(mapOf("t" to "call", "state" to state, "number" to number, "subId" to subId))
    }

    private fun recentNumber(): String =
        if (System.currentTimeMillis() - lastNumberAt < 5000) lastNumber else ""

    /** One call-state callback per SIM, so each call event says which SIM it is on. */
    @SuppressLint("MissingPermission")
    private fun registerCallCallbacks() {
        if (checkSelfPermission(Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) return
        val active = subscriptions.activeSubscriptionInfoList?.map { it.subscriptionId }?.toSet() ?: emptySet()
        val telephony = getSystemService(TelephonyManager::class.java)
        for (subId in callCallbacks.keys - active) {
            val old = callCallbacks.remove(subId)
            if (Build.VERSION.SDK_INT >= 31 && old is TelephonyCallback) {
                telephony.unregisterTelephonyCallback(old)
            } else if (old is PhoneStateListener) {
                @Suppress("DEPRECATION")
                telephony.listen(old, PhoneStateListener.LISTEN_NONE)
            }
        }
        for (subId in active - callCallbacks.keys) {
            val perSim = telephony.createForSubscriptionId(subId)
            if (Build.VERSION.SDK_INT >= 31) {
                val callback = object : TelephonyCallback(), TelephonyCallback.CallStateListener {
                    override fun onCallStateChanged(state: Int) = onSimCallState(subId, state)
                }
                perSim.registerTelephonyCallback(mainExecutor, callback)
                callCallbacks[subId] = callback
            } else {
                @Suppress("DEPRECATION")
                // Created on the main thread, so its callbacks run there.
                val listener = object : PhoneStateListener() {
                    @Deprecated("Deprecated in Java")
                    override fun onCallStateChanged(state: Int, phoneNumber: String?) {
                        if (!phoneNumber.isNullOrEmpty()) {
                            lastNumber = phoneNumber
                            lastNumberAt = System.currentTimeMillis()
                        }
                        onSimCallState(subId, state)
                    }
                }
                @Suppress("DEPRECATION")
                perSim.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
                callCallbacks[subId] = listener
            }
        }
    }

    private fun onSimCallState(subId: Int, state: Int) {
        when (state) {
            TelephonyManager.CALL_STATE_RINGING -> {
                val number = recentNumber()
                if (number.isNotEmpty()) {
                    emitCall("ringing", subId, number)
                } else {
                    // The number comes in the PHONE_STATE broadcast; wait a little for it.
                    pendingRingSub = subId
                    mainHandler.postDelayed({
                        if (pendingRingSub == subId) {
                            pendingRingSub = null
                            emitCall("ringing", subId, "")
                        }
                    }, 1500)
                }
            }
            TelephonyManager.CALL_STATE_OFFHOOK -> emitCall("active", subId, recentNumber())
            else -> {
                if (pendingRingSub == subId) pendingRingSub = null
                emitCall("idle", subId, "")
            }
        }
    }

    // MARK: SMS history

    private val smsChanged = Runnable { events?.success(mapOf("t" to "sms_changed")) }
    private var smsObserved = false

    /** Tells Dart when any SMS is added or changed (also ones sent from this phone). */
    private val smsObserver = object : ContentObserver(mainHandler) {
        override fun onChange(selfChange: Boolean) {
            mainHandler.removeCallbacks(smsChanged)
            mainHandler.postDelayed(smsChanged, 800)
        }
    }

    private fun observeSms() {
        if (smsObserved) return
        if (checkSelfPermission(Manifest.permission.READ_SMS) != PackageManager.PERMISSION_GRANTED) return
        try {
            contentResolver.registerContentObserver(Uri.parse("content://sms"), true, smsObserver)
            smsObserved = true
        } catch (e: SecurityException) {
            // Tried again on the next request.
        }
    }

    private fun requireSms() {
        if (checkSelfPermission(Manifest.permission.READ_SMS) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("READ_SMS not granted")
        }
        observeSms()
    }

    private fun smsStatus(type: Int): String = when (type) {
        Telephony.Sms.MESSAGE_TYPE_FAILED -> "failed"
        Telephony.Sms.MESSAGE_TYPE_OUTBOX, Telephony.Sms.MESSAGE_TYPE_QUEUED -> "sending"
        else -> "sent"
    }

    private fun isOutgoing(type: Int) = type != Telephony.Sms.MESSAGE_TYPE_INBOX

    /** One row per conversation, newest first: the last message and the unread count. */
    private fun threads(): List<Map<String, Any>> {
        requireSms()
        val byThread = LinkedHashMap<Long, MutableMap<String, Any>>()
        contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(
                Telephony.Sms.THREAD_ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.BODY,
                Telephony.Sms.DATE,
                Telephony.Sms.TYPE,
                Telephony.Sms.READ,
                Telephony.Sms.SUBSCRIPTION_ID,
            ),
            null,
            null,
            Telephony.Sms.DATE + " DESC",
        )?.use { c ->
            var scanned = 0
            while (c.moveToNext() && scanned < 5000) {
                scanned++
                val threadId = c.getLong(0)
                val type = c.getInt(4)
                val unread = type == Telephony.Sms.MESSAGE_TYPE_INBOX && c.getInt(5) == 0
                val row = byThread[threadId]
                if (row == null) {
                    byThread[threadId] = mutableMapOf(
                        "threadId" to threadId,
                        "address" to (c.getString(1) ?: ""),
                        "body" to (c.getString(2) ?: ""),
                        "ts" to c.getLong(3),
                        "outgoing" to isOutgoing(type),
                        "unread" to if (unread) 1 else 0,
                        "subId" to c.getInt(6),
                    )
                } else if (unread) {
                    row["unread"] = (row["unread"] as Int) + 1
                }
            }
        }
        return byThread.values.toList()
    }

    /** Up to 100 messages of one conversation older than [before], newest first. */
    private fun thread(threadId: Long, address: String, before: Long): List<Map<String, Any>> {
        requireSms()
        val (selection, args) = if (threadId >= 0) {
            "${Telephony.Sms.THREAD_ID} = ? AND ${Telephony.Sms.DATE} < ?" to
                arrayOf(threadId.toString(), before.toString())
        } else {
            "${Telephony.Sms.ADDRESS} = ? AND ${Telephony.Sms.DATE} < ?" to
                arrayOf(address, before.toString())
        }
        val list = mutableListOf<Map<String, Any>>()
        contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.THREAD_ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.BODY,
                Telephony.Sms.DATE,
                Telephony.Sms.TYPE,
                Telephony.Sms.SUBSCRIPTION_ID,
            ),
            selection,
            args,
            Telephony.Sms.DATE + " DESC",
        )?.use { c ->
            while (c.moveToNext() && list.size < 100) {
                val type = c.getInt(5)
                list.add(
                    mapOf(
                        "id" to c.getLong(0),
                        "threadId" to c.getLong(1),
                        "address" to (c.getString(2) ?: ""),
                        "body" to (c.getString(3) ?: ""),
                        "ts" to c.getLong(4),
                        "outgoing" to isOutgoing(type),
                        "status" to smsStatus(type),
                        "subId" to c.getInt(6),
                    )
                )
            }
        }
        return list
    }

    // MARK: SMS send status

    private val sentAction = "app.trrn.trrn.SMS_SENT"
    private val pendingParts = mutableMapOf<String, Int>()
    private val failedRefs = mutableMapOf<String, String>()
    private var sentReceiverRegistered = false

    private val sentReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val ref = intent.getStringExtra("ref") ?: return
            val code = resultCode
            val errorCode = intent.getIntExtra("errorCode", -1)
            android.util.Log.i("Trrn", "SMS part sent: ref=$ref resultCode=$code errorCode=$errorCode")
            if (code != android.app.Activity.RESULT_OK) {
                failedRefs[ref] = smsError(code) + if (errorCode > 0) " ($errorCode)" else ""
            }
            val left = (pendingParts[ref] ?: 1) - 1
            if (left > 0) {
                pendingParts[ref] = left
                return
            }
            pendingParts.remove(ref)
            val error = failedRefs.remove(ref)
            events?.success(
                mapOf(
                    "t" to "sms_status",
                    "ref" to ref,
                    "status" to if (error != null) "failed" else "sent",
                    "error" to (error ?: ""),
                )
            )
        }
    }

    // Before Android 13 there is no "not exported" flag; the sent intents are
    // explicit (setPackage) and immutable, so only this app can send them.
    @SuppressLint("UnspecifiedRegisterReceiverFlag")
    private fun registerSentReceiver() {
        if (sentReceiverRegistered) return
        sentReceiverRegistered = true
        val filter = IntentFilter(sentAction).apply { addDataScheme("trrn-sms") }
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(sentReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(sentReceiver, filter)
        }
    }

    /** Request codes for the sent intents; seeded so they do not repeat after a restart. */
    private var sentRequest = (System.currentTimeMillis() and 0x3fffffff).toInt()

    /** SmsManager result codes in words, for the other phone. */
    private fun smsError(code: Int): String = when (code) {
        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "الشبكة رفضت الرسالة"
        SmsManager.RESULT_ERROR_RADIO_OFF -> "الشبكة مقفولة"
        SmsManager.RESULT_ERROR_NULL_PDU -> "الرسالة فيها مشكلة"
        SmsManager.RESULT_ERROR_NO_SERVICE -> "مفيش شبكة"
        SmsManager.RESULT_ERROR_LIMIT_EXCEEDED -> "رسايل كتير ورا بعض"
        SmsManager.RESULT_ERROR_SHORT_CODE_NOT_ALLOWED,
        SmsManager.RESULT_ERROR_SHORT_CODE_NEVER_ALLOWED -> "الرقم المختصر ده مش مسموح"
        else -> "خطأ $code"
    }

    /** The SIM to send from: the chosen one, else Android's default SMS SIM, else the only SIM. */
    @SuppressLint("MissingPermission")
    private fun smsSubId(requested: Int): Int {
        if (requested >= 0) return requested
        val fallback = SubscriptionManager.getDefaultSmsSubscriptionId()
        if (fallback != SubscriptionManager.INVALID_SUBSCRIPTION_ID) return fallback
        return try {
            subscriptions.activeSubscriptionInfoList?.singleOrNull()?.subscriptionId ?: -1
        } catch (e: SecurityException) {
            -1
        }
    }

    private fun registerReceivers() {
        observeCallLog()
        observeSms()
        watchSims()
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
            if (number != null) {
                lastNumber = number
                lastNumberAt = System.currentTimeMillis()
            }
            if (callCallbacks.isNotEmpty()) {
                // The per-SIM callbacks report the state; this only supplies the number.
                val waiting = pendingRingSub
                if (state == "ringing" && number != null && waiting != null) {
                    pendingRingSub = null
                    emitCall("ringing", waiting, number)
                }
                return
            }
            if (state == "ringing" && number == null) return
            emitCall(state, subIdOf(intent), number ?: "")
        }
    }

    private val smsReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val parts = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
            if (parts.isEmpty()) return
            val from = parts[0].displayOriginatingAddress ?: ""
            val body = parts.joinToString("") { it.displayMessageBody ?: "" }
            events?.success(
                mapOf(
                    "t" to "sms",
                    "from" to from,
                    "body" to body,
                    "ts" to parts[0].timestampMillis,
                    "subId" to subIdOf(intent),
                )
            )
        }
    }

    private fun subIdOf(intent: Intent): Int =
        intent.getIntExtra(
            SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX,
            intent.getIntExtra("subscription", -1),
        )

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
        return telecom.endCall()
    }

    /** Places the call through Telecom, which works with no Trrn screen open. */
    @SuppressLint("MissingPermission")
    private fun dial(number: String, subId: Int): Boolean {
        if (number.isBlank()) return false
        val extras = Bundle()
        // Without a SIM, Android uses the default calling SIM (or asks).
        accountFor(subId)?.let { extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, it) }
        telecom.placeCall(Uri.fromParts("tel", number, null), extras)
        return true
    }

    /**
     * Sends a USSD code (such as *100#) on [subId] and answers [result] with
     * {ok, response} or {ok: false, error}. Only one-shot codes: Android has
     * no public API to answer the next step of a USSD menu.
     */
    @SuppressLint("MissingPermission")
    private fun sendUssd(code: String, subId: Int, result: MethodChannel.Result) {
        if (code.isBlank()) {
            result.success(mapOf("ok" to false, "error" to "empty"))
            return
        }
        var answered = false
        fun answer(value: Map<String, Any>) {
            if (answered) return
            answered = true
            result.success(value)
        }
        try {
            val base = getSystemService(TelephonyManager::class.java)
            val telephony = if (subId > 0) base.createForSubscriptionId(subId) else base
            telephony.sendUssdRequest(
                code,
                object : TelephonyManager.UssdResponseCallback() {
                    override fun onReceiveUssdResponse(
                        telephonyManager: TelephonyManager,
                        request: String,
                        response: CharSequence,
                    ) {
                        mainHandler.post { answer(mapOf("ok" to true, "response" to response.toString())) }
                    }

                    override fun onReceiveUssdResponseFailed(
                        telephonyManager: TelephonyManager,
                        request: String,
                        failureCode: Int,
                    ) {
                        val error = when (failureCode) {
                            TelephonyManager.USSD_RETURN_FAILURE -> "network"
                            TelephonyManager.USSD_ERROR_SERVICE_UNAVAIL -> "unavailable"
                            else -> "failed_$failureCode"
                        }
                        mainHandler.post { answer(mapOf("ok" to false, "error" to error)) }
                    }
                },
                mainHandler,
            )
            // Some networks never answer: don't leave the other phone waiting.
            mainHandler.postDelayed({ answer(mapOf("ok" to false, "error" to "timeout")) }, 60_000)
        } catch (e: Exception) {
            android.util.Log.w("Trrn", "USSD failed: $e")
            answer(mapOf("ok" to false, "error" to (e.message ?: "failed")))
        }
    }

    @Suppress("DEPRECATION")
    private fun sendSms(to: String, body: String, requestedSubId: Int, ref: String): Boolean {
        if (to.isBlank() || body.isBlank()) return false
        val subId = smsSubId(requestedSubId)
        android.util.Log.i("Trrn", "SMS send: ref=$ref subId=$subId (asked $requestedSubId) length=${body.length}")
        val sms: SmsManager = when {
            subId >= 0 && Build.VERSION.SDK_INT >= 31 ->
                getSystemService(SmsManager::class.java).createForSubscriptionId(subId)
            subId >= 0 -> SmsManager.getSmsManagerForSubscriptionId(subId)
            Build.VERSION.SDK_INT >= 31 -> getSystemService(SmsManager::class.java)
            else -> SmsManager.getDefault()
        }
        val parts = sms.divideMessage(body)
        var sent: ArrayList<android.app.PendingIntent>? = null
        if (ref.isNotEmpty()) {
            registerSentReceiver()
            pendingParts[ref] = parts.size
            sent = ArrayList(parts.indices.map { part ->
                // A distinct data URI per part keeps every PendingIntent separate.
                val intent = Intent(sentAction)
                    .setPackage(packageName)
                    .setData(Uri.parse("trrn-sms://$ref/$part"))
                    .putExtra("ref", ref)
                android.app.PendingIntent.getBroadcast(
                    this,
                    sentRequest++,
                    intent,
                    android.app.PendingIntent.FLAG_IMMUTABLE or android.app.PendingIntent.FLAG_ONE_SHOT,
                )
            })
        }
        sms.sendMultipartTextMessage(to, null, parts, sent, null)
        return true
    }

    private fun setSpeaker(on: Boolean): Boolean = setCommunicationSpeaker(this, on)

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

    /** The Wi-Fi network this phone is on, when Android tells us (needs location on some versions). */
    @Suppress("DEPRECATION")
    private fun wifiName(): String {
        return try {
            val wifi = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
            val ssid = wifi.connectionInfo?.ssid?.trim('"') ?: ""
            if (ssid == "<unknown ssid>") "" else ssid
        } catch (e: Exception) {
            ""
        }
    }

    private fun batteryLevel(): Int {
        val bm = getSystemService(Context.BATTERY_SERVICE) as BatteryManager
        return bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
    }

    private var callWifiLock: android.net.wifi.WifiManager.WifiLock? = null
    private var callWakeLock: PowerManager.WakeLock? = null

    /**
     * During a call carried over Wi-Fi: keeps Wi-Fi out of power save (low
     * latency mode on Android 10+) and the CPU awake, so call audio is not
     * held back in bursts.
     */
    @Suppress("DEPRECATION")
    private fun callNetLock(on: Boolean) {
        if (on) {
            if (callWifiLock == null) {
                val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as android.net.wifi.WifiManager
                val mode = if (Build.VERSION.SDK_INT >= 29) android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                else android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF
                callWifiLock = wifi.createWifiLock(mode, "trrn:call").apply { setReferenceCounted(false); acquire() }
            }
            if (callWakeLock == null) {
                val power = getSystemService(Context.POWER_SERVICE) as PowerManager
                callWakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "trrn:call")
                    .apply { setReferenceCounted(false); acquire(4 * 60 * 60 * 1000L) }
            }
        } else {
            callWifiLock?.let { if (it.isHeld) it.release() }
            callWifiLock = null
            callWakeLock?.let { if (it.isHeld) it.release() }
            callWakeLock = null
        }
    }
}
