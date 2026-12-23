package com.iamxmm.battalk

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val PUSH_CHANNEL = "secure_chat/push"
        private const val UPDATE_CHANNEL = "secure_chat/update"
        private const val RINGTONE_CHANNEL = "secure_chat/ringtone"
        private const val REQUEST_POST_NOTIFICATIONS = 1001
        /** Flutter 设置的当前正在查看的聊天对方 user_id / group_id，供 FCM Service 判断是否展示通知 */
        @Volatile @JvmStatic var activeContactId: Int? = null
        @Volatile @JvmStatic var activeGroupId: Int? = null
    }

    private var pushChannel: MethodChannel? = null
    private var pendingNotificationTap: Map<String, Any?>? = null
    private var incomingCallAlert: IncomingCallAlert? = null

    private val tokenRefreshReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val token = intent.getStringExtra("token") ?: return
            pushChannel?.invokeMethod("onPushTokenRefresh", token)
        }
    }

    override fun onStart() {
        super.onStart()
        maybeRequestNotificationPermission()
    }

    override fun onResume() {
        super.onResume()
        val filter = IntentFilter("com.iamxmm.battalk.FCM_TOKEN_REFRESH")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(tokenRefreshReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(tokenRefreshReceiver, filter)
        }
    }

    override fun onPause() {
        super.onPause()
        try { unregisterReceiver(tokenRefreshReceiver) } catch (_: Exception) {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerUpdateChannel(flutterEngine)
        registerRingtoneChannel(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PUSH_CHANNEL)
        pushChannel = channel
        handleNotificationIntent(intent, dispatchToFlutter = false)

        // App 启动时主动获取最新 FCM token 并推送给 Flutter，兼容老用户和 token 刷新场景
        FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
            if (task.isSuccessful && task.result != null) {
                channel.invokeMethod("onPushTokenRefresh", task.result)
            } else {
                // 失败以前是静默丢弃的，排查"设备没有 push token"时看不到任何现场
                channel.invokeMethod(
                    "onPushTokenError",
                    task.exception?.localizedMessage ?: "failed to get FCM token"
                )
            }
        }

        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPushProvider" -> result.success("fcm")
                    "requestPushPermission" -> {
                        maybeRequestNotificationPermission()
                        result.success(true)
                    }
                    "getPushToken" -> {
                        FirebaseMessaging.getInstance().token
                            .addOnCompleteListener { task ->
                                if (!task.isSuccessful) {
                                    result.error(
                                        "TOKEN_ERROR",
                                        task.exception?.localizedMessage ?: "failed to get FCM token",
                                        null
                                    )
                                    return@addOnCompleteListener
                                }
                                result.success(task.result)
                            }
                    }
                    "getInitialNotificationTap" -> {
                        result.success(pendingNotificationTap)
                        pendingNotificationTap = null
                    }
                    "setActiveConversation" -> {
                        activeContactId = toNullableInt(call.arguments)
                        result.success(null)
                    }
                    "setActiveGroup" -> {
                        activeGroupId = toNullableInt(call.arguments)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun registerUpdateChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                val path = call.arguments as? String
                if (call.method != "matchesInstalledApp" || path == null) {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // 要读整个安装包，不能占用主线程
                Thread {
                    val matches = ApkVerifier.matchesInstalledApp(applicationContext, path)
                    runOnUiThread { result.success(matches) }
                }.start()
            }
    }

    private fun registerRingtoneChannel(flutterEngine: FlutterEngine) {
        val alert = IncomingCallAlert(applicationContext)
        incomingCallAlert = alert
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, RINGTONE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startAlert" -> result.success(alert.start())
                    "stopAlert" -> {
                        alert.stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** 界面销毁后 Flutter 不会再来停，进程却可能还在 */
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        incomingCallAlert?.stop()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleNotificationIntent(intent, dispatchToFlutter = true)
    }

    private fun maybeRequestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return
        }
        if (ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_POST_NOTIFICATIONS
        )
    }

    private fun toNullableInt(value: Any?): Int? {
        if (value == null) return null
        if (value is Number) return value.toInt()
        if (value is String) return value.toIntOrNull()
        return null
    }

    private fun handleNotificationIntent(intent: Intent?, dispatchToFlutter: Boolean) {
        if (intent == null) return

        val type = intent.getStringExtra("type")
        val fromUserIdRaw = intent.extras?.get("from_user_id")
        val conversationIdRaw = intent.extras?.get("conversation_id")
        val fromUsername = intent.getStringExtra("from_username")
        val groupIdRaw = intent.extras?.get("group_id")

        if (type == null && fromUserIdRaw == null && conversationIdRaw == null && fromUsername == null && groupIdRaw == null) {
            return
        }

        val payload = mutableMapOf<String, Any?>()
        if (type != null) payload["type"] = type
        if (fromUserIdRaw != null) payload["from_user_id"] = fromUserIdRaw
        if (conversationIdRaw != null) payload["conversation_id"] = conversationIdRaw
        if (fromUsername != null) payload["from_username"] = fromUsername
        if (groupIdRaw != null) payload["group_id"] = groupIdRaw

        pendingNotificationTap = payload
        if (dispatchToFlutter) {
            pushChannel?.invokeMethod("onNotificationTap", payload)
        }
    }
}
