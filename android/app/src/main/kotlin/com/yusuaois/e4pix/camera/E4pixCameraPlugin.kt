package com.yusuaois.e4pix.camera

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

class E4pixCameraPlugin(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "e4pix-plugin"

        /**
         * 相机对象全进程只有一个：一次联机从打开到收尾都拿着它，不管是哪个插件对象开的（页面重建之后，上一个的可能还在
         * 收尾）。只等「上一次」不够：那一次可能自己也没有等到，真正在用的是更早的
         */
        private val cameraInUse = Mutex()

        /** 没有哪一次联机还在收尾了就跑 [block]，在主线程上；不会在这次调用里就跑 */
        fun whenCameraClosed(block: () -> Unit) {
            CoroutineScope(Dispatchers.Main).launch { cameraInUse.withLock { block() } }
        }
    }

    private val methodChannel = MethodChannel(messenger, "e4pix/camera")
    private val eventChannel  = EventChannel(messenger, "e4pix/camera/events")
    private val usb           = UsbCameraManager(activity)
    private val scope         = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    /** 这个对象开的那一次 */
    private var session: Job? = null
    private var eventSink: EventChannel.EventSink? = null

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    /** 页面销毁时调。不等联机收完尾（主线程停不得），下一次开始时会等 */
    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        session?.cancel()
    }

    // ============================================================================
    // EventChannel: Dart 端订阅时被调用
    // ============================================================================
    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        Log.i(TAG, "EventChannel onListen")
        eventSink = sink
    }

    override fun onCancel(arguments: Any?) {
        Log.i(TAG, "EventChannel onCancel")
        eventSink = null
    }

    /** [id] 是哪一次联机的：停得慢的上一次，它的事件会在下一次开始之后才到 */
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
                // 现在就取：等到协程轮到跑，可能已经开了下一次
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

    /** 只回第一次：[MethodChannel.Result] 回第二次会抛 */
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

    // ============================================================================
    // 一次联机：打开、等事件、收尾，都在这一个 Job 里
    // ============================================================================
    private fun startTether(id: Int, port: String, saveFolder: String, reply: Reply) {
        val job = scope.launch(Dispatchers.IO) {
            // 看这个标记，不看 withTimeoutOrNull 回什么：刚拿到就到时间的，它回 null
            var held = false
            try {
                // 上一次还在用相机对象，nativeInit 会把它放掉
                withTimeoutOrNull(5000) {
                    cameraInUse.lock()
                    held = true
                }
                if (held) tether(id, port, saveFolder, reply)
                else reply.error("E_BUSY", "上一次联机还没有结束，稍后再试")
            } finally {
                if (held) cameraInUse.unlock()
            }
        }
        // 还没有打开就停了的（包括还没有轮到跑的）也要回一次
        job.invokeOnCompletion { reply.error("E_STOPPED", "已停止") }
        session = job
    }

    private suspend fun tether(id: Int, port: String, saveFolder: String, reply: Reply) {
        var connected = false
        try {
            val model = open(port, saveFolder)
            connected = true
            reply.success()
            emit(id, mapOf("type" to "connected", "model" to model))
            Log.i(TAG, "Capture loop START → $saveFolder")
            captureLoop(id, saveFolder)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "tether failed", e)
            val message = e.message ?: "$e"
            if (connected) emit(id, mapOf("type" to "error", "message" to message))
            else reply.error((e as? TetherException)?.code ?: "E_EXC", message)
        } finally {
            // 直接调，不挂起：已经取消的协程里，挂起的那一步会直接抛，后面的就不做了
            GPhoto2Native.nativeCloseCamera()
            usb.close()
            Log.i(TAG, "Session closed")
            if (connected) emit(id, mapOf("type" to "disconnected"))
        }
    }

    /** 打开相机，回型号 */
    private suspend fun open(port: String, saveFolder: String): String {
        File(saveFolder).mkdirs()

        val device = usb.findByPort(port)
            ?: throw TetherException("E_NO_CAMERA", "未找到相机 ($port)")

        val (camPath, ioPath) = GPhoto2Native.prepareAssets(activity)
        Log.i(TAG, "Using camlibs path: $camPath")

        if (!usb.requestPermission(device)) throw TetherException("E_PERM", "USB 权限被拒绝")

        val fd = usb.openConnection(device)
        if (fd < 0) throw TetherException("E_OPEN", "无法打开 USB 连接")

        val initRet = GPhoto2Native.nativeInit(camPath, ioPath)
        if (initRet < 0) throw TetherException("E_INIT", "gphoto2 init 失败 ($initRet)")

        val openRet = GPhoto2Native.nativeOpenCamera(fd)
        if (openRet < 0) {
            throw TetherException("E_CAMERA",
                "相机连接失败 ($openRet)。检查相机 USB 模式应为 PC(Tether)/PTP")
        }
        return GPhoto2Native.nativeGetCameraSummary() ?: device.productName ?: "Unknown"
    }

    /** 相机断开时返回 */
    private suspend fun captureLoop(id: Int, saveFolder: String) {
        var failures = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            val ev = GPhoto2Native.nativeWaitForEvent(1000)
            val type = ev?.get("type") ?: "error"

            if (type == "error") {
                val code = ev?.get("code")
                Log.e(TAG, "Native Error in event loop: $code")
                // -52：USB 设备不在了；-1：一般错误，拔线、相机休眠时也会是它。别的可能只是一时的，连着三次才算断开
                if (code == "-52" || code == "-1" || ++failures == 3) return
                delay(200)
                continue
            }
            failures = 0

            when (type) {
                "timeout" -> { /* 正常超时，继续下一次等待 */ }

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
                        emit(id, mapOf(
                            "type" to "error",
                            "message" to "下载失败: $name",
                        ))
                    }
                }

                "captureComplete" -> emit(id, mapOf("type" to "takingShot"))

                else -> Log.d(TAG, "ignored event: $type")
            }
        }
    }
}