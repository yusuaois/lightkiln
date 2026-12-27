package com.lightkiln.lightkiln.camera

import android.content.Context
import android.util.Log
import java.io.File
import java.io.IOException

object GPhoto2Native {
    private const val TAG = "lightkiln-jni"

    init {
        try {
            System.loadLibrary("ltdl")
            System.loadLibrary("usb-1.0")
            System.loadLibrary("gphoto2_port")
            System.loadLibrary("gphoto2")
            System.loadLibrary("lightkiln_jni")
            Log.i(TAG, "✅ All native libs loaded")
        } catch (e: UnsatisfiedLinkError) {
            Log.e(TAG, "❌ Failed to load native libs", e)
            throw e
        }
    }

    /**
     * Copies the gphoto2 plugins from the assets into the app's private folder and returns their
     * absolute paths.
     *
     * Everything is copied again after each install; `installed` records which install the files came
     * from. Adding only missing files would keep old drivers after an update, and half-copied ones forever.
     */
    fun prepareAssets(context: Context): Pair<String, String> {
        val root = File(context.filesDir, "gphoto2")
        val camlibsDir = File(root, "camlibs")
        val iolibsDir = File(root, "iolibs")

        val marker = File(root, "installed")
        val installed = context.packageManager
            .getPackageInfo(context.packageName, 0).lastUpdateTime.toString()
        if (!marker.exists() || marker.readText() != installed) {
            // libgphoto2 loads every file in camlibs and iolibs as a driver, so partial files must
            // not be there.
            val staging = File(root, "staging")
            deployFolder(context, "gphoto2/camlibs", camlibsDir, staging)
            deployFolder(context, "gphoto2/iolibs", iolibsDir, staging)
            marker.writeText(installed)
            Log.i(TAG, "Drivers deployed for install $installed")
        }

        return Pair(camlibsDir.absolutePath, iolibsDir.absolutePath)
    }

    private fun deployFolder(context: Context, assetPath: String, destDir: File, staging: File) {
        val names = context.assets.list(assetPath).orEmpty()
        if (names.isEmpty()) throw IOException("no $assetPath in the package")
        destDir.mkdirs()
        staging.mkdirs()
        for (name in names) {
            val part = File(staging, name)
            context.assets.open("$assetPath/$name").use { input ->
                part.outputStream().use { output -> input.copyTo(output) }
            }
            // Replace by renaming: overwriting a loaded .so in place crashes.
            if (!part.renameTo(File(destDir, name))) throw IOException("cannot replace $name")
        }
        destDir.listFiles()?.filter { it.name !in names }?.forEach { it.delete() }
    }

    @JvmStatic external fun nativeGetLibraryVersion(): String
    @JvmStatic external fun nativeInit(camlibsDir: String, iolibsDir: String): Int
    @JvmStatic external fun nativeOpenCamera(usbFd: Int): Int
    @JvmStatic external fun nativeGetCameraSummary(): String?

    /** Wait for next camera event. Returns map: {type, folder?, name?} or null. */
    @JvmStatic external fun nativeWaitForEvent(timeoutMs: Int): HashMap<String, String>?

    /** Download file from camera. Returns local path or null. */
    @JvmStatic external fun nativeDownloadFile(folder: String, name: String, outDir: String): String?

    @JvmStatic external fun nativeTriggerCapture(): Int
    @JvmStatic external fun nativeCloseCamera()
}