// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * 通话期间的前台服务：没有它，应用切到后台或锁屏后系统会让麦克风静音、断掉网络，
 * 对方听不到声音，过一会儿通话就断了。
 *
 * 只能在界面可见、已经有麦克风权限时启动，由 Dart 在拿到麦克风之后调用。
 */
class OngoingCallService : Service() {
    companion object {
        private const val TAG = "OngoingCall"
        private const val CHANNEL = "call_ongoing_v1"
        private const val NOTIFICATION_ID = 0x0CA11
        private const val EXTRA_CALL_ID = "call_id"
        private const val EXTRA_USER_ID = "user_id"

        /** 已经请求启动、[onStartCommand] 还没执行。这时调 stopService 会让系统判定违规而崩溃。 */
        @Volatile private var starting = false

        fun start(context: Context, callId: String, userId: Long): Boolean {
            // 安卓 14 起没有麦克风权限就启动会抛异常
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) !=
                PackageManager.PERMISSION_GRANTED
            ) return false
            return try {
                starting = true
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, OngoingCallService::class.java)
                        .putExtra(EXTRA_CALL_ID, callId)
                        .putExtra(EXTRA_USER_ID, userId)
                )
                true
            } catch (e: RuntimeException) {
                // 界面已经不可见时系统不让启动，通话照常
                starting = false
                Log.w(TAG, "启动失败", e)
                false
            }
        }

        /** 要先把 [CallAlertManager.inCall] 改成假：还没启动完的由它自己停。 */
        fun stop(context: Context) {
            if (!starting) context.stopService(Intent(context, OngoingCallService::class.java))
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        starting = false
        val callId = intent?.getStringExtra(EXTRA_CALL_ID).orEmpty()
        val userId = intent?.getLongExtra(EXTRA_USER_ID, 0) ?: 0
        try {
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            } else {
                0
            }
            ServiceCompat.startForeground(this, NOTIFICATION_ID, build(callId, userId), type)
        } catch (e: RuntimeException) {
            Log.w(TAG, "转为前台失败", e)
            stopSelf()
            return START_NOT_STICKY
        }
        // 启动途中就挂断了，见 [stop]
        if (!CallAlertManager.inCall) stopSelf()
        // 进程被杀后通话已经没了，不要再拉起来
        return START_NOT_STICKY
    }

    private fun build(callId: String, userId: Long): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "正在通话", NotificationManager.IMPORTANCE_LOW)
                    .apply { setShowBadge(false) }
            )
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(
            this, -2,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            flags
        )
        val hangup = PendingIntent.getBroadcast(
            this, 0,
            Intent(this, CallActionReceiver::class.java)
                .setAction(CallActionReceiver.ACTION_HANGUP)
                .putExtra(CallActionReceiver.EXTRA_CALL_ID, callId),
            flags
        )
        val name = CallAlertManager.callerName(this, userId)
        val builder = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(name)
            .setContentText("正在通话")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(open)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
        return builder
            .setStyle(
                NotificationCompat.CallStyle.forOngoingCall(
                    Person.Builder().setName(name).setImportant(true).build(), hangup
                )
            )
            .build()
    }
}
