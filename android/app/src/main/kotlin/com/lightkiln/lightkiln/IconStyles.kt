package com.lightkiln.lightkiln

import android.app.Activity
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Changes the icon of the app. The manifest has an activity-alias for each style, `icon.<style>`, and the launcher shows
 * the one that is enabled.
 */
class IconStyles(private val activity: Activity, messenger: BinaryMessenger) {

    private val packages = activity.packageManager

    init {
        MethodChannel(messenger, "lightkiln/icon").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "get" -> result.success(aliases().first(::isEnabled).name.substringAfterLast('.'))
                    "set" -> {
                        set(call.arguments as String)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: RuntimeException) {
                result.error("icon", e.toString(), null)
            }
        }
    }

    private fun set(style: String) {
        val (chosen, others) = aliases().partition { it.name.endsWith(".$style") }
        val new = chosen.single()
        setEnabled(new, true)
        try {
            // Android closes the app when the alias that started it is disabled. Starting the new one takes over the
            // running app, which only gets onNewIntent.
            activity.startActivity(
                Intent(Intent.ACTION_MAIN)
                    .addCategory(Intent.CATEGORY_LAUNCHER)
                    .setComponent(new.component)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            )
        } catch (e: RuntimeException) {
            setEnabled(new, false)
            throw e
        }
        others.filter(::isEnabled).forEach { setEnabled(it, false) }
    }

    private fun aliases(): List<ActivityInfo> {
        val flags = PackageManager.GET_ACTIVITIES or PackageManager.MATCH_DISABLED_COMPONENTS
        return packages.getPackageInfo(activity.packageName, flags).activities!!.filter { it.targetActivity != null }
    }

    private val ActivityInfo.component get() = ComponentName(packageName, name)

    /** Here and below, [ActivityInfo.enabled] is the value in the manifest. */
    private fun isEnabled(alias: ActivityInfo): Boolean {
        val state = packages.getComponentEnabledSetting(alias.component)
        if (state == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT) return alias.enabled
        return state == PackageManager.COMPONENT_ENABLED_STATE_ENABLED
    }

    private fun setEnabled(alias: ActivityInfo, enabled: Boolean) {
        val state = when (enabled) {
            alias.enabled -> PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            true -> PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            false -> PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        }
        packages.setComponentEnabledSetting(alias.component, state, PackageManager.DONT_KILL_APP)
    }
}
