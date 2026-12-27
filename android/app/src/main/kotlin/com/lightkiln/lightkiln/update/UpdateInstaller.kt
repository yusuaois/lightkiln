package com.lightkiln.lightkiln.update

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
 * Hands a downloaded APK to the system installer (lib/services/app/update_installer.dart). From
 * Android 12 on the system may update the app without asking; when it wants to ask, this opens its
 * confirmation. Installing ends the app, and [UpdatedReceiver] then posts a notification.
 *
 * `install` returns normally when nothing was installed and nothing failed (permission not granted, or
 * cancelled). It returns an error when the system refuses.
 */
class UpdateInstaller(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "lightkiln-update"
        private const val PERMISSION_REQUEST = 0xE4F
    }

    private val channel = MethodChannel(messenger, "lightkiln/update").also { it.setMethodCallHandler(this) }
    private val main = Handler(Looper.getMainLooper())
    private val action = "${activity.packageName}.UPDATE_STATUS"
    private val tokenKey = "${activity.packageName}.UPDATE_TOKEN"
    private val installer get() = activity.packageManager.packageInstaller

    /** The pending reply of the running install, null when there is none. */
    private var result: MethodChannel.Result? = null
    private var apk: File? = null
    private var sessionId = -1

    /**
     * One-time token, known only to this app and the system. Before Android 13 other apps can send
     * broadcasts to [status], so a reply counts only when it carries the token. The system replies by
     * adding its result to [statusIntent] and keeps what the intent already held.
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
        finish() // Tapped again while the last confirmation is unanswered: start over.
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

    /** Back from "Install unknown apps": continues if it was allowed. */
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
        thread(name = "lightkiln-update") {
            try {
                installer.openSession(id).use { session ->
                    session.openWrite("lightkiln.apk", 0, apk.length()).use { out ->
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

    /** Mutable because the system fills in the result; addressed to this app only. */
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

    /** Cleans up an install that did not finish. */
    private fun finish() {
        val result = result
        this.result = null
        apk = null
        token = null
        if (sessionId != -1) {
            try {
                installer.abandonSession(sessionId)
            } catch (e: SecurityException) {
                // The session has already ended.
            }
            sessionId = -1
            UpdatedReceiver.expect(activity, false)
        }
        result?.success(null)
    }
}
