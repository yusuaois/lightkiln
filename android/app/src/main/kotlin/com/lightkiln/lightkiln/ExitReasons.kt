package com.lightkiln.lightkiln

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * How the last runs of the app ended, as recorded by the system. Used in the log of a problem report.
 * Empty before Android 11.
 */
object ExitReasons {
    private const val MAX = 3

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "lightkiln/exit_reasons").setMethodCallHandler { call, result ->
            if (call.method == "recent") result.success(recent(context)) else result.notImplemented()
        }
    }

    /** Newest first. Only the time, the reason and the system's own description. */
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
