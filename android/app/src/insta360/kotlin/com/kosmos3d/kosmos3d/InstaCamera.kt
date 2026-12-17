package com.kosmos3d.kosmos3d

import android.app.Activity
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import com.arashivision.inskmp.insble.data.BleDeviceCore
import com.arashivision.sdk.camera.InstaCameraSDK
import com.arashivision.sdk.camera.api.CameraDevice
import com.arashivision.sdk.camera.api.param.CameraParam
import com.arashivision.sdk.camera.api.param.listener.CaptureStatusListener
import com.arashivision.sdk.camera.api.param.listener.DisconnectListener
import com.arashivision.sdk.camera.core.callback.BleScanCallback
import com.arashivision.sdk.camera.core.model.ConnectType
import com.arashivision.sdk.camera.core.model.FunctionMode
import com.arashivision.sdk.camera.core.model.capture.CameraCaptureStatus
import com.arashivision.sdk.camera.core.model.option.StorageData
import com.arashivision.sdk.camera.core.model.option.WiFiData
import com.arashivision.sdk.camera.core.model.photography.Exposure
import com.arashivision.sdk.camera.core.model.photography.RawType
import com.arashivision.sdk.camera.core.model.photography.RecordResolution
import com.arashivision.sdk.common.log.LogLevel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.coroutines.resume
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * One Insta360 camera through the official SDK. Capture runs over Bluetooth
 * only, so the phone stays free for the GoPros; the camera's Wi-Fi is joined
 * only to copy files. Dart side: lib/services/insta360_service.dart.
 */
class InstaCamera(private val activity: Activity, private val channel: MethodChannel) {
    private class Failure(message: String) : Exception(message)

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val network = activity.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val found = linkedMapOf<String, BleDeviceCore>()
    private var camera: CameraDevice? = null
    private var address: String? = null
    private var wifi: ConnectivityManager.NetworkCallback? = null
    private var copy: Job? = null
    private var mode = FunctionMode.VIDEO_NORMAL

