package app.trrn.trrn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Keeps the SIM phone's Trrn process (and the Dart server inside the
 * Application's Flutter engine) running while the app is closed.
 */
class TrrnHostService : Service() {
    companion object {
        private const val CHANNEL_ID = "trrn_host"
        private const val NOTIFICATION_ID = 1

        fun start(context: Context): Boolean {
            return try {
                context.startForegroundService(Intent(context, TrrnHostService::class.java))
                true
            } catch (e: Exception) {
                // Android can refuse to start it from the background.
                false
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, TrrnHostService::class.java))
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Trrn شغال", NotificationManager.IMPORTANCE_LOW)
        )
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Trrn شغال: مستني التليفون التاني")
            .setContentIntent(open)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        // If Android kills the process, restarting the service recreates the
        // Application, which starts the engine and the Dart server again.
        return START_STICKY
    }
}
