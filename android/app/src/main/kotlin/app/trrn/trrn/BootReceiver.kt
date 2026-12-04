package app.trrn.trrn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Starts the host or paired client service again after a reboot. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        // Written by Dart's shared_preferences.
        val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        when (prefs.getString("flutter.role", null)) {
            "host" -> TrrnHostService.start(context)
            "client" -> {
                if (prefs.contains("flutter.client_address") && prefs.contains("flutter.client_pin")) {
                    TrrnClientService.start(context)
                }
            }
        }
    }
}
