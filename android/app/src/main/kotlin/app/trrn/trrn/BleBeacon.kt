package app.trrn.trrn

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import android.util.Log
import java.security.MessageDigest
import java.util.UUID

/**
 * Bluetooth LE wake channel for the carried iPhone. iOS suspends Trrn in
 * the background, which drops the Wi-Fi link; it does keep (and restore) a
 * Bluetooth LE connection to a peripheral. So the SIM phone advertises a
 * Trrn service and notifies the iPhone over it when something happens:
 *  - "1|<number>"        a call is ringing
 *  - "2|<from>|<text>"   an SMS arrived
 *  - "3|"                the call ended
 * The iPhone can also write "A" (answer) or "E" (end/decline).
 * Audio and data still go over Wi-Fi; this only wakes the iPhone.
 *
 * The advertisement carries 4 bytes of SHA-256(pairing code), so only the
 * paired iPhone reacts.
 */
class BleBeacon(
    private val context: Context,
    private val onCommand: (String) -> Unit,
    /** Whether an iPhone is subscribed over Bluetooth right now. */
    private val onLink: (Boolean) -> Unit,
) {
    companion object {
        private const val TAG = "TrrnBle"
        val SERVICE: UUID = UUID.fromString("6f1d0001-6a4e-4c5a-9b1e-7472726e0001")
        val EVENT: UUID = UUID.fromString("6f1d0002-6a4e-4c5a-9b1e-7472726e0001")
        val COMMAND: UUID = UUID.fromString("6f1d0003-6a4e-4c5a-9b1e-7472726e0001")
        private val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        fun tag(pin: String): ByteArray =
            MessageDigest.getInstance("SHA-256").digest(pin.toByteArray()).copyOf(4)
    }

    private val manager = context.getSystemService(BluetoothManager::class.java)
    private var server: BluetoothGattServer? = null
    private var event: BluetoothGattCharacteristic? = null
    private val subscribed = mutableSetOf<BluetoothDevice>()
    private val mtu = mutableMapOf<String, Int>()
    private var advertising = false

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            Log.i(TAG, "advertising")
        }

        override fun onStartFailure(errorCode: Int) {
            advertising = false
            Log.w(TAG, "advertising failed: $errorCode")
        }
    }

    private fun allowed(): Boolean {
        if (Build.VERSION.SDK_INT < 31) return true
        return listOf(Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT)
            .all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    }

    private var pin: String? = null
    private var watching = false

    /** Starts again by itself when Bluetooth is turned on later. */
    private fun watchAdapter() {
        if (watching) return
        watching = true
        val receiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(c: Context, intent: android.content.Intent) {
                val state = intent.getIntExtra(android.bluetooth.BluetoothAdapter.EXTRA_STATE, -1)
                if (state == android.bluetooth.BluetoothAdapter.STATE_ON) pin?.let { start(it) }
                if (state == android.bluetooth.BluetoothAdapter.STATE_OFF) stop()
            }
        }
        val filter = android.content.IntentFilter(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @SuppressLint("UnspecifiedRegisterReceiverFlag")
            val ignored = context.registerReceiver(receiver, filter)
        }
    }

    @SuppressLint("MissingPermission")
    fun start(pin: String): Boolean {
        this.pin = pin
        watchAdapter()
        stop()
        val adapter = manager?.adapter ?: return false
        if (!adapter.isEnabled || !allowed()) {
            Log.w(TAG, "bluetooth off or not allowed")
            return false
        }
        val gatt = manager.openGattServer(context, callback) ?: return false
        val service = BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val ev = BluetoothGattCharacteristic(
            EVENT,
            BluetoothGattCharacteristic.PROPERTY_READ or BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ,
        )
        ev.addDescriptor(
            BluetoothGattDescriptor(
                CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            )
        )
        val cmd = BluetoothGattCharacteristic(
            COMMAND,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        service.addCharacteristic(ev)
        service.addCharacteristic(cmd)
        gatt.addService(service)
        server = gatt
        event = ev

        val advertiser = adapter.bluetoothLeAdvertiser ?: return false
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .build()
        val data = AdvertiseData.Builder().addServiceUuid(ParcelUuid(SERVICE)).build()
        val response = AdvertiseData.Builder().addServiceData(ParcelUuid(SERVICE), tag(pin)).build()
        advertiser.startAdvertising(settings, data, response, advertiseCallback)
        advertising = true
        return true
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        if (advertising) {
            try {
                manager?.adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback)
            } catch (_: Exception) {
            }
            advertising = false
        }
        try {
            server?.close()
        } catch (_: Exception) {
        }
        server = null
        event = null
        subscribed.clear()
        onLink(false)
    }

    /** Sends an event to every subscribed iPhone. */
    @SuppressLint("MissingPermission")
    fun notify(payload: String) {
        val gatt = server ?: return
        val ev = event ?: return
        for (device in subscribed.toList()) {
            val max = (mtu[device.address] ?: 23) - 3
            val bytes = payload.toByteArray().let { if (it.size > max) it.copyOf(max) else it }
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.notifyCharacteristicChanged(device, ev, false, bytes)
                } else {
                    @Suppress("DEPRECATION")
                    ev.value = bytes
                    @Suppress("DEPRECATION")
                    gatt.notifyCharacteristicChanged(device, ev, false)
                }
                Log.i(TAG, "notified ${device.address}: ${payload.take(12)}")
            } catch (e: Exception) {
                Log.w(TAG, "notify failed: $e")
            }
        }
    }

    private val callback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            Log.i(TAG, "iPhone ${device.address} state $newState")
            if (newState == android.bluetooth.BluetoothProfile.STATE_DISCONNECTED) {
                subscribed.remove(device)
                mtu.remove(device.address)
                onLink(subscribed.isNotEmpty())
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            this@BleBeacon.mtu[device.address] = mtu
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic,
        ) {
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, ByteArray(0))
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (descriptor.uuid == CCCD) {
                if (value != null && value.isNotEmpty() && value[0].toInt() != 0) subscribed.add(device)
                else subscribed.remove(device)
                Log.i(TAG, "iPhone ${device.address} subscribed=${subscribed.contains(device)}")
                onLink(subscribed.isNotEmpty())
            }
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (characteristic.uuid == COMMAND && value != null) {
                val command = String(value)
                Log.i(TAG, "command $command")
                onCommand(command)
            }
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }
    }
}
