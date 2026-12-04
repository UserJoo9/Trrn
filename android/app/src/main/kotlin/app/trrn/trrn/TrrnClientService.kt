package app.trrn.trrn

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.IBinder
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Keeps the carried Android phone's Trrn process (and its WebSocket link)
 * running in the background, rings on incoming calls, and posts SMS alerts.
 */
class TrrnClientService : Service() {
    companion object {
        private const val STATUS_CHANNEL = "trrn_client"
        private const val CALL_CHANNEL = "trrn_client_call"
        private const val SMS_CHANNEL = "trrn_client_sms"

        private const val STATUS_NOTIFICATION_ID = 2
        private const val CALL_NOTIFICATION_ID = 3
        private const val SMS_NOTIFICATION_BASE_ID = 100

        private const val ACTION_STATUS = "app.trrn.trrn.client.STATUS"
        private const val ACTION_ANSWER = "app.trrn.trrn.client.ANSWER"
        private const val ACTION_DECLINE = "app.trrn.trrn.client.DECLINE"
        private const val ACTION_HANGUP = "app.trrn.trrn.client.HANGUP"

        const val EXTRA_INCOMING_CALL = "trrn_incoming_call"
        const val EXTRA_OPEN_MESSAGES = "trrn_open_messages"
        const val EXTRA_OPEN_ADDRESS = "trrn_open_address"

        var onCallAction: ((String) -> Unit)? = null

        @Volatile private var connected = false
        @Volatile private var hostName = ""
        @Volatile private var inCall = false

        private var ringtone: Ringtone? = null
        private var vibrator: Vibrator? = null
        private var smsSeq = 0

        fun start(context: Context): Boolean {
            return try {
                context.startForegroundService(
                    Intent(context, TrrnClientService::class.java).setAction(ACTION_STATUS)
                )
                true
            } catch (_: Exception) {
                false
            }
        }

        fun stop(context: Context) {
            stopRinging()
            val nm = context.getSystemService(NotificationManager::class.java)
            nm.cancel(CALL_NOTIFICATION_ID)
            connected = false
            hostName = ""
            inCall = false
            context.stopService(Intent(context, TrrnClientService::class.java))
        }

        fun updateStatus(context: Context, isConnected: Boolean, host: String, isInCall: Boolean) {
            connected = isConnected
            hostName = host
            inCall = isInCall
            start(context)
        }

        fun showIncomingCall(context: Context, number: String, name: String, sim: String) {
            ensureChannels(context)
            inCall = true
            start(context)
            startRinging(context)

            val nm = context.getSystemService(NotificationManager::class.java)
            val display = name.ifBlank { number.ifBlank { "رقم مجهول" } }
            val subtitle = buildString {
                append("مكالمة جاية")
                if (number.isNotBlank() && number != display) append(" · $number")
                if (sim.isNotBlank()) append(" · الخط $sim")
            }

            val fullScreen = PendingIntent.getActivity(
                context,
                10,
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    .putExtra(EXTRA_INCOMING_CALL, true),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val answerIntent = PendingIntent.getService(
                context,
                11,
                Intent(context, TrrnClientService::class.java).setAction(ACTION_ANSWER),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val declineIntent = PendingIntent.getService(
                context,
                12,
                Intent(context, TrrnClientService::class.java).setAction(ACTION_DECLINE),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val builder = Notification.Builder(context, CALL_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setCategory(Notification.CATEGORY_CALL)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setOngoing(true)
                .setAutoCancel(false)
                .setContentIntent(fullScreen)
                .setFullScreenIntent(fullScreen, true)

            if (Build.VERSION.SDK_INT >= 31) {
                val caller = Person.Builder().setName(display).setImportant(true).build()
                builder.setStyle(Notification.CallStyle.forIncomingCall(caller, declineIntent, answerIntent))
                builder.setContentTitle(display)
                builder.setContentText(subtitle)
            } else {
                builder.setContentTitle(display)
                builder.setContentText(subtitle)
                builder.addAction(
                    Notification.Action.Builder(null, "رفض", declineIntent).build()
                )
                builder.addAction(
                    Notification.Action.Builder(null, "رد", answerIntent).build()
                )
            }
            nm.notify(CALL_NOTIFICATION_ID, builder.build())
        }

        fun showActiveCall(context: Context, number: String, name: String, sim: String) {
            ensureChannels(context)
            stopRinging()
            inCall = true
            start(context)

            val nm = context.getSystemService(NotificationManager::class.java)
            val display = name.ifBlank { number.ifBlank { "مكالمة شغالة" } }
            val subtitle = buildString {
                append("مكالمة شغالة")
                if (sim.isNotBlank()) append(" · الخط $sim")
            }

            val openIntent = PendingIntent.getActivity(
                context,
                13,
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val hangupIntent = PendingIntent.getService(
                context,
                14,
                Intent(context, TrrnClientService::class.java).setAction(ACTION_HANGUP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val builder = Notification.Builder(context, CALL_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setCategory(Notification.CATEGORY_CALL)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setOngoing(true)
                .setContentIntent(openIntent)

            if (Build.VERSION.SDK_INT >= 31) {
                val caller = Person.Builder().setName(display).setImportant(true).build()
                builder.setStyle(Notification.CallStyle.forOngoingCall(caller, hangupIntent))
                builder.setContentTitle(display)
                builder.setContentText(subtitle)
            } else {
                builder.setContentTitle(display)
                builder.setContentText(subtitle)
                builder.addAction(
                    Notification.Action.Builder(null, "قفل", hangupIntent).build()
                )
            }
            nm.notify(CALL_NOTIFICATION_ID, builder.build())
        }

        fun endCall(context: Context) {
            stopRinging()
            inCall = false
            context.getSystemService(NotificationManager::class.java).cancel(CALL_NOTIFICATION_ID)
            start(context)
        }

        fun showSmsNotification(context: Context, address: String, displayName: String, body: String) {
            if (Build.VERSION.SDK_INT >= 33 &&
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }
            ensureChannels(context)
            val title = displayName.ifBlank { address.ifBlank { "رسالة جديدة" } }
            val open = PendingIntent.getActivity(
                context,
                20 + (smsSeq and 0x3F),
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    .putExtra(EXTRA_OPEN_MESSAGES, true)
                    .putExtra(EXTRA_OPEN_ADDRESS, address),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = Notification.Builder(context, SMS_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setAutoCancel(true)
                .setContentIntent(open)
                .build()
            val id = SMS_NOTIFICATION_BASE_ID + (smsSeq++ % 20)
            context.getSystemService(NotificationManager::class.java).notify(id, notification)
        }

        private fun ensureChannels(context: Context) {
            val nm = context.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(STATUS_CHANNEL, "حالة الاتصال", NotificationManager.IMPORTANCE_LOW)
            )
            nm.createNotificationChannel(
                NotificationChannel(CALL_CHANNEL, "المكالمات الواردة", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "تنبيهات المكالمات المحوّلة من تليفون الخط"
                    // Ringing is played explicitly via RingtoneManager so we can stop it cleanly on answer/end.
                    setSound(null, null)
                }
            )
            nm.createNotificationChannel(
                NotificationChannel(SMS_CHANNEL, "الرسائل", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "تنبيهات الرسايل الواردة من تليفون الخط"
                }
            )
        }

        private fun startRinging(context: Context) {
            stopRinging()
            try {
                val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                val r = RingtoneManager.getRingtone(context, uri)
                if (r != null) {
                    r.audioAttributes = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                    if (Build.VERSION.SDK_INT >= 28) r.isLooping = true
                    r.play()
                    ringtone = r
                }
            } catch (_: Exception) {}

            try {
                val vib = if (Build.VERSION.SDK_INT >= 31) {
                    context.getSystemService(VibratorManager::class.java)?.defaultVibrator
                } else {
                    @Suppress("DEPRECATION")
                    context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
                }
                if (vib != null && vib.hasVibrator()) {
                    vib.vibrate(VibrationEffect.createWaveform(longArrayOf(0, 600, 800), 0))
                    vibrator = vib
                }
            } catch (_: Exception) {}
        }

        private fun stopRinging() {
            try { ringtone?.stop() } catch (_: Exception) {}
            ringtone = null
            try { vibrator?.cancel() } catch (_: Exception) {}
            vibrator = null
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannels(this)
        when (intent?.action) {
            ACTION_ANSWER -> {
                stopRinging()
                onCallAction?.invoke("answer")
                startActivity(
                    Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                        .putExtra(EXTRA_INCOMING_CALL, true)
                )
            }
            ACTION_DECLINE -> {
                stopRinging()
                onCallAction?.invoke("end")
                getSystemService(NotificationManager::class.java).cancel(CALL_NOTIFICATION_ID)
            }
            ACTION_HANGUP -> {
                onCallAction?.invoke("end")
                getSystemService(NotificationManager::class.java).cancel(CALL_NOTIFICATION_ID)
            }
        }

        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val title = when {
            connected && hostName.isNotBlank() -> "Trrn متصل بـ $hostName"
            connected -> "Trrn متصل بتليفون الخط"
            else -> "Trrn مستني تليفون الخط"
        }
        val notification = Notification.Builder(this, STATUS_CHANNEL)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentIntent(open)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= 34) {
            val hasMic = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            val types = if (inCall && hasMic) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            } else {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            }
            startForeground(STATUS_NOTIFICATION_ID, notification, types)
        } else {
            startForeground(STATUS_NOTIFICATION_ID, notification)
        }
        return START_STICKY
    }

    override fun onDestroy() {
        stopRinging()
        super.onDestroy()
    }
}
