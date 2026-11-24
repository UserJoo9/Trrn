package app.trrn.trrn

import android.telecom.Call
import android.telecom.CallAudioState
import android.telecom.InCallService
import android.telecom.VideoProfile
import android.util.Log

/**
 * Telecom binds this as a *companion* in-call service (not the phone app):
 * Trrn is registered with `cmd telecom add-or-remove-call-companion-app`,
 * run once through Shizuku or root. That gives Trrn the real Call objects,
 * so the other phone can send keypad tones, mute the microphone and hold,
 * while the phone's own dialer keeps showing the call.
 */
class TrrnInCallService : InCallService() {
    companion object {
        private const val TAG = "TrrnInCall"

        @Volatile var instance: TrrnInCallService? = null
            private set

        /** Called with (muted, held) when either changes. */
        var onStateChanged: ((Boolean, Boolean) -> Unit)? = null

        val bound: Boolean get() = instance != null
    }

    private val callback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) = notifyState()
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        Log.i(TAG, "bound as call companion")
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onCallAdded(call: Call) {
        call.registerCallback(callback)
        Log.i(TAG, "call added, state=${call.details.state}")
        notifyState()
    }

    override fun onCallRemoved(call: Call) {
        call.unregisterCallback(callback)
        notifyState()
    }

    override fun onCallAudioStateChanged(audioState: CallAudioState?) = notifyState()

    /** The call being talked on (or the one on hold, or ringing). */
    private val current: Call?
        get() = calls.firstOrNull { it.details.state == Call.STATE_ACTIVE }
            ?: calls.firstOrNull { it.details.state == Call.STATE_HOLDING }
            ?: calls.firstOrNull()

    val muted: Boolean get() = callAudioState?.isMuted == true
    val held: Boolean get() = current?.details?.state == Call.STATE_HOLDING
    val canHold: Boolean
        get() = current?.details?.can(Call.Details.CAPABILITY_HOLD) == true

    private fun notifyState() {
        onStateChanged?.invoke(muted, held)
    }

    fun dtmf(digit: Char): Boolean {
        val call = current ?: return false
        call.playDtmfTone(digit)
        call.stopDtmfTone()
        Log.i(TAG, "DTMF $digit")
        return true
    }

    fun mute(on: Boolean): Boolean {
        setMuted(on)
        return true
    }

    fun hold(on: Boolean): Boolean {
        val call = current ?: return false
        if (on) call.hold() else call.unhold()
        return true
    }

    private var routeBefore = -1

    /**
     * Takes the call's sound off this phone's earpiece and speaker by moving
     * it to the "streaming" route (Android 14+), the route Telecom uses when a
     * call's audio is carried to another device. Logs what Telecom did.
     */
    fun silenceLocally() {
        if (android.os.Build.VERSION.SDK_INT < 34) return
        routeBefore = callAudioState?.route ?: -1
        setAudioRoute(CallAudioState.ROUTE_STREAMING)
        android.os.Handler(mainLooper).postDelayed({
            Log.i(TAG, "route after streaming request: ${callAudioState?.route} (was $routeBefore)")
        }, 1000)
    }

    fun restoreLocally() {
        if (routeBefore > 0 && routeBefore != CallAudioState.ROUTE_STREAMING) setAudioRoute(routeBefore)
        routeBefore = -1
    }

    fun answer(): Boolean {
        val call = calls.firstOrNull { it.details.state == Call.STATE_RINGING } ?: return false
        call.answer(VideoProfile.STATE_AUDIO_ONLY)
        return true
    }

    fun end(): Boolean {
        val call = current ?: return false
        if (call.details.state == Call.STATE_RINGING) call.reject(false, null) else call.disconnect()
        return true
    }
}
