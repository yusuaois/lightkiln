package com.lightkiln.lightkiln

import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.IOException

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

    /** Newest first. */
    private fun recent(context: Context): List<Map<String, Any?>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        return try {
            val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            manager.getHistoricalProcessExitReasons(null, 0, MAX).map {
                mapOf(
                    "time" to it.timestamp,
                    "reason" to it.reason,
                    "description" to it.description,
                    "status" to it.status,
                    "importance" to it.importance,
                    "rss" to it.rss,
                    "trace" to trace(it),
                )
            }
        } catch (_: RuntimeException) {
            emptyList()
        }
    }

    /** Where the app was: text for an app that did not respond, and from Android 12 on a protobuf for a native crash. */
    @TargetApi(Build.VERSION_CODES.R)
    private fun trace(exit: ApplicationExitInfo): ByteArray? {
        if (exit.reason != ApplicationExitInfo.REASON_ANR && exit.reason != ApplicationExitInfo.REASON_CRASH_NATIVE) return null
        return try {
            exit.traceInputStream?.use { it.readBytes() }
        } catch (_: IOException) {
            null
        }
    }
}
