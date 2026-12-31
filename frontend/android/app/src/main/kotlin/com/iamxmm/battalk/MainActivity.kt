// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.telephony.TelephonyManager
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessaging
import com.iamxmm.battalk.CallAlertRules.Call
import com.iamxmm.battalk.CallAlertRules.State
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        /** image_picker 拍照用的请求码（ImagePickerDelegate.REQUEST_CODE_TAKE_IMAGE_WITH_CAMERA）。 */
        private const val IMAGE_PICKER_CAMERA_REQUEST = 2343
        private const val PUSH_CHANNEL = "secure_chat/push"
        private const val UPDATE_CHANNEL = "secure_chat/update"
        private const val RINGTONE_CHANNEL = "secure_chat/ringtone"
        private const val CALL_ALERT_CHANNEL = "secure_chat/call_alert"
        private const val REQUEST_POST_NOTIFICATIONS = 1001
        /** Flutter 设置的当前正在查看的聊天对方 user_id / group_id，供 FCM Service 判断是否展示通知 */
        @Volatile @JvmStatic var activeContactId: Int? = null
        @Volatile @JvmStatic var activeGroupId: Int? = null
    }

    private var pushChannel: MethodChannel? = null
    private var pendingNotificationTap: Map<String, Any?>? = null
    private var incomingCallAlert: IncomingCallAlert? = null
    private var ringingInApp = false

    private var callAlertChannel: MethodChannel? = null
    /** Dart 取过一次 takePending 才算开始监听，之前发的事件会丢，留给 takePending */
    private var callEventsEnabled = false
    private val callEventListener: (String, Call) -> Unit = ::sendCallEvent

    private var requestingNotificationPermission = false
    private val permissionResults = mutableListOf<MethodChannel.Result>()

    private val tokenRefreshReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val token = intent.getStringExtra("token") ?: return
            pushChannel?.invokeMethod("onPushTokenRefresh", token)
        }
    }

    override fun onStart() {
        super.onStart()
        CallAlertManager.appInForeground = true
        CallAlertManager.silenceNextShow(false)
        maybeRequestNotificationPermission()
    }

    override fun onStop() {
        CallAlertManager.appInForeground = false
        if (ringingInApp && !getSystemService(PowerManager::class.java).isInteractive) {
            CallAlertManager.silenceNextShow(true)
        }
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        val filter = IntentFilter("com.iamxmm.battalk.FCM_TOKEN_REFRESH")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(tokenRefreshReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(tokenRefreshReceiver, filter)
        }
        sendPendingCallAction()
    }

    override fun onPause() {
        super.onPause()
        try { unregisterReceiver(tokenRefreshReceiver) } catch (_: Exception) {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ChatNotifications.createChannel(applicationContext)
        registerUpdateChannel(flutterEngine)
        registerRingtoneChannel(flutterEngine)
        registerCallAlertChannel(flutterEngine)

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
                    // 手机现在连的网络在哪个国家，没有就看 SIM 卡。不需要权限，没有电话功能时为空
                    "deviceRegion" -> {
                        val phone = getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
                        result.success(
                            phone?.networkCountryIso?.takeIf { it.isNotEmpty() } ?: phone?.simCountryIso ?: "",
                        )
                    }
                    "requestPushPermission" -> {
                        permissionResults.add(result)
                        maybeRequestNotificationPermission()
                        if (!requestingNotificationPermission) finishPermissionRequests()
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
                    "dismissCamera" -> {
                        // 结束 image_picker 打开的相机，它会收到「已取消」
                        finishActivity(IMAGE_PICKER_CAMERA_REQUEST)
                        result.success(null)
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
                    "startAlert" -> {
                        ringingInApp = true
                        result.success(alert.start())
                    }
                    "stopAlert" -> {
                        ringingInApp = false
                        alert.stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun registerCallAlertChannel(flutterEngine: FlutterEngine) {
        callEventsEnabled = false
        callAlertChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CALL_ALERT_CHANNEL).apply {
                setMethodCallHandler(::handleCallAlertMethod)
            }
        CallAlertManager.onEvent = callEventListener
    }

    /** 参数格式见 system_call_alert.dart */
    private fun handleCallAlertMethod(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        val callId = CallAlertRules.validCallId(args?.get("callId") as? String)
        when (call.method) {
            "capabilities" -> result.success(mapOf("system" to true, "reason" to null))
            "setReady" -> {
                // 旧的 Dart 只传一个布尔
                val ready = (args?.get("ready") ?: call.arguments) == true
                val userId = CallAlertRules.validUserId(args?.get("userId")?.toString())
                CallAlertManager.setReady(applicationContext, ready, userId)
                result.success(null)
            }
            "setFriendNames" -> {
                val friends = args.orEmpty().entries.mapNotNull { (id, name) ->
                    val userId = CallAlertRules.validUserId(id?.toString())
                    if (userId != null && name is String) userId to name else null
                }
                CallAlertManager.setFriendNames(applicationContext, friends.toMap())
                result.success(null)
            }
            "setNamePreview" -> {
                (call.arguments as? Boolean)?.let {
                    CallAlertManager.setNamePreview(applicationContext, it)
                }
                result.success(null)
            }
            "show" -> {
                val from = CallAlertRules.validUserId(args?.get("fromUserId")?.toString())
                val expMs = (args?.get("expMs") as? Number)?.toLong()
                result.success(
                    callId != null && from != null && expMs != null &&
                        CallAlertManager.show(applicationContext, callId, from, expMs)
                )
            }
            "end" -> {
                if (callId != null) {
                    CallAlertManager.end(applicationContext, callId, args?.get("reason") as? String)
                }
                result.success(null)
            }
            "takePending" -> {
                callEventsEnabled = true
                result.success(takePendingCall())
            }
            "ackPending" -> {
                CallAlertRules.validCallId(call.arguments as? String ?: args?.get("callId") as? String)
                    ?.let { CallAlertManager.markDelivered(applicationContext, it) }
                result.success(null)
            }
            "setBusy" -> {
                CallAlertManager.inCall = call.arguments == true
                if (!CallAlertManager.inCall) OngoingCallService.stop(applicationContext)
                result.success(null)
            }
            "startOngoing" -> {
                val peer = CallAlertRules.validUserId(args?.get("fromUserId")?.toString())
                result.success(
                    callId != null && peer != null &&
                        OngoingCallService.start(applicationContext, callId, peer)
                )
            }
            // iOS 专用
            "connected", "startOutgoing" -> result.success(null)
            "voipToken" -> result.success("")
            else -> result.notImplemented()
        }
    }

    /**
     * 正在响的不带 action；点过接听或挂断的带 action。到期前每次都返回，直到 Dart 用 ackPending 回执：
     * 取走不代表收到，Dart 等通道有超时。
     */
    private fun takePendingCall(): Map<String, Any?>? {
        val call = CallAlertManager.pending(applicationContext) ?: return null
        val action = when (call.state) {
            State.ANSWERED -> "answer"
            State.DECLINED -> "decline"
            else -> return callArguments(call)
        }
        return callArguments(call) + ("action" to action)
    }

    private fun callArguments(call: Call): Map<String, Any?> =
        mapOf("callId" to call.callId, "fromUserId" to call.fromUserId, "expMs" to CallAlertManager.expMs(call))

    /** 从来电界面接听后回到这里。只认 CallAlertManager 的记录，不认意图：这个界面对外导出。 */
    private fun sendPendingCallAction() {
        val call = CallAlertManager.pending(applicationContext) ?: return
        if (call.state == State.ANSWERED) sendCallEvent("onAnswer", call)
    }

    private fun sendCallEvent(method: String, call: Call) {
        if (!callEventsEnabled) return
        val arguments: Any = if (method == "onDecline" || method == "onHangup") call.callId else callArguments(call)
        callAlertChannel?.invokeMethod(method, arguments, object : MethodChannel.Result {
            override fun success(result: Any?) {
                CallAlertManager.markDelivered(applicationContext, call.callId)
            }

            // 没送到的留给下一次 takePending
            override fun error(code: String, message: String?, details: Any?) {}

            override fun notImplemented() {}
        })
    }

    /** 界面销毁后 Flutter 不会再来停，进程却可能还在 */
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        incomingCallAlert?.stop()
        ringingInApp = false
        CallAlertManager.inCall = false
        OngoingCallService.stop(applicationContext)
        callEventsEnabled = false
        callAlertChannel = null
        if (CallAlertManager.onEvent === callEventListener) CallAlertManager.onEvent = null
        finishPermissionRequests()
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
        if (requestingNotificationPermission) return
        requestingNotificationPermission = true
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_POST_NOTIFICATIONS
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_POST_NOTIFICATIONS) return
        requestingNotificationPermission = false
        finishPermissionRequests()
    }

    /** 回给 Dart 的是现在到底能不能发通知 */
    private fun finishPermissionRequests() {
        val enabled = NotificationManagerCompat.from(this).areNotificationsEnabled()
        permissionResults.forEach { it.success(enabled) }
        permissionResults.clear()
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
