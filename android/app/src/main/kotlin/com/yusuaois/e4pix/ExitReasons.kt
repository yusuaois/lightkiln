package com.yusuaois.e4pix

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** 系统记着的、应用前几次是怎么结束的，问题反馈的日志里用。安卓 11 才有，再旧的回空的 */
object ExitReasons {
    private const val MAX = 3

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "e4pix/exit_reasons").setMethodCallHandler { call, result ->
            if (call.method == "recent") result.success(recent(context)) else result.notImplemented()
        }
    }

    /** 新的在前。只取时间、原因和系统写的那一句说明 */
    private fun recent(context: Context): List<Map<String, Any?>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        return try {
            val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            manager.getHistoricalProcessExitReasons(null, 0, MAX).map {
                mapOf("time" to it.timestamp, "reason" to it.reason, "description" to it.description)
            }
        } catch (_: RuntimeException) {
            emptyList()
        }
    }
}
