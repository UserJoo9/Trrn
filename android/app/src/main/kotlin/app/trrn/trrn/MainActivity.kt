package app.trrn.trrn

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

/**
 * Only shows the UI. The Flutter engine (and the host/client link running in it)
 * belongs to [TrrnApplication], so closing this screen does not stop it.
 */
class MainActivity : FlutterActivity() {
    companion object {
        var onOpenMessages: ((String) -> Unit)? = null
        var pendingOpenAddress: String? = null
        private var currentActivity: MainActivity? = null

        fun setCallWindowFlags(on: Boolean) {
            currentActivity?.runOnUiThread {
                currentActivity?.applyCallFlags(on)
            }
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(TrrnApplication.ENGINE_ID)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        currentActivity = this
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    override fun onDestroy() {
        if (currentActivity === this) currentActivity = null
        super.onDestroy()
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null) return
        if (intent.getBooleanExtra(TrrnClientService.EXTRA_INCOMING_CALL, false)) {
            applyCallFlags(true)
        }
        if (intent.getBooleanExtra(TrrnClientService.EXTRA_OPEN_MESSAGES, false)) {
            val address = intent.getStringExtra(TrrnClientService.EXTRA_OPEN_ADDRESS) ?: ""
            pendingOpenAddress = address
            onOpenMessages?.invoke(address)
        }
    }

    @Suppress("DEPRECATION")
    private fun applyCallFlags(on: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(on)
            setTurnScreenOn(on)
        } else if (on) {
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        } else {
            window.clearFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }
        if (on) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }
}
