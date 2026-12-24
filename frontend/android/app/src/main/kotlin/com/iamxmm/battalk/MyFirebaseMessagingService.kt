// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

class MyFirebaseMessagingService : FirebaseMessagingService() {

    companion object {
        private const val CHANNEL_ID = "bat_talk_default"
        private const val CHANNEL_NAME = "Bat Talk"
        private var notificationId = 0
    }

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        // 只带数据的来电推送由来电提醒处理；旧式来电推送带通知内容，仍走下面
        if (remoteMessage.notification == null && CallAlertManager.handlePush(this, remoteMessage.data)) return

        val title = remoteMessage.notification?.title
            ?: remoteMessage.data["title"]
            ?: "Bat Talk"
        val body = remoteMessage.notification?.body
            ?: remoteMessage.data["body"]
            ?: ""

        val pushType = remoteMessage.data["type"] ?: ""

        // 私聊：type=="message" 且正在查看同一个联系人 → 不弹
        if (pushType == "message") {
            val fromUserId = remoteMessage.data["from_user_id"]?.toIntOrNull()
            val activeId = MainActivity.activeContactId
            if (activeId != null && fromUserId != null && activeId == fromUserId) return
        }

        // 群聊：type=="group_message" 且正在查看同一个群 → 不弹
        if (pushType == "group_message") {
            val groupId = remoteMessage.data["group_id"]?.toIntOrNull()
            val activeGid = MainActivity.activeGroupId
            if (activeGid != null && groupId != null && activeGid == groupId) return
        }

        showNotification(title, body, remoteMessage.data)
    }

    override fun onNewToken(token: String) {
        // token 刷新时通过广播通知 MainActivity 转发给 Flutter
        val intent = android.content.Intent("com.iamxmm.battalk.FCM_TOKEN_REFRESH").apply {
            putExtra("token", token)
            setPackage(packageName)
        }
        sendBroadcast(intent)
    }

    private fun showNotification(title: String, body: String, data: Map<String, String>) {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                CHANNEL_NAME,
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                enableVibration(true)
                setShowBadge(true)
            }
            manager.createNotificationChannel(channel)
        }

        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            data.forEach { (k, v) -> putExtra(k, v) }
        }

        val pendingIntent = PendingIntent.getActivity(
            this,
            notificationId,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(body)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(pendingIntent)
            .build()

        manager.notify(notificationId++, notification)
    }
}
