package com.yusuaois.e4pix.update

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.concurrent.thread

/**
 * 把下载好的 APK 交给系统安装（lib/services/app/update_installer.dart）。装的是自己的新版本：安卓 12 起系统可以不再
 * 问用户，它要问时把确认窗口打开。装的时候系统会结束应用，之后由 [UpdatedReceiver] 发通知。
 *
 * `install` 正常返回：没有装，也没有出错（用户没有允许、点了取消）；系统拒绝时返回错误
 */
class UpdateInstaller(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "e4pix-update"
        private const val PERMISSION_REQUEST = 0xE4F
    }

    private val channel = MethodChannel(messenger, "e4pix/update").also { it.setMethodCallHandler(this) }
    private val main = Handler(Looper.getMainLooper())
    private val action = "${activity.packageName}.UPDATE_STATUS"
    private val tokenKey = "${activity.packageName}.UPDATE_TOKEN"
    private val installer get() = activity.packageManager.packageInstaller

    /** 正在装的这一次；为 null 时没有在装 */
    private var result: MethodChannel.Result? = null
    private var apk: File? = null
    private var sessionId = -1

    /**
     * 这一次的口令，只有自己和系统知道。安卓 13 以前别的应用也能给 [status] 发广播，系统的回话里带着它才认：
     * 回话是系统往 [statusIntent] 里添结果发回来的，原来放进去的东西都还在
     */
    private var token: String? = null

    private val status = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = onStatus(intent)
    }

    init {
        val filter = IntentFilter(action)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            activity.registerReceiver(status, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            activity.registerReceiver(status, filter)
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        activity.unregisterReceiver(status)
        finish()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (call.method != "install" || path == null) return result.notImplemented()
        finish() // 上一次的确认窗口还没有答复，又点了一次：重来
        this.result = result
        apk = File(path)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !activity.packageManager.canRequestPackageInstalls()) {
            val page = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${activity.packageName}"))
            try {
                activity.startActivityForResult(page, PERMISSION_REQUEST)
            } catch (e: RuntimeException) {
                fail("No settings page for unknown apps: $e")
            }
        } else {
            commit()
        }
    }

    /** 从「安装未知应用」回来：允许了就接着装 */
    fun onActivityResult(requestCode: Int) {
        if (requestCode != PERMISSION_REQUEST || result == null) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && activity.packageManager.canRequestPackageInstalls()) {
            commit()
        } else {
            finish()
        }
    }

    private fun commit() {
        val apk = apk ?: return
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(activity.packageName)
            setSize(apk.length())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
        }
        val id = try {
            installer.createSession(params)
        } catch (e: Exception) {
            return fail("createSession: $e")
        }
        sessionId = id
        val token = UUID.randomUUID().toString()
        this.token = token
        thread(name = "e4pix-update") {
            try {
                installer.openSession(id).use { session ->
                    session.openWrite("e4pix.apk", 0, apk.length()).use { out ->
                        apk.inputStream().use { it.copyTo(out, 1 shl 16) }
                        session.fsync(out)
                    }
                    UpdatedReceiver.expect(activity, true)
                    session.commit(statusIntent(token).intentSender)
                }
            } catch (e: Exception) {
                if (e !is IOException && e !is SecurityException && e !is IllegalStateException) throw e
                main.post { if (sessionId == id) fail("write: $e") }
            }
        }
    }

    /** 系统要往里面填结果，所以是可变的；指明了只发给自己 */
    private fun statusIntent(token: String): PendingIntent {
        val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        val intent = Intent(action).setPackage(activity.packageName).putExtra(tokenKey, token)
        return PendingIntent.getBroadcast(activity, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or mutable)
    }

    private fun onStatus(intent: Intent) {
        if (intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1) != sessionId || result == null) return
        if (token == null || intent.getStringExtra(tokenKey) != token) {
            Log.w(TAG, "Status without the token")
            return
        }
        when (val code = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                try {
                    activity.startActivity(confirm!!)
                } catch (e: RuntimeException) {
                    fail("No confirmation window: $e")
                }
            }
            PackageInstaller.STATUS_SUCCESS -> Unit
            PackageInstaller.STATUS_FAILURE_ABORTED -> finish()
            else -> fail("$code ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
        }
    }

    private fun fail(message: String) {
        Log.w(TAG, message)
        val result = result
        this.result = null
        finish()
        result?.error("install", message, null)
    }

    /** 没有装上，收拾这一次的 */
    private fun finish() {
        val result = result
        this.result = null
        apk = null
        token = null
        if (sessionId != -1) {
            try {
                installer.abandonSession(sessionId)
            } catch (e: SecurityException) {
                // 已经结束的会话
            }
            sessionId = -1
            UpdatedReceiver.expect(activity, false)
        }
        result?.success(null)
    }
}
