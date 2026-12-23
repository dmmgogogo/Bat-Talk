package com.iamxmm.battalk

import android.annotation.SuppressLint
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.media.AudioAttributes
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import com.iamxmm.battalk.CallAlertRules.Call
import com.iamxmm.battalk.CallAlertRules.State

/**
 * 应用不在前台时的来电：系统通知响铃、全屏来电界面、未接来电。
 *
 * 响铃期间进程可能被系统杀掉而通知还在，所以当前这通来电存在本机，不只放内存。
 */
internal object CallAlertManager {
    private const val TAG = "CallAlert"
    private const val PREFS = "call_alert"
    private const val NAME_PREFS = "call_alert_names"

    // 渠道建好后铃声和震动改不了，要改就换编号
    private const val CHANNEL_INCOMING = "call_incoming_v1"
    private const val CHANNEL_CONNECTING = "call_connecting_v1"
    private const val CHANNEL_MISSED = "call_missed_v1"

    // 带标签，和 MyFirebaseMessagingService 从 0 递增的编号互不影响
    private const val NOTIFICATION_TAG = "call"
    private const val ID_INCOMING = 1
    private const val ID_CONNECTING = 2
    private const val ID_MISSED = 3

    private val VIBRATION = longArrayOf(0, 1000, 1000)
    private val main = Handler(Looper.getMainLooper())

    /** 主界面是否在前台，由 MainActivity 写。只放内存：进程没了就是不在前台。 */
    @Volatile var appInForeground = false

    /** 事件出口，MainActivity 在引擎就绪时设置。在主线程调用。 */
    @Volatile var onEvent: ((method: String, call: Call) -> Unit)? = null

    /** 全屏来电界面，来电结束时通知它关闭。在主线程调用。 */
    @Volatile var onCallClosed: ((callId: String) -> Unit)? = null

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun names(context: Context): SharedPreferences =
        context.getSharedPreferences(NAME_PREFS, Context.MODE_PRIVATE)

    // ---- 来自推送 ----

    /** 处理只带数据的来电类推送。返回 false 表示不是这类推送。 */
    fun handlePush(context: Context, data: Map<String, String>): Boolean {
        when (data["type"]) {
            "call" -> {
                val call = CallAlertRules.parseIncoming(data, System.currentTimeMillis())
                if (call == null) {
                    Log.w(TAG, "来电推送不合规，忽略")
                } else if (!prefs(context).getBoolean("ready", false)) {
                    Log.i(TAG, "本机不能接听，忽略来电推送")
                } else if (appInForeground) {
                    emit("onIncoming", call)
                } else if (ring(context, call, fromPush = true)) {
                    emit("onIncoming", call)
                }
            }
            "call_end" -> CallAlertRules.parseEnd(data)?.let { handleEnd(context, it) }
            else -> return false
        }
        return true
    }

    @Synchronized
    private fun handleEnd(context: Context, end: CallAlertRules.End) {
        val current = load(context)
        val (next, missed) =
            CallAlertRules.afterEnd(current, end, appInForeground, System.currentTimeMillis())
        save(context, next)
        if (current?.callId != end.callId) return
        withdraw(context, end.callId)
        if (missed) notify(context, ID_MISSED) { buildMissed(context, current) }
    }

    // ---- 来自 Dart ----

    fun setReady(context: Context, ready: Boolean) {
        prefs(context).edit().putBoolean("ready", ready).commit()
        if (!ready) clear(context)
    }

    @Synchronized
    private fun clear(context: Context) {
        load(context)?.let { withdraw(context, it.callId) }
        save(context, null)
    }

    fun setFriendNames(context: Context, friends: Map<Long, String>) {
        val editor = names(context).edit().clear()
        friends.forEach { (id, name) ->
            CallAlertRules.cleanName(name)?.let { editor.putString(id.toString(), it) }
        }
        editor.apply()
    }

    /** 返回这通来电现在是否在响 */
    fun show(context: Context, callId: String, fromUserId: Long, expMs: Long): Boolean =
        ring(context, Call(callId, fromUserId, expMs), fromPush = false)

    @Synchronized
    fun end(context: Context, callId: String, reason: String?) {
        val current = load(context)?.takeIf { it.callId == callId } ?: return
        save(context, CallAlertRules.afterDartEnd(current, reason))
        withdraw(context, callId)
    }

