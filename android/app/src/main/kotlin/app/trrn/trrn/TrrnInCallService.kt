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

        /**
         * The ringing call's number, from Telecom. Android 12+ often sends the
         * phone-state broadcast without the number, so this is the reliable
         * source when Trrn is the call companion.
         */
        var onIncomingNumber: ((String) -> Unit)? = null
    }

    private val callback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) = notifyState()

        // Capabilities such as hold usually arrive after the call connects.
        override fun onDetailsChanged(call: Call, details: Call.Details) {
            reportNumber(call)
            notifyState()
        }
    }

    private fun reportNumber(call: Call) {
        if (call.details.state != Call.STATE_RINGING) return
        val number = call.details.handle?.schemeSpecificPart ?: return
        if (number.isNotEmpty()) onIncomingNumber?.invoke(number)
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
        reportNumber(call)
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

    /**
     * Where the call is, from Telecom: dialing (until the other side answers),
     * ringing (incoming), active, holding, ending, or "" without a call. The
     * other phone starts its timer only at active.
     */
    @Suppress("DEPRECATION")
    val phase: String
        get() = when (current?.state) {
            null -> ""
            Call.STATE_NEW, Call.STATE_DIALING, Call.STATE_CONNECTING,
            Call.STATE_SELECT_PHONE_ACCOUNT, Call.STATE_PULLING_CALL -> "dialing"
            Call.STATE_RINGING -> "ringing"
            Call.STATE_ACTIVE -> "active"
            Call.STATE_HOLDING -> "holding"
            else -> "ending"
        }

    private var lastState: List<Any>? = null

    private fun notifyState() {
        val state = listOf(muted, held, canHold, phase)
        if (state == lastState) return
        lastState = state
        Log.i(TAG, "muted=$muted held=$held canHold=$canHold phase=$phase")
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

    /**
     * Sends the call's audio to the Bluetooth hands-free device (the Trrn
     * board) or back to the earpiece.
     */
    fun route(bluetooth: Boolean): Boolean {
        val state = callAudioState ?: return false
        if (bluetooth) {
            if (state.supportedRouteMask and CallAudioState.ROUTE_BLUETOOTH == 0) {
                Log.w(TAG, "no Bluetooth route for this call")
                return false
            }
            setAudioRoute(CallAudioState.ROUTE_BLUETOOTH)
        } else if (state.route == CallAudioState.ROUTE_BLUETOOTH) {
            setAudioRoute(CallAudioState.ROUTE_EARPIECE)
        }
        Log.i(TAG, "route bluetooth=$bluetooth (was ${state.route})")
        return true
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