    private val onGone = object : DisconnectListener {
        override fun onDisconnect(throwable: Throwable?) {
            scope.launch {
                drop()
                channel.invokeMethod("disconnected", throwable?.message)
            }
        }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            // The SDK ships 64-bit libraries only.
            if (call.method == "available") {
                result.success("arm64-v8a" in Build.SUPPORTED_ABIS)
                return@setMethodCallHandler
            }
            scope.launch {
                try {
                    sdk
                    result.success(handle(call))
                } catch (e: Throwable) {
                    result.error("INSTA360", e.message ?: e.javaClass.simpleName, null)
                }
            }
        }
    }

    /** The SDK needs the app before anything else; only when an Insta360 is used. */
    private val sdk by lazy {
        InstaCameraSDK.init(activity.application) {
            cacheDir = activity.externalCacheDir?.absolutePath
            logLevel = LogLevel.ERROR // lower levels log the camera's Wi-Fi password
        }
    }

    private suspend fun handle(call: MethodCall): Any? = when (call.method) {
        "scan" -> scan()
        "connect" -> connect(call.argument<String>("id")!!)
        "disconnect" -> { drop(); true }
        "status" -> status()
        "configure" -> configure(call.argument<String>("mode")!!, call.argument<Double>("interval"))
        "ready" -> ready()
        "start" -> start()
        "stop" -> stop()
        "params" -> params()
        "setParam" -> setParam(call.argument<String>("name")!!, call.argument<String>("value")!!)
        "powerOff" -> powerOff()
        "openFiles" -> openFiles()
        "download" -> download(call.argument<String>("url")!!, call.argument<String>("path")!!)
        "stopDownload" -> { copy?.cancel(); true }
        "closeFiles" -> { closeFiles(); true }
        else -> throw Failure("Unknown command ${call.method}")
    }

    fun close() {
        drop()
        scope.cancel()
    }

    private fun current() = camera?.takeIf { it.isConnected() } ?: throw Failure("Insta360 is not connected")

    private fun use(device: CameraDevice) {
        camera = device
        device.registerDisconnectListener(onGone)
    }

    private fun drop() {
        camera?.let {
            it.unregisterDisconnectListener(onGone)
            runCatching { it.release() }
        }
        camera = null
        leaveWifi()
    }

    // ------------------------------------------------------------ connection

    private suspend fun scan(): List<Map<String, String>> {
        val scanner = CameraDevice.get(ConnectType.BLE)
        val done = CompletableDeferred<Throwable?>()
        found.clear()
        scanner.scan(8_000L, object : BleScanCallback {
            override fun onStarted() {}
            override fun onScanning(bleDevice: BleDeviceCore) { found[bleDevice.address] = bleDevice }
            override fun onFinished(bleDeviceList: List<BleDeviceCore>) {
                bleDeviceList.forEach { found[it.address] = it }
                done.complete(null)
            }
            override fun onError(throwable: Throwable) { done.complete(throwable) }
        })
        val error = withTimeoutOrNull(12_000L) { done.await() }
        scanner.stopScan()
        // Connecting in the same moment a scan ends fails on some phones.
        delay(300)
        if (scanner !== camera) runCatching { scanner.release() }
        error?.let { throw it }
        return found.values.map { mapOf("id" to it.address, "name" to it.name.orEmpty()) }
    }

    private suspend fun connect(id: String): Map<String, Any?> {
        val device = found[id] ?: run { scan(); found[id] }
            ?: throw Failure("Insta360 not found. Switch it on or bring it closer.")
        drop()
        val ble = CameraDevice.get(ConnectType.BLE)
        use(ble)
        val result = withTimeoutOrNull(40_000L) { ble.connect(device, true) }
        if (result == null || result.isFailure) {
            drop()
            throw Failure(result?.exceptionOrNull()?.message
                ?: "Insta360 did not answer. Confirm the connection on the camera if it asks.")
        }
        address = id
        runCatching { ble.capture.syncAllParams() }
        return status()
    }

    private suspend fun status(): Map<String, Any?> {
        val c = current()
        val battery = c.system.fetchBatteryData().getOrNull()
        val storage = c.system.fetchStorageData().getOrNull()
        return mapOf(
            "model" to c.system.getCameraType().getOrNull()?.displayName,
            "battery" to battery?.level,
            "free" to storage?.free,
            "storage" to storage?.state?.name,
            "recording" to c.capture.isWorking(),
        )
    }

    // --------------------------------------------------------------- capture

    private suspend fun <T> CameraParam<T>.change(value: T, label: String) {
        if (fetchValue().getOrNull() == value) return
        setValue(value).onFailure { throw Failure("Insta360 refused $label: ${it.message}") }
    }

    /** Every setting the camera offers in its current mode, as text. */
    private suspend fun params(): List<Map<String, Any?>> {
        val capture = current().capture
        capture.syncAllParams()
        return settings().mapNotNull { param ->
            val value = param.getValue().getOrNull() ?: return@mapNotNull null
            val options = options(param).map(::text).distinct()
            if (options.isEmpty()) return@mapNotNull null
            mapOf("name" to param.getName(), "value" to text(value), "options" to options)
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun settings(): List<CameraParam<Any>> {
        val capture = current().capture
        val mode = capture.functionMode as CameraParam<Any>
        return listOf(mode) + (capture.getSupportParam() as List<CameraParam<Any>>)
            .filter { it.getName() != mode.getName() && it.getName() != "focus_sensor" }
    }

    private suspend fun options(param: CameraParam<Any>) = param.getSupported().getOrNull().orEmpty()
        .filterNot { it is FunctionMode && (it == FunctionMode.NONE || "LIVE" in it.name) }

    private fun text(value: Any): String = when (value) {
        Exposure.AUTO_SHUTTER_SPEED -> "Auto"
        is Pair<*, *> -> "${number(value.first)}/${number(value.second)}"
        is RecordResolution -> value.protoName
        is RawType -> value.displayName
        is Enum<*> -> value.name
        else -> number(value)
    }

    private fun number(value: Any?) =
        if (value is Double && value % 1.0 == 0.0) "${value.toLong()}" else "$value"

    /** Writes one setting and returns all, since the camera adapts others. */
    private suspend fun setParam(name: String, value: String): List<Map<String, Any?>> {
        if (current().capture.isWorking()) throw Failure("Insta360 is still recording")
        val param = settings().firstOrNull { it.getName() == name } ?: throw Failure("Insta360 has no $name now")
        val wanted = options(param).firstOrNull { text(it) == value } ?: throw Failure("Insta360 cannot use $value")
        param.setValue(wanted).onFailure { throw Failure("Insta360 refused $value: ${it.message}") }
        return params()
    }

    private suspend fun powerOff(): Boolean {
        stop()
        current().system.shutdown()
        delay(1500) // let the command leave before the connection closes
        drop()
        return true
    }

    /** Photos that end by themselves. */
    private fun single(m: FunctionMode) = m.name.startsWith("PHOTO_") &&
        m != FunctionMode.PHOTO_INTERVAL && m != FunctionMode.PHOTO_STARLAPSE

    /** Keeps the chosen kind of video or photo; resolution and exposure stay too. */
    private suspend fun configure(kind: String, interval: Double?): Boolean {
        val capture = current().capture
        if (capture.isWorking()) throw Failure("Insta360 is still recording")
        val now = capture.functionMode.fetchValue().getOrNull() ?: FunctionMode.NONE
        mode = when {
            kind == "video" -> now.takeIf { it.name.startsWith("VIDEO_") && "LIVE" !in it.name }
                ?: FunctionMode.VIDEO_NORMAL
            interval != null -> FunctionMode.PHOTO_INTERVAL
            else -> now.takeIf(::single) ?: FunctionMode.PHOTO_NORMAL
        }
        capture.functionMode.change(mode, "the capture mode")
        capture.syncAllParams()
        if (interval != null) {
            val offered = capture.lapseTime.getSupported().getOrNull().orEmpty()
            if (offered.isNotEmpty() && interval !in offered) {
                throw Failure("Insta360 cannot shoot every $interval s. Possible: ${offered.joinToString(", ")}")
            }
            capture.lapseTime.change(interval, "the interval")
        }
        return true
    }

    private suspend fun ready(): Boolean {
        val c = current()
        withTimeoutOrNull(30_000L) { while (c.capture.isWorking()) delay(200) }
            ?: throw Failure("Insta360 is still busy")
        val storage = c.system.fetchStorageData().getOrNull()
        when (storage?.state) {
            StorageData.State.NO_CARD -> throw Failure("Insta360 has no memory card")
            StorageData.State.NO_SPACE -> throw Failure("Insta360 memory is full")
            else -> {}
        }
        return true
    }

    /** Waits until [action] has really happened on the camera. */
    private suspend fun confirmed(seconds: Long, finish: Boolean, action: suspend () -> Unit) {
        val capture = current().capture
        val done = CompletableDeferred<Throwable?>()
        val listener = object : CaptureStatusListener {
            override fun onCaptureStarting(mode: FunctionMode) {}
            override fun onCaptureWorking(mode: FunctionMode) { if (!finish) done.complete(null) }
            override fun onCaptureStopping(mode: FunctionMode) {}
            override fun onCaptureFinish(mode: FunctionMode, filePaths: List<String>) { done.complete(null) }
            override fun onCaptureError(mode: FunctionMode, throwable: Throwable) { done.complete(throwable) }
            override fun onCaptureTimeChanged(mode: FunctionMode, captureTime: Long) { if (!finish) done.complete(null) }
            override fun onCaptureCountChanged(mode: FunctionMode, captureCount: Int) { if (!finish) done.complete(null) }
            override fun onCaptureSubStatusChanged(mode: FunctionMode, subStatus: CameraCaptureStatus.SubStatus) {}
        }
        capture.registerCaptureStatusListener(listener)
        try {
            action()
            var error: Throwable? = null
            val answered = withTimeoutOrNull(seconds * 1000) { error = done.await(); true }
            error?.let { throw Failure("Insta360: ${it.message}") }
            if (answered == null && capture.isWorking() == finish) {
                throw Failure(if (finish) "Insta360 did not stop" else "Insta360 did not start")
            }
        } finally {
            capture.unregisterCaptureStatusListener(listener)
        }
    }

    private suspend fun start(): Boolean {
        current().capture.functionMode.fetchValue().getOrNull()?.let { mode = it }
        confirmed(if (single(mode)) 30 else 10, finish = single(mode)) { current().capture.startCapture() }
        return true
    }

    private suspend fun stop(): Boolean {
        val capture = current().capture
        if (single(mode)) return true // ends by itself
        // Between two interval photos the camera reports "not working".
        if (mode == FunctionMode.PHOTO_INTERVAL || capture.isWorking()) {
            confirmed(20, finish = true) { capture.stopCapture() }
        }
        return true
    }

    // ----------------------------------------------------------------- files

    private suspend fun openFiles(): List<String> {
        val ble = current()
        if (ble.capture.isWorking()) throw Failure("Stop the recording first")
        if (ble.system.fetchWifiData().getOrNull()?.mode != WiFiData.Mode.AP) {
            ble.system.setWifiMode(WiFiData.Mode.AP, "")
                .onFailure { throw Failure("Insta360 could not switch its Wi-Fi on") }
            withTimeoutOrNull(15_000L) {
                while (ble.system.fetchWifiData().getOrNull()?.mode != WiFiData.Mode.AP) delay(500)
            } ?: throw Failure("Insta360 could not switch its Wi-Fi on")
        }
        // Connected over Bluetooth only, the camera keeps its Wi-Fi asleep even
        // though it reports it as on.
        ble.system.openCameraWiFi().onFailure { throw Failure("Insta360 could not switch its Wi-Fi on") }
        delay(2000)
        val access = ble.system.fetchWifiData().getOrNull() ?: throw Failure("Insta360 gave no Wi-Fi access")
        val net = joinWifi(access.ssid, access.pwd)
            ?: throw Failure("The phone could not join the Insta360 Wi-Fi")
        network.bindProcessToNetwork(net)
        ble.unregisterDisconnectListener(onGone)
        runCatching { ble.release() }
        val device = CameraDevice.get(ConnectType.WIFI)
        use(device)
        withTimeoutOrNull(30_000L) { device.connect(net.networkHandle) }?.getOrThrow()
            ?: run { drop(); throw Failure("Insta360 did not answer over Wi-Fi") }
        val base = device.file.getEndpoint().trimEnd('/')
        return device.file.getFileInfoList().getOrThrow().map {
            if (it.url.startsWith("http")) it.url else "$base/${it.url.trimStart('/')}"
        }
    }

    private suspend fun download(url: String, path: String): String {
        val device = current()
        val target = File(path)
        target.parentFile?.mkdirs()
        var last = 0L
        copy = currentCoroutineContext()[Job]
        return withContext(Dispatchers.IO) {
            device.file.downloadMediaFile(url, path) { a, b ->
                val now = System.currentTimeMillis()
                if (now - last > 300) {
                    last = now
                    val done = minOf(a, b); val total = maxOf(a, b)
                    activity.runOnUiThread { channel.invokeMethod("progress", mapOf("done" to done, "total" to total)) }
                }
            }.getOrThrow()
        }
    }

    /** Back to Bluetooth, ready for the next recording. */
    private suspend fun closeFiles() {
        val id = address
        drop()
        if (id != null) {
            connect(id)
            runCatching { current().system.closeCameraWiFi() }
        }
    }

    private suspend fun joinWifi(ssid: String, password: String): Network? {
        leaveWifi()
        return suspendCancellableCoroutine { next ->
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(WifiNetworkSpecifier.Builder().setSsid(ssid).setWpa2Passphrase(password).build())
                .build()
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { if (next.isActive) next.resume(network) }
                override fun onUnavailable() { if (next.isActive) next.resume(null) }
            }
            wifi = callback
            network.requestNetwork(request, callback, 45_000)
        }
    }

    private fun leaveWifi() {
        val callback = wifi ?: return
        wifi = null
        network.bindProcessToNetwork(null)
        runCatching { network.unregisterNetworkCallback(callback) }
    }
}