    /** Dart 还不知道的来电：正在响的，或者用户已经点了接听、挂断的 */
    @Synchronized
    fun pending(context: Context): Call? {
        val now = System.currentTimeMillis()
        return load(context)?.takeIf {
            it.ringing(now) ||
                (!it.delivered && it.alive(now) && (it.state == State.ANSWERED || it.state == State.DECLINED))
        }
    }

    /** 用户点的操作已经交给 Dart，「正在接通」改由应用界面显示 */
    @Synchronized
    fun markDelivered(context: Context, callId: String) {
        val current = load(context)?.takeIf { it.callId == callId && it.state != State.RINGING } ?: return
        save(context, current.copy(delivered = true))
        manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
    }

    // ---- 来自通知和全屏界面 ----

    fun callerName(context: Context, userId: Long): String =
        names(context).getString(userId.toString(), null) ?: CallAlertRules.UNKNOWN_CALLER

    @Synchronized
    fun answerableCall(context: Context, callId: String?): Call? =
        load(context)?.takeIf { it.callId == callId && it.answerable(System.currentTimeMillis()) }

    /** 屏幕已解锁、用户点了接听。来电已经结束时返回 false。 */
    @Synchronized
    fun answer(context: Context, callId: String): Boolean {
        val call = answerableCall(context, callId) ?: return false
        save(context, call.copy(state = State.ANSWERED))
        withdraw(context, callId)
        notify(context, ID_CONNECTING) { buildConnecting(context, call) }
        cancelAt(context, call.expMs)
        return true
    }

    /** 只撤掉本机的提醒。应用活着时顺带告诉 Dart，由它通知服务器。 */
    @Synchronized
    fun decline(context: Context, callId: String?) {
        val call = answerableCall(context, callId) ?: return
        val declined = call.copy(state = State.DECLINED)
        save(context, declined)
        withdraw(context, call.callId)
        emit("onDecline", declined)
    }

    /** 安卓 8 以前的通知没有自带超时，到点由闹钟来撤 */
    @Synchronized
    fun handleTimeout(context: Context) {
        val call = load(context)
        val now = System.currentTimeMillis()
        if (call?.ringing(now) != true) manager(context).cancel(NOTIFICATION_TAG, ID_INCOMING)
        if (call?.occupied(now) != true) manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
    }

    // ---- 内部 ----

    @Synchronized
    private fun ring(context: Context, call: Call, fromPush: Boolean): Boolean {
        val now = System.currentTimeMillis()
        val current = load(context)
        if (!CallAlertRules.shouldRing(current, call, now, fromPush)) {
            return current?.callId == call.callId && current.ringing(now)
        }
        createChannels(context)
        if (!canAlert(context)) {
            Log.w(TAG, "通知或来电渠道被关闭，无法响铃")
            return false
        }
        save(context, call)
        manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
        val shown = notify(context, ID_INCOMING) { buildIncoming(context, call, callStyle = true) } ||
            // 个别系统可能拒绝来电样式，退回普通高优先级通知
            notify(context, ID_INCOMING) { buildIncoming(context, call, callStyle = false) }
        if (shown) cancelAt(context, call.ringUntilMs) else save(context, null)
        return shown
    }

    private fun withdraw(context: Context, callId: String) {
        manager(context).cancel(NOTIFICATION_TAG, ID_INCOMING)
        manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
        main.post { onCallClosed?.invoke(callId) }
    }

    private fun emit(method: String, call: Call) {
        main.post { onEvent?.invoke(method, call) }
    }

    private fun manager(context: Context) = NotificationManagerCompat.from(context)

    private fun canAlert(context: Context): Boolean {
        val manager = manager(context)
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        val channel = manager.getNotificationChannel(CHANNEL_INCOMING)
        return channel == null || channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    @SuppressLint("MissingPermission")
    private fun notify(context: Context, id: Int, build: () -> Notification): Boolean = try {
        createChannels(context)
        manager(context).notify(NOTIFICATION_TAG, id, build())
        true
    } catch (e: RuntimeException) {
        Log.e(TAG, "发通知失败", e)
        false
    }

    private fun createChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val incoming = NotificationChannel(
            CHANNEL_INCOMING, "来电", NotificationManager.IMPORTANCE_HIGH
        ).apply {
            setSound(
                Settings.System.DEFAULT_RINGTONE_URI,
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            )
            enableVibration(true)
            vibrationPattern = VIBRATION
            setShowBadge(false)
        }
        val connecting = NotificationChannel(
            CHANNEL_CONNECTING, "正在接通", NotificationManager.IMPORTANCE_LOW
        ).apply { setShowBadge(false) }
        val missed = NotificationChannel(
            CHANNEL_MISSED, "未接来电", NotificationManager.IMPORTANCE_DEFAULT
        )
        manager(context).createNotificationChannels(listOf(incoming, connecting, missed))
    }

    private fun immutable(flags: Int = PendingIntent.FLAG_UPDATE_CURRENT) =
        flags or PendingIntent.FLAG_IMMUTABLE

    private fun screenIntent(context: Context, call: Call, answer: Boolean): PendingIntent =
        PendingIntent.getActivity(
            context,
            if (answer) 1 else 0,
            Intent(context, IncomingCallActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                .putExtra(IncomingCallActivity.EXTRA_CALL_ID, call.callId)
                .putExtra(IncomingCallActivity.EXTRA_ANSWER, if (answer) 1 else 0),
            immutable()
        )

    private fun buildIncoming(context: Context, call: Call, callStyle: Boolean): Notification {
        val name = callerName(context, call.fromUserId)
        val open = screenIntent(context, call, answer = false)
        val answer = screenIntent(context, call, answer = true)
        val decline = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CallActionReceiver::class.java)
                .setAction(CallActionReceiver.ACTION_DECLINE)
                .putExtra(CallActionReceiver.EXTRA_CALL_ID, call.callId),
            immutable()
        )
        val builder = NotificationCompat.Builder(context, CHANNEL_INCOMING)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(name)
            .setContentText("邀请你通话")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(open)
            // 没有全屏权限时系统会自己去掉它并改成横幅，不抛异常，所以不用先判断权限
            .setFullScreenIntent(open, true)
            .setTimeoutAfter(maxOf(1, call.ringUntilMs - System.currentTimeMillis()))
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            builder.setSound(Settings.System.DEFAULT_RINGTONE_URI, AudioManager.STREAM_RING)
                .setVibrate(VIBRATION)
        }
        if (callStyle) {
            val person = Person.Builder().setName(name).setImportant(true).build()
            builder.setStyle(NotificationCompat.CallStyle.forIncomingCall(person, decline, answer))
        } else {
            builder.addAction(0, "挂断", decline).addAction(0, "接听", answer)
        }
        // 铃声由系统循环播放，进程被冻结也不受影响
        return builder.build().apply { flags = flags or Notification.FLAG_INSISTENT }
    }

    private fun buildConnecting(context: Context, call: Call): Notification =
        NotificationCompat.Builder(context, CHANNEL_CONNECTING)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(callerName(context, call.fromUserId))
            .setContentText("正在接通…")
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSilent(true)
            .setContentIntent(openApp(context))
            .setTimeoutAfter(maxOf(1, call.expMs - System.currentTimeMillis()))
            .build()

    private fun buildMissed(context: Context, call: Call): Notification =
        NotificationCompat.Builder(context, CHANNEL_MISSED)
            .setSmallIcon(android.R.drawable.stat_notify_missed_call)
            .setContentTitle("未接来电")
            .setContentText(callerName(context, call.fromUserId))
            .setCategory(NotificationCompat.CATEGORY_MISSED_CALL)
            .setAutoCancel(true)
            .setContentIntent(openApp(context))
            .build()

    /** 请求码用负数，避开 MyFirebaseMessagingService 从 0 递增的那些 */
    private fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
        context,
        -1,
        Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
        immutable()
    )

    private fun cancelAt(context: Context, atMs: Long) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) return
        val timeout = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CallActionReceiver::class.java).setAction(CallActionReceiver.ACTION_TIMEOUT),
            immutable()
        )
        context.getSystemService(AlarmManager::class.java)
            .setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMs, timeout)
    }

    private fun load(context: Context): Call? {
        val prefs = prefs(context)
        val callId = prefs.getString("call_id", null) ?: return null
        val state = State.entries.find { it.name == prefs.getString("state", null) } ?: return null
        return Call(
            callId,
            prefs.getLong("from_user_id", 0),
            prefs.getLong("exp_ms", 0),
            state,
            prefs.getBoolean("delivered", false)
        )
    }

    private fun save(context: Context, call: Call?) {
        val editor = prefs(context).edit()
        if (call == null) {
            listOf("call_id", "from_user_id", "exp_ms", "state", "delivered").forEach(editor::remove)
        } else {
            editor.putString("call_id", call.callId)
                .putLong("from_user_id", call.fromUserId)
                .putLong("exp_ms", call.expMs)
                .putString("state", call.state.name)
                .putBoolean("delivered", call.delivered)
        }
        // 随时可能被杀，等写完再返回
        editor.commit()
    }
}
