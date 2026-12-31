// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.widget.Toast
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import com.iamxmm.battalk.CallAlertRules.Call
import com.iamxmm.battalk.CallAlertRules.PushAction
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
    private const val CHANNEL_QUIET = "call_quiet_v1"
    private const val CHANNEL_CONNECTING = "call_connecting_v1"
    private const val CHANNEL_MISSED = "call_missed_v1"

    // 带标签，和 MyFirebaseMessagingService 从 0 递增的编号互不影响
    private const val NOTIFICATION_TAG = "call"
    private const val ID_INCOMING = 1
    private const val ID_CONNECTING = 2
    private const val ID_MISSED = 3

    private const val SILENCE_WINDOW_MS = 5_000L

    private val VIBRATION = longArrayOf(0, 1000, 1000)
    private val main = Handler(Looper.getMainLooper())

    /** 主界面是否在前台，由 MainActivity 写。只放内存：进程没了就是不在前台。 */
    @Volatile var appInForeground = false

    /** 正在通话或呼出，由 Dart 写。同样只放内存：进程没了通话也就没了。 */
    @Volatile var inCall = false

    /** 用户在应用内响铃时按了电源键的时刻，见 [silenceNextShow] */
    @Volatile private var silencedAt: Long? = null

    /** 事件出口，MainActivity 在引擎就绪时设置。在主线程调用。 */
    @Volatile var onEvent: ((method: String, call: Call) -> Unit)? = null

    /** 全屏来电界面，来电结束时通知它关闭。在主线程调用。 */
    @Volatile var onCallClosed: ((callId: String) -> Unit)? = null

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun names(context: Context): SharedPreferences =
        context.getSharedPreferences(NAME_PREFS, Context.MODE_PRIVATE)

    private fun now() = SystemClock.elapsedRealtime()

    /** 本机存的是开机后的毫秒数，交给 Dart 时才换成 Unix 毫秒 */
    fun expMs(call: Call): Long = System.currentTimeMillis() + call.expAt - now()

    /** 日志只带通话号前 8 位 */
    private fun log(what: String, callId: String?) = Log.i(TAG, "$what ${callId?.take(8)}")

    // ---- 来自推送 ----

    /** 处理只带数据的来电类推送。返回 false 表示不是这类推送。 */
    fun handlePush(context: Context, data: Map<String, String>): Boolean {
        when (data["type"]) {
            "call" -> {
                val call = CallAlertRules.parseIncoming(data, now())
                if (call == null) {
                    Log.w(TAG, "来电推送不合规，忽略")
                } else {
                    val ready = prefs(context).getBoolean("ready", false)
                    val forUser = CallAlertRules.isForUser(data, currentUser(context))
                    val action = CallAlertRules.onPush(ready, forUser, appInForeground, inCall)
                    log("来电推送 $action", call.callId)
                    val tellDart = when (action) {
                        PushAction.IGNORE -> false
                        PushAction.NOTIFY_DART -> true
                        PushAction.RING -> ring(context, call, fromPush = true)
                    }
                    if (tellDart) emit("onIncoming", call)
                }
            }
            "call_end" -> CallAlertRules.parseEnd(data)?.let {
                log("来电结束推送", it.callId)
                handleEnd(context, it)
            }
            else -> return false
        }
        return true
    }

    @Synchronized
    private fun handleEnd(context: Context, end: CallAlertRules.End) {
        val current = load(context)
        val (next, missed) =
            CallAlertRules.afterEnd(current, end, appInForeground, now())
        save(context, next)
        if (current?.callId != end.callId) return
        withdraw(context, end.callId)
        if (missed) notify(context, ID_MISSED) { buildMissed(context, current) }
    }

    // ---- 来自 Dart ----

    /** [userId] 是当前登录的用户号，Dart 没有给时为空 */
    fun setReady(context: Context, ready: Boolean, userId: Long?) {
        val previous = currentUser(context)
        val editor = prefs(context).edit().putBoolean("ready", ready)
        if (userId == null) editor.remove("user_id") else editor.putLong("user_id", userId)
        editor.commit()
        saveNamePreview(context, CallAlertRules.previewFor(namePreview(context), userId))
        val switched = previous != null && userId != null && previous != userId
        if (!ready || switched) clear(context)
    }

    /** 为假时来电通知、锁屏界面、未接来电都不显示名字 */
    fun setNamePreview(context: Context, show: Boolean) =
        saveNamePreview(context, CallAlertRules.NamePreview(show, currentUser(context)))

    private fun namePreview(context: Context) = prefs(context).let {
        CallAlertRules.NamePreview(
            it.getBoolean("name_preview", true),
            it.getLong("name_preview_user", 0).takeIf { id -> id > 0 }
        )
    }

    private fun saveNamePreview(context: Context, preview: CallAlertRules.NamePreview) {
        prefs(context).edit()
            .putBoolean("name_preview", preview.show)
            .putLong("name_preview_user", preview.userId ?: 0)
            .commit()
    }

    private fun currentUser(context: Context): Long? =
        prefs(context).getLong("user_id", 0).takeIf { it > 0 }

    @Synchronized
    private fun clear(context: Context) {
        load(context)?.let { withdraw(context, it.callId) }
        manager(context).cancel(NOTIFICATION_TAG, ID_MISSED)
        save(context, null)
    }

    fun setFriendNames(context: Context, friends: Map<Long, String>) {
        val editor = names(context).edit().clear()
        friends.forEach { (id, name) ->
            CallAlertRules.cleanName(name)?.let { editor.putString(id.toString(), it) }
        }
        editor.apply()
    }

    /** 返回系统通知是否在呈现这通来电。为假时 Dart 改用应用内响铃。 */
    fun show(context: Context, callId: String, fromUserId: Long, expMs: Long): Boolean {
        val now = now()
        val quiet = silencedAt?.let { now - it < SILENCE_WINDOW_MS } == true
        silencedAt = null
        val call = Call(callId, fromUserId, now + expMs - System.currentTimeMillis())
        return ring(context, call, fromPush = false, quiet = quiet)
    }

    /**
     * 应用内响铃时用户按电源键，意思是别响了。应用随后转到后台，Dart 会马上调 [show]，
     * 那一次只留一条不出声、不点亮屏幕的通知。
     */
    fun silenceNextShow(silence: Boolean) {
        silencedAt = if (silence) now() else null
    }

    @Synchronized
    fun end(context: Context, callId: String, reason: String?) {
        val current = load(context)?.takeIf { it.callId == callId } ?: return
        save(context, CallAlertRules.afterDartEnd(current, reason))
        withdraw(context, callId)
    }

    @Synchronized
    fun pending(context: Context): Call? = CallAlertRules.pending(load(context), now())
        ?.also { log("待办 ${it.state}", it.callId) }

    /** Dart 已经收到用户点的操作，「正在接通」改由应用界面显示 */
    @Synchronized
    fun markDelivered(context: Context, callId: String) {
        val delivered = CallAlertRules.afterAck(load(context), callId) ?: return
        log("已交付 ${delivered.state}", callId)
        save(context, delivered)
        manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
    }

    // ---- 来自通知和全屏界面 ----

    fun callerName(context: Context, userId: Long): String =
        CallAlertRules.displayName(
            names(context).getString(userId.toString(), null), namePreview(context)
        )

    @Synchronized
    fun answerableCall(context: Context, callId: String?): Call? =
        load(context)?.takeIf { it.callId == callId && it.answerable(now()) }

    /** 屏幕已解锁、用户点了接听。来电已经结束时返回 false。 */
    @Synchronized
    fun answer(context: Context, callId: String): Boolean {
        val call = answerableCall(context, callId) ?: return false
        log("接听", callId)
        save(context, call.copy(state = State.ANSWERED))
        withdraw(context, callId)
        notify(context, ID_CONNECTING) { buildConnecting(context, call) }
        cancelAt(context, call.expAt)
        return true
    }

    /** 只撤掉本机的提醒。应用活着时顺带告诉 Dart，由它通知服务器。 */
    @Synchronized
    fun decline(context: Context, callId: String?) {
        val call = answerableCall(context, callId)
        if (call == null) {
            dropEnded(context, callId, tell = true)
            return
        }
        log("挂断", callId)
        val declined = call.copy(state = State.DECLINED)
        save(context, declined)
        withdraw(context, call.callId)
        emit("onDecline", declined)
    }

    /** 「正在通话」通知上的挂断。通话在 Dart 里，界面已经没了的话通话也没了，只收掉通知。 */
    fun hangup(context: Context, callId: String?) {
        val valid = CallAlertRules.validCallId(callId)
        if (valid == null || onEvent == null || !inCall) {
            OngoingCallService.stop(context)
            return
        }
        log("通知上挂断", valid)
        emit("onHangup", Call(valid, 0, 0))
    }

    /** 通知还在而来电已经不能操作（到期、重启过）：撤掉通知，[tell] 为真时提示用户 */
    @Synchronized
    fun dropEnded(context: Context, callId: String?, tell: Boolean) {
        val current = load(context)
        log("来电已失效", callId)
        if (current?.ringing(now()) != true) manager(context).cancel(NOTIFICATION_TAG, ID_INCOMING)
        if (!tell || !CallAlertRules.shouldTellEnded(current, callId)) return
        val app = context.applicationContext
        main.post { Toast.makeText(app, "通话已结束", Toast.LENGTH_SHORT).show() }
    }

    /** 安卓 8 以前的通知没有自带超时，到点由闹钟来撤 */
    @Synchronized
    fun handleTimeout(context: Context) {
        val call = load(context)
        val now = now()
        if (call?.ringing(now) != true) manager(context).cancel(NOTIFICATION_TAG, ID_INCOMING)
        if (call?.occupied(now) != true) manager(context).cancel(NOTIFICATION_TAG, ID_CONNECTING)
    }

    // ---- 内部 ----

    @Synchronized
    private fun ring(context: Context, call: Call, fromPush: Boolean, quiet: Boolean = false): Boolean {
        val now = now()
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
        val shown = if (quiet) {
            notify(context, ID_INCOMING) { buildQuiet(context, call) }
        } else {
            notify(context, ID_INCOMING) { buildIncoming(context, call, callStyle = true) } ||
                // 个别系统可能拒绝来电样式，退回普通高优先级通知
                notify(context, ID_INCOMING) { buildIncoming(context, call, callStyle = false) }
        }
        if (shown) cancelAt(context, call.ringUntil) else save(context, null)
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
        val quiet = NotificationChannel(
            CHANNEL_QUIET, "来电（不响铃）", NotificationManager.IMPORTANCE_LOW
        ).apply { setShowBadge(false) }
        val connecting = NotificationChannel(
            CHANNEL_CONNECTING, "正在接通", NotificationManager.IMPORTANCE_LOW
        ).apply { setShowBadge(false) }
        val missed = NotificationChannel(
            CHANNEL_MISSED, "未接来电", NotificationManager.IMPORTANCE_DEFAULT
        )
        manager(context).createNotificationChannels(listOf(incoming, quiet, connecting, missed))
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

    private fun declineIntent(context: Context, call: Call): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CallActionReceiver::class.java)
                .setAction(CallActionReceiver.ACTION_DECLINE)
                .putExtra(CallActionReceiver.EXTRA_CALL_ID, call.callId),
            immutable()
        )

    private fun incomingBuilder(context: Context, channel: String, call: Call) =
        NotificationCompat.Builder(context, channel)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(callerName(context, call.fromUserId))
            .setContentText("邀请你通话")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(screenIntent(context, call, answer = false))
            .setTimeoutAfter(maxOf(1, call.ringUntil - now()))

    /** 不能用来电样式：它必须带全屏意图，会把屏幕点亮 */
    private fun buildQuiet(context: Context, call: Call): Notification =
        incomingBuilder(context, CHANNEL_QUIET, call)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSilent(true)
            .addAction(0, "挂断", declineIntent(context, call))
            .addAction(0, "接听", screenIntent(context, call, answer = true))
            .build()

    private fun buildIncoming(context: Context, call: Call, callStyle: Boolean): Notification {
        val name = callerName(context, call.fromUserId)
        val open = screenIntent(context, call, answer = false)
        val answer = screenIntent(context, call, answer = true)
        val decline = declineIntent(context, call)
        val builder = incomingBuilder(context, CHANNEL_INCOMING, call)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            // 没有全屏权限时系统会自己去掉它并改成横幅，不抛异常，所以不用先判断权限
            .setFullScreenIntent(open, true)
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
            .setTimeoutAfter(maxOf(1, call.expAt - now()))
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

    private fun cancelAt(context: Context, at: Long) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) return
        val timeout = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CallActionReceiver::class.java).setAction(CallActionReceiver.ACTION_TIMEOUT),
            immutable()
        )
        context.getSystemService(AlarmManager::class.java)
            .setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, timeout)
    }

    /** 重启后开机时钟归零，之前存的到期时刻作废 */
    private fun bootCount(context: Context) =
        Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, 0)

    private fun load(context: Context): Call? {
        val prefs = prefs(context)
        if (prefs.getInt("boot", -1) != bootCount(context)) return null
        val callId = prefs.getString("call_id", null) ?: return null
        val state = State.entries.find { it.name == prefs.getString("state", null) } ?: return null
        return Call(
            callId,
            prefs.getLong("from_user_id", 0),
            prefs.getLong("exp_at", 0),
            state,
            prefs.getBoolean("delivered", false)
        )
    }

    private fun save(context: Context, call: Call?) {
        val editor = prefs(context).edit()
        if (call == null) {
            listOf("call_id", "from_user_id", "exp_at", "boot", "state", "delivered").forEach(editor::remove)
        } else {
            editor.putString("call_id", call.callId)
                .putLong("from_user_id", call.fromUserId)
                .putLong("exp_at", call.expAt)
                .putInt("boot", bootCount(context))
                .putString("state", call.state.name)
                .putBoolean("delivered", call.delivered)
        }
        // 随时可能被杀，等写完再返回
        editor.commit()
    }
}
