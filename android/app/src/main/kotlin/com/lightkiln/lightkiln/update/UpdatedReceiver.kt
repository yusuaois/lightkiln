package com.lightkiln.lightkiln.update

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import com.lightkiln.lightkiln.R

/**
 * Posts a notification after an update started from the app is installed. From Android 10 on an app
 * cannot open itself from the background, so tapping the notification does it.
 */
class UpdatedReceiver : BroadcastReceiver() {

    companion object {
        private const val CHANNEL = "update"

        /** Remembers that the app started the update: updates from a store or a file manager get no notification. */
        fun expect(context: Context, updating: Boolean) {
            preferences(context).edit().putBoolean("updating", updating).commit()
        }

        private fun preferences(context: Context) = context.getSharedPreferences("lightkiln_update", Context.MODE_PRIVATE)
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED || !preferences(context).getBoolean("updating", false)) return
        expect(context, false)
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            context.startActivity(open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return
        }

        val manager = context.getSystemService(NotificationManager::class.java)
        val name = context.getString(R.string.update_channel)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, name, NotificationManager.IMPORTANCE_HIGH))
        val version = context.packageManager.getPackageInfo(context.packageName, 0).versionName
        val notification = Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(context.getString(R.string.update_done, version))
            .setContentText(context.getString(R.string.update_open))
            .setContentIntent(PendingIntent.getActivity(context, 0, open, PendingIntent.FLAG_IMMUTABLE))
            .setAutoCancel(true)
            .build()
        manager.notify(CHANNEL, 0, notification)
    }
}
