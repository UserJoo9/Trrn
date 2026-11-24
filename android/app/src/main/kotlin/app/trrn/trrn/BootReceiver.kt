package app.trrn.trrn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Starts the host again after a reboot if this phone is the SIM phone. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        // Written by Dart's shared_preferences.
        val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        if (prefs.getString("flutter.role", null) == "host") TrrnHostService.start(context)
    }
}
