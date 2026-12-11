package ac.answer.mailisle

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.pm.PackageManager
import android.os.Build
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

internal class MobilePushBridge(private val activity: MainActivity, messenger: BinaryMessenger) {
    private var permissionReply: MethodChannel.Result? = null
    private val notifications = activity.getSystemService(NotificationManager::class.java)

    init {
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(
                NotificationChannel("mailisle_new_mail", "新邮件", NotificationManager.IMPORTANCE_DEFAULT),
            )
        }
        MethodChannel(messenger, "ac.answer.mailisle/mobile_push").setMethodCallHandler { call, result ->
            if (call.method == "token") token(result) else result.notImplemented()
        }
    }

    private fun token(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            val preferences = activity.getSharedPreferences("mailisle_push", 0)
            if (permissionReply != null || preferences.getBoolean("asked", false)) {
                result.success(null)
                return
            }
            preferences.edit().putBoolean("asked", true).apply()
            permissionReply = result
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST)
            return
        }
        if ((Build.VERSION.SDK_INT >= 24 && !notifications.areNotificationsEnabled()) ||
            (Build.VERSION.SDK_INT >= 26 &&
                notifications.getNotificationChannel("mailisle_new_mail")?.importance == NotificationManager.IMPORTANCE_NONE)
        ) {
            result.success(null)
            return
        }
        FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
            if (task.isSuccessful) result.success(task.result)
            else result.error("unavailable", "FCM registration is unavailable", null)
        }
    }

    fun permissionResult(code: Int, grants: IntArray) {
        if (code != REQUEST) return
        val result = permissionReply ?: return
        permissionReply = null
        if (grants.firstOrNull() == PackageManager.PERMISSION_GRANTED) token(result)
        else result.success(null)
    }

    private companion object {
        const val REQUEST = 792
    }
}
