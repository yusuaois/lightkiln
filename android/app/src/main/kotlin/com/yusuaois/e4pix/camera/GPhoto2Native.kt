package com.yusuaois.e4pix.camera

import android.content.Context
import android.util.Log
import java.io.File
import java.io.IOException

object GPhoto2Native {
    private const val TAG = "e4pix-jni"

    init {
        try {
            System.loadLibrary("ltdl")
            System.loadLibrary("usb-1.0")
            System.loadLibrary("gphoto2_port")
            System.loadLibrary("gphoto2")
            System.loadLibrary("e4pix_jni")
            Log.i(TAG, "✅ All native libs loaded")
        } catch (e: UnsatisfiedLinkError) {
            Log.e(TAG, "❌ Failed to load native libs", e)
            throw e
        }
    }

    /**
     * 将 assets 中的插件部署到应用私有目录，并返回绝对路径。
     *
     * 装过新的安装包就全部重放一遍，`installed` 里记着放的是哪一次装的：只补缺的话，升级之后用的还是旧驱动，拷到一半的也
     * 会一直用下去。
     */
    fun prepareAssets(context: Context): Pair<String, String> {
        val root = File(context.filesDir, "gphoto2")
        val camlibsDir = File(root, "camlibs")
        val iolibsDir = File(root, "iolibs")

        val marker = File(root, "installed")
        val installed = context.packageManager
            .getPackageInfo(context.packageName, 0).lastUpdateTime.toString()
        if (!marker.exists() || marker.readText() != installed) {
            // libgphoto2 把 camlibs、iolibs 里的每个文件都当驱动加载，写到一半的不能放在里面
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
            // 换上去要用改名：原地盖掉已经加载的 .so 会崩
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