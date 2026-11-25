package app.trrn.trrn

import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.SystemClock
import android.provider.ContactsContract
import android.view.Gravity
import android.view.WindowManager
import android.widget.Chronometer
import android.widget.LinearLayout
import android.widget.TextView

/**
 * Shown on the SIM phone during a call that runs on the other phone: a black,
 * very dim screen over the lock screen saying where the call is, with the
 * contact and a timer, instead of the phone app's own call screen.
 *
 * Started through Shizuku/root (`am start`) for those audio methods, or by
 * Trrn itself for board calls (CallAudioBridge.callScreen, which needs
 * "display over other apps" to open it from the background); closed by
 * CallAudioBridge when the call ends, the link drops or Trrn stops.
 */
class CallOverlayActivity : Activity() {
    companion object {
        @Volatile var current: CallOverlayActivity? = null
            private set

        fun close() {
            current?.let { it.runOnUiThread { it.finish() } }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        current = this
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        window.attributes = window.attributes.apply { screenBrightness = 0.01f }
        window.decorView.setBackgroundColor(Color.BLACK)

        val number = intent.getStringExtra("number").orEmpty()
        val started = intent.getLongExtra("started", System.currentTimeMillis())
        val dim = Color.argb(150, 255, 255, 255)

        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.BLACK)
            layoutDirection = android.view.View.LAYOUT_DIRECTION_RTL
        }
        layout.addView(TextView(this).apply {
            text = contactName(number) ?: number
            textSize = 30f
            setTextColor(dim)
            gravity = Gravity.CENTER
        })
        layout.addView(Chronometer(this).apply {
            base = SystemClock.elapsedRealtime() - (System.currentTimeMillis() - started)
            textSize = 20f
            setTextColor(dim)
            gravity = Gravity.CENTER
            setPadding(0, 16, 0, 48)
            start()
        })
        layout.addView(TextView(this).apply {
            text = "المكالمة شغالة على جهازك التاني · Trrn"
            textSize = 16f
            setTextColor(Color.argb(110, 255, 255, 255))
            gravity = Gravity.CENTER
        })
        setContentView(layout)
    }

    override fun onDestroy() {
        if (current === this) current = null
        super.onDestroy()
    }

    private fun contactName(number: String): String? {
        if (number.isBlank()) return null
        return try {
            contentResolver.query(
                Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number)),
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (e: Exception) {
            null
        }
    }
}
