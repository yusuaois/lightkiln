package com.lightkiln.lightkiln

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.util.Log
import android.view.WindowManager
import com.lightkiln.lightkiln.camera.LightkilnCameraPlugin
import com.lightkiln.lightkiln.camera.GPhoto2Native
import com.lightkiln.lightkiln.update.UpdateInstaller
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {

    private companion object {
        /** Number of activities not destroyed yet. Two when the app is reopened while the old one is closing. */
        var alive = 0
    }

    private var camera: LightkilnCameraPlugin? = null
    private var updater: UpdateInstaller? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Smoke test
        try {
            val v = GPhoto2Native.nativeGetLibraryVersion()
            Log.i("lightkiln-main", "============================================")
            v.lines().forEach { Log.i("lightkiln-main", it) }
            Log.i("lightkiln-main", "============================================")
        } catch (e: Throwable) {
            Log.e("lightkiln-main", "version smoke test failed", e)
        }

        // Register MethodChannel
        camera = LightkilnCameraPlugin(this, flutterEngine.dartExecutor.binaryMessenger)
        updater = UpdateInstaller(this, flutterEngine.dartExecutor.binaryMessenger)
        ExitReasons.register(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        IconStyles(this, flutterEngine.dartExecutor.binaryMessenger)
        PhotoLibrary(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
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
     * Ends the process when the app is left. Background isolates outlive the engine and later release
     * images that point to a destroyed graphics device, which can crash the next start in the same
     * process. Waits for the camera to close, and does nothing if the app was opened again meanwhile.
     */
    override fun onDestroy() {
        super.onDestroy()
        alive--
        if (isFinishing) LightkilnCameraPlugin.whenCameraClosed { if (alive == 0) Process.killProcess(Process.myPid()) }
    }
}