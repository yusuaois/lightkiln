package com.lightkiln.lightkiln.camera

import android.app.Activity
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File

class LightkilnCameraPlugin(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "lightkiln-plugin"

        /**
         * There is one camera object per process. A tethering session holds this lock from opening to
         * closing, whichever plugin object started it. Waiting for the previous session alone is not
         * enough: it may itself have given up waiting for an earlier one that still uses the camera.
         */
        private val cameraInUse = Mutex()

        /** Runs [block] on the main thread once no session is closing. Never runs it within this call. */
        fun whenCameraClosed(block: () -> Unit) {
            CoroutineScope(Dispatchers.Main).launch { cameraInUse.withLock { block() } }
        }
    }

    private val methodChannel = MethodChannel(messenger, "lightkiln/camera")
    private val eventChannel  = EventChannel(messenger, "lightkiln/camera/events")
    private val usb           = UsbCameraManager(activity)
    private val scope         = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    /** The session started by this object. */
    private var session: Job? = null
    private var eventSink: EventChannel.EventSink? = null

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    /** Call when the activity is destroyed. Does not wait for the session to close; the next one does. */
    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        session?.cancel()
    }

    // Called when Dart subscribes to the EventChannel.
    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        Log.i(TAG, "EventChannel onListen")
        eventSink = sink
    }

    override fun onCancel(arguments: Any?) {
        Log.i(TAG, "EventChannel onCancel")
        eventSink = null
    }

    /** [id] is the session of the event. Events of a slow previous session can arrive after the next starts. */
    private fun emit(id: Int, payload: Map<String, Any?>) {
        scope.launch(Dispatchers.Main) {
            eventSink?.success(payload + ("session" to id))
        }
    }

    // ============================================================================
    // MethodChannel
    // ============================================================================
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getLibraryVersion" ->
                result.success(GPhoto2Native.nativeGetLibraryVersion())

            "detectCameras" -> {
                val list = usb.listCameras().map { d ->
                    mapOf(
                        "model" to (d.productName ?: "USB Camera"),
                        "port"  to UsbCameraManager.parsePort(d.deviceName),
                        "vendorId"  to d.vendorId,
                        "productId" to d.productId,
                    )
                }
                result.success(list)
            }

            "startTether" -> {
                val id         = call.argument<Int>("session")
                val port       = call.argument<String>("port")
                val saveFolder = call.argument<String>("saveFolder")
                if (id == null || port == null || saveFolder == null) {
                    result.error("E_ARG", "session, port and saveFolder required", null)
                    return
                }
                startTether(id, port, saveFolder, Reply(result))
            }

            "stopTether" -> {
                // Read it now: by the time the coroutine runs, the next session may have started.
                val stopping = session
                scope.launch {
                    stopping?.cancelAndJoin()
                    result.success(null)
                }
            }

            "triggerCapture" ->
                scope.launch(Dispatchers.IO) {
                    val r = GPhoto2Native.nativeTriggerCapture()
                    withContext(Dispatchers.Main) {
                        if (r >= 0) result.success(null)
                        else result.error("E_TRIGGER", "code $r", null)
                    }
                }

            else -> result.notImplemented()
        }
    }

    /** Answers only once: a second reply on [MethodChannel.Result] throws. */
    private inner class Reply(private var result: MethodChannel.Result?) {
        fun success() = once { it.success(null) }
        fun error(code: String, message: String) = once { it.error(code, message, null) }

        private fun once(send: (MethodChannel.Result) -> Unit) {
            scope.launch(Dispatchers.Main) {
                val r = result ?: return@launch
                result = null
                send(r)
            }
        }
    }

    private class TetherException(val code: String, message: String) : Exception(message)

    // One tethering session: opening, waiting for events and closing all happen in this job.
    private fun startTether(id: Int, port: String, saveFolder: String, reply: Reply) {
        val job = scope.launch(Dispatchers.IO) {
            // Check this flag, not the result of withTimeoutOrNull, which is null when the timeout
            // hits right after the lock was taken.
            var held = false
            try {
                // nativeInit would free the camera object while the previous session still uses it.
                withTimeoutOrNull(5000) {
                    cameraInUse.lock()
                    held = true
                }
                if (held) tether(id, port, saveFolder, reply)
                else reply.error("E_BUSY", "the previous tethering session has not ended yet, try again later")
            } finally {
                if (held) cameraInUse.unlock()
            }
        }
        // A session stopped before it opened, or before it ran at all, also needs a reply.
        job.invokeOnCompletion { reply.error("E_STOPPED", "stopped") }
        session = job
    }

    private suspend fun tether(id: Int, port: String, saveFolder: String, reply: Reply) {
        var connected = false
        var code: String? = null
        try {
            val model = open(port, saveFolder)
            connected = true
            reply.success()
            emit(id, mapOf("type" to "connected", "model" to model))
            Log.i(TAG, "Capture loop START → $saveFolder")
            code = captureLoop(id, saveFolder)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "tether failed", e)
            val message = e.message ?: "$e"
            if (connected) emit(id, mapOf("type" to "error", "message" to message))
            else reply.error((e as? TetherException)?.code ?: "E_EXC", message)
        } finally {
            // Must not suspend: in a cancelled coroutine a suspending call throws and the rest
            // would be skipped.
            GPhoto2Native.nativeCloseCamera()
            usb.close()
            Log.i(TAG, "Session closed")
            if (connected) emit(id, mapOf("type" to "disconnected", "code" to code))
        }
    }

    /** Opens the camera and returns its model. */
    private suspend fun open(port: String, saveFolder: String): String {
        File(saveFolder).mkdirs()

        val device = usb.findByPort(port)
            ?: throw TetherException("E_NO_CAMERA", "camera not found ($port)")

        val (camPath, ioPath) = GPhoto2Native.prepareAssets(activity)
        Log.i(TAG, "Using camlibs path: $camPath")

        if (!usb.requestPermission(device)) throw TetherException("E_PERM", "USB permission denied")

        val fd = usb.openConnection(device)
        if (fd < 0) throw TetherException("E_OPEN", "cannot open the USB connection")

        val initRet = GPhoto2Native.nativeInit(camPath, ioPath)
        if (initRet < 0) throw TetherException("E_INIT", "gphoto2 init failed ($initRet)")

        val openRet = GPhoto2Native.nativeOpenCamera(fd)
        if (openRet < 0) {
            throw TetherException("E_CAMERA",
                "cannot connect to the camera ($openRet). Its USB mode should be PC (Tether) / PTP")
        }
        return GPhoto2Native.nativeGetCameraSummary() ?: device.productName ?: "Unknown"
    }

    /** Returns the code of libgphoto2 when the camera is disconnected. */
    private suspend fun captureLoop(id: Int, saveFolder: String): String? {
        var failures = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            val ev = GPhoto2Native.nativeWaitForEvent(1000)
            val type = ev?.get("type") ?: "error"

            if (type == "error") {
                val code = ev?.get("code")
                Log.e(TAG, "Native Error in event loop: $code")
                // -52: the USB device is gone. -1: a general error, also seen after unplugging or
                // when the camera sleeps. Other errors may be temporary and count as a disconnect
                // only three times in a row.
                if (code == "-52" || code == "-1" || ++failures == 3) return code
                delay(200)
                continue
            }
            failures = 0

            when (type) {
                "timeout" -> { /* A timeout is normal: wait again. */ }

                "fileAdded" -> {
                    val folder = ev?.get("folder") ?: continue
                    val name   = ev["name"] ?: continue
                    Log.i(TAG, "FILE_ADDED $folder/$name")

                    emit(id, mapOf("type" to "takingShot"))

                    val saved = GPhoto2Native.nativeDownloadFile(folder, name, saveFolder)
                    if (saved != null) {
                        emit(id, mapOf(
                            "type" to "shotSaved",
                            "filename" to File(saved).name,
                            "path" to saved,
                        ))
                    } else {
                        emit(id, mapOf("type" to "notSaved", "filename" to name))
                    }
                }

                "captureComplete" -> emit(id, mapOf("type" to "takingShot"))

                else -> Log.d(TAG, "ignored event: $type")
            }
        }
    }
}