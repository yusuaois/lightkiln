package com.yusuaois.e4pix

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.util.Log
import android.view.WindowManager
import com.yusuaois.e4pix.camera.E4pixCameraPlugin
import com.yusuaois.e4pix.camera.GPhoto2Native
import com.yusuaois.e4pix.update.UpdateInstaller
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {

    private companion object {
        /** 还没有销毁的页面有几个：旧的还在销毁时又打开了，会有两个 */
        var alive = 0
    }

    private var camera: E4pixCameraPlugin? = null
    private var updater: UpdateInstaller? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Smoke test
        try {
            val v = GPhoto2Native.nativeGetLibraryVersion()
            Log.i("e4pix-main", "============================================")
            v.lines().forEach { Log.i("e4pix-main", it) }
            Log.i("e4pix-main", "============================================")
        } catch (e: Throwable) {
            Log.e("e4pix-main", "version smoke test failed", e)
        }

        // Register MethodChannel
        camera = E4pixCameraPlugin(this, flutterEngine.dartExecutor.binaryMessenger)
        updater = UpdateInstaller(this, flutterEngine.dartExecutor.binaryMessenger)
        ExitReasons.register(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        updater?.onActivityResult(requestCode)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        camera?.dispose()
        camera = null
        updater?.dispose()
        updater = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        alive++
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    /**
     * 退出之后把进程也结束。后台 isolate 会比引擎活得久，它结束时要放掉的图还指着已经拆掉的显卡设备：
     * 进程留着，再打开就可能闪退。相机还在收尾的等它收完，这时又打开了的不结束
     */
    override fun onDestroy() {
        super.onDestroy()
        alive--
        if (isFinishing) E4pixCameraPlugin.whenCameraClosed { if (alive == 0) Process.killProcess(Process.myPid()) }
    }
}