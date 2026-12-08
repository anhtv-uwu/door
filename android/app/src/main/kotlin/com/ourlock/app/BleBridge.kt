package com.ourlock.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * Raw Bluetooth LE access for lib/platform/ble.dart, on Android framework APIs.
 *
 * Framing, chunking and the BLE door-lock protocol all live in Dart. This class
 * only scans, connects, enables notifications and writes one chunk at a time
 * (the Dart side waits for each call before the next). Every GATT callback
 * arrives on a binder thread and is moved to the main thread before it
 * touches any state.
 *
 * Methods on channel "ourlock/ble":
 *   state                      -> "on" | "off" | "unauthorized" | "locationOff" | "unsupported"
 *   requestPermission          -> state, or "blocked" when Android will no longer ask
 *   enable                     -> Boolean (system "turn on Bluetooth" dialog)
 *   startScan / stopScan
 *   connect {id, timeoutMs}    -> {mtu}
 *   enableNotifications {id, characteristic}
 *   write {id, characteristic, value}   (write with response)
 *   disconnect {id}
 *   knownName {id}             -> String? (name Android remembers for this address)
 * Events on "ourlock/ble/events" (maps with key "event"):
 *   scan {id, name, rssi, serviceUuids, manufacturerData}
 *   notify {id, characteristic, value}
 *   disconnected {id, reason}
 *   state {state}
 *   scanFailed {code}
 * Error codes: off, unauthorized, locationOff, unsupported, not_found,
 *   connect_failed, no_service, timeout, disconnected, gatt_error, busy.
 */
@SuppressLint("MissingPermission")
class BleBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private val SERVICE: UUID = UUID.fromString("5c3a1523-897e-45e1-b016-007107c96df6")
        private val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        private const val REQ_PERMISSIONS = 4101
        private const val REQ_ENABLE = 4102
        private const val OP_TIMEOUT_MS = 6000L
        private const val REQUESTED_MTU = 185
    }

    private val main = Handler(Looper.getMainLooper())
    private val methods = MethodChannel(messenger, "ourlock/ble")
    private val events = EventChannel(messenger, "ourlock/ble/events")
    private var sink: EventChannel.EventSink? = null
    private val manager = activity.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager?
    private val adapter: BluetoothAdapter? get() = manager?.adapter
    private var scanCallback: ScanCallback? = null
    private val seen = HashMap<String, BluetoothDevice>()
    private val links = HashMap<String, Link>()
    private var pendingPermission: MethodChannel.Result? = null
    private var pendingEnable: MethodChannel.Result? = null

    private val stateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1) == BluetoothAdapter.STATE_OFF) {
                stopScanInternal()
                for (link in links.values.toList()) link.drop("off", "Bluetooth was turned off")
            }
            emit(mapOf("event" to "state", "state" to state()))
        }
    }

    init {
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= 33) {
            activity.registerReceiver(stateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            activity.registerReceiver(stateReceiver, filter)
        }
    }

    fun dispose() {
        try { activity.unregisterReceiver(stateReceiver) } catch (_: Exception) {}
        stopScanInternal()
        for (link in links.values.toList()) link.close()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "state" -> result.success(state())
                "requestPermission" -> requestPermission(result)
                "enable" -> enable(result)
                "startScan" -> startScan(result)
                "stopScan" -> { stopScanInternal(); result.success(null) }
                "connect" -> connect(
                    call.argument<String>("id") ?: "",
                    (call.argument<Any>("timeoutMs") as? Number)?.toLong() ?: 12000L,
                    result,
                )
                "enableNotifications" -> withLink(call, result) { it.enableNotify(uuidArg(call), result) }
                "write" -> withLink(call, result) {
                    it.write(uuidArg(call), call.argument<ByteArray>("value") ?: ByteArray(0), result)
                }
                "disconnect" -> {
                    links[call.argument<String>("id")]?.close()
                    result.success(null)
                }
                "knownName" -> result.success(knownName(call.argument<String>("id") ?: ""))
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("gatt_error", e.message ?: e.javaClass.simpleName, null)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null }

    private fun emit(event: Map<String, Any?>) {
        sink?.success(event)
    }

    // ---------------------------------------------------------------- state

    private fun state(): String {
        val a = adapter ?: return "unsupported"
        if (!activity.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)) return "unsupported"
        if (!hasPermissions()) return "unauthorized"
        if (!a.isEnabled) return "off"
        if (Build.VERSION.SDK_INT < 31 && !locationEnabled()) return "locationOff"
        return "on"
    }

    private fun locationEnabled(): Boolean {
        val lm = activity.getSystemService(Context.LOCATION_SERVICE) as LocationManager? ?: return true
        return if (Build.VERSION.SDK_INT >= 28) {
            lm.isLocationEnabled
        } else {
            lm.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
        }
    }

    private fun permissions(): Array<String> =
        if (Build.VERSION.SDK_INT >= 31) {
            arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }

    private fun hasPermissions() =
        permissions().all { activity.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    private fun requestPermission(result: MethodChannel.Result) {
        if (hasPermissions()) { result.success(state()); return }
        if (pendingPermission != null) { result.error("busy", "permission request already open", null); return }
        pendingPermission = result
        activity.requestPermissions(permissions(), REQ_PERMISSIONS)
    }

    fun onPermissionResult(requestCode: Int) {
        if (requestCode != REQ_PERMISSIONS) return
        val r = pendingPermission ?: return
        pendingPermission = null
        val s = state()
        // Denied, and Android will no longer show its prompt: only Settings can fix it.
        val blocked = s == "unauthorized" &&
            permissions().none { activity.shouldShowRequestPermissionRationale(it) }
        r.success(if (blocked) "blocked" else s)
    }

    private fun enable(result: MethodChannel.Result) {
        val a = adapter
        if (a == null || !hasPermissions()) { result.success(false); return }
        if (a.isEnabled) { result.success(true); return }
        if (pendingEnable != null) { result.error("busy", "enable request already open", null); return }
        pendingEnable = result
        try {
            activity.startActivityForResult(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE), REQ_ENABLE)
        } catch (e: Exception) {
            pendingEnable = null
            result.success(false)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int) {
        if (requestCode != REQ_ENABLE) return
        val r = pendingEnable ?: return
        pendingEnable = null
        r.success(resultCode == Activity.RESULT_OK)
    }

    // ----------------------------------------------------------------- scan

    private fun startScan(result: MethodChannel.Result) {
        val s = state()
        if (s != "on") { result.error(s, "Bluetooth not ready: $s", null); return }
        val scanner = adapter?.bluetoothLeScanner
        if (scanner == null) { result.error("off", "scanner unavailable", null); return }
        stopScanInternal()
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, r: ScanResult) = report(r)
            override fun onBatchScanResults(results: MutableList<ScanResult>) {
                for (r in results) report(r)
            }
            override fun onScanFailed(errorCode: Int) {
                main.post { emit(mapOf("event" to "scanFailed", "code" to errorCode)) }
            }
        }
        scanCallback = cb
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        try {
            scanner.startScan(null, settings, cb)
            result.success(null)
        } catch (e: Exception) {
            scanCallback = null
            result.error("gatt_error", e.message ?: "startScan failed", null)
        }
    }

    private fun report(r: ScanResult) {
        val device = r.device
        val record = r.scanRecord
        val name = record?.deviceName ?: safeName(device)
        val uuids = record?.serviceUuids?.map { it.uuid.toString() } ?: emptyList()
        val mfr = record?.manufacturerSpecificData
        val data: ByteArray? = if (mfr != null && mfr.size() > 0) mfr.valueAt(0) else null
        val rssi = r.rssi
        main.post {
            seen[device.address] = device
            emit(mapOf(
                "event" to "scan", "id" to device.address, "name" to name, "rssi" to rssi,
                "serviceUuids" to uuids, "manufacturerData" to data,
            ))
        }
    }

    private fun stopScanInternal() {
        val cb = scanCallback ?: return
        scanCallback = null
        try { adapter?.bluetoothLeScanner?.stopScan(cb) } catch (_: Exception) {}
    }

    private fun safeName(d: BluetoothDevice): String? = try { d.name } catch (_: SecurityException) { null }

    private fun knownName(id: String): String? = try {
        val a = adapter
        if (a == null || !hasPermissions() || !BluetoothAdapter.checkBluetoothAddress(id)) null
        else safeName(seen[id] ?: a.getRemoteDevice(id))
    } catch (_: Exception) {
        null
    }

    // ------------------------------------------------------------- connect

    private fun connect(id: String, timeoutMs: Long, result: MethodChannel.Result) {
        val s = state()
        if (s != "on") { result.error(s, "Bluetooth not ready: $s", null); return }
        val a = adapter!!
        if (!BluetoothAdapter.checkBluetoothAddress(id)) { result.error("not_found", "invalid address $id", null); return }
        links.remove(id)?.close()
        val link = Link(id)
        links[id] = link
        link.open(seen[id] ?: a.getRemoteDevice(id), timeoutMs, result)
    }

    private inline fun withLink(call: MethodCall, result: MethodChannel.Result, body: (Link) -> Unit) {
        val link = links[call.argument<String>("id")]
        if (link == null || !link.ready) result.error("disconnected", "not connected", null) else body(link)
    }

    private fun uuidArg(call: MethodCall): UUID = UUID.fromString(call.argument<String>("characteristic"))

    /** One GATT connection. Exactly one call may be pending at a time. */
    private inner class Link(val id: String) : BluetoothGattCallback() {
        private var gatt: BluetoothGatt? = null
        private var pending: MethodChannel.Result? = null
        private var timeout: Runnable? = null
        private var stage = Stage.IDLE
        private var mtu = 23
        val ready get() = stage == Stage.READY

        fun open(device: BluetoothDevice, timeoutMs: Long, result: MethodChannel.Result) {
            begin(result, timeoutMs)
            stage = Stage.CONNECTING
            gatt = device.connectGatt(activity, false, this, BluetoothDevice.TRANSPORT_LE)
            if (gatt == null) drop("connect_failed", "connectGatt returned null")
        }

        fun enableNotify(uuid: UUID, result: MethodChannel.Result) {
            val g = gatt
            val c = characteristic(uuid)
            if (g == null || c == null) { result.error("no_service", "characteristic $uuid missing", null); return }
            if (pending != null) { result.error("busy", "operation in progress", null); return }
            if (!g.setCharacteristicNotification(c, true)) {
                result.error("gatt_error", "setCharacteristicNotification failed", null); return
            }
            val d = c.getDescriptor(CCCD)
            if (d == null) { result.error("no_service", "notification descriptor missing", null); return }
            begin(result, OP_TIMEOUT_MS)
            val ok = if (Build.VERSION.SDK_INT >= 33) {
                g.writeDescriptor(d, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothStatusCodes.SUCCESS
            } else {
                legacyEnableNotify(g, d)
            }
            if (!ok) finish { it.error("gatt_error", "writeDescriptor rejected", null) }
        }

        fun write(uuid: UUID, value: ByteArray, result: MethodChannel.Result) {
            val g = gatt
            val c = characteristic(uuid)
            if (g == null || c == null) { result.error("no_service", "characteristic $uuid missing", null); return }
            if (pending != null) { result.error("busy", "operation in progress", null); return }
            begin(result, OP_TIMEOUT_MS)
            val ok = if (Build.VERSION.SDK_INT >= 33) {
                g.writeCharacteristic(c, value, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                    BluetoothStatusCodes.SUCCESS
            } else {
                legacyWrite(g, c, value)
            }
            if (!ok) finish { it.error("gatt_error", "writeCharacteristic rejected", null) }
        }

        // Android 8–12 versions of the two calls above.
        @Suppress("DEPRECATION")
        private fun legacyEnableNotify(g: BluetoothGatt, d: BluetoothGattDescriptor): Boolean {
            d.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            return g.writeDescriptor(d)
        }

        @Suppress("DEPRECATION")
        private fun legacyWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray): Boolean {
            c.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            c.value = value
            return g.writeCharacteristic(c)
        }

        fun close() {
            if (stage == Stage.CLOSED) return
            stage = Stage.CLOSED
            finish { it.error("disconnected", "closed", null) }
            release()
        }

        /** Fails the pending call, tears the link down and tells Dart. */
        fun drop(code: String, message: String) {
            if (stage == Stage.CLOSED) return
            stage = Stage.CLOSED
            finish { it.error(code, message, null) }
            release()
            emit(mapOf("event" to "disconnected", "id" to id, "reason" to code))
        }

        private fun characteristic(uuid: UUID): BluetoothGattCharacteristic? =
            gatt?.getService(SERVICE)?.getCharacteristic(uuid)

        private fun begin(result: MethodChannel.Result, ms: Long) {
            pending = result
            val t = Runnable {
                timeout = null
                if (stage != Stage.READY) drop("timeout", "connection timed out")
                else finish { it.error("timeout", "operation timed out", null) }
            }
            timeout = t
            main.postDelayed(t, ms)
        }

        /** Completes the pending call exactly once. */
        private fun finish(block: (MethodChannel.Result) -> Unit) {
            timeout?.let { main.removeCallbacks(it) }
            timeout = null
            val r = pending ?: return
            pending = null
            block(r)
        }

        private fun release() {
            if (links[id] === this) links.remove(id)
            val g = gatt ?: return
            gatt = null
            try { g.disconnect() } catch (_: Exception) {}
            // Disconnect first, pause briefly, then close the GATT handle.
            main.postDelayed({ try { g.close() } catch (_: Exception) {} }, 250)
        }

        private fun discover(g: BluetoothGatt) {
            stage = Stage.DISCOVERING
            if (!g.discoverServices()) drop("connect_failed", "discoverServices failed")
        }

        // GATT callbacks run on a binder thread: hop to main before touching state.

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            main.post {
                if (g !== gatt) return@post
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    if (stage != Stage.CONNECTING) return@post
                    stage = Stage.MTU
                    g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                    if (!g.requestMtu(REQUESTED_MTU)) discover(g)
                } else {
                    drop(if (stage == Stage.READY) "disconnected" else "connect_failed", "GATT status $status")
                }
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            main.post {
                if (g !== gatt) return@post
                if (status == BluetoothGatt.GATT_SUCCESS) this.mtu = mtu
                if (stage == Stage.MTU) discover(g)
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            main.post {
                if (g !== gatt || stage != Stage.DISCOVERING) return@post
                if (status != BluetoothGatt.GATT_SUCCESS || g.getService(SERVICE) == null) {
                    drop("no_service", "BLE door-lock service not found (status $status)")
                } else {
                    stage = Stage.READY
                    val m = mtu
                    finish { it.success(mapOf("mtu" to m)) }
                }
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            main.post {
                if (g !== gatt) return@post
                finish {
                    if (status == BluetoothGatt.GATT_SUCCESS) it.success(null)
                    else it.error("gatt_error", "descriptor write status $status", null)
                }
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) {
            main.post {
                if (g !== gatt) return@post
                finish {
                    if (status == BluetoothGatt.GATT_SUCCESS) it.success(null)
                    else it.error("gatt_error", "write status $status", null)
                }
            }
        }

        // Android 12 and lower. On 13+ the overload below is called instead.
        @Deprecated("Replaced by the value overload on Android 13")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
            val value = c.value ?: return
            deliver(g, c.uuid, value.copyOf())
        }

        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) {
            deliver(g, c.uuid, value.copyOf())
        }

        private fun deliver(g: BluetoothGatt, uuid: UUID, value: ByteArray) {
            main.post {
                if (g !== gatt) return@post
                emit(mapOf("event" to "notify", "id" to id, "characteristic" to uuid.toString(), "value" to value))
            }
        }
    }

    private enum class Stage { IDLE, CONNECTING, MTU, DISCOVERING, READY, CLOSED }
}
