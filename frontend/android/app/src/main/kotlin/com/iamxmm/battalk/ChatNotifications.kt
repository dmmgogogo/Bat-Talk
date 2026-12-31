// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build

/** 聊天通知的渠道。应用在后台时通知由系统弹，渠道要提前建好，否则落到不弹横幅的默认渠道。 */
object ChatNotifications {
    /** 和 AndroidManifest.xml 里的 default_notification_channel_id 一致 */
    const val CHANNEL_ID = "bat_talk_default"

    fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID, "Bat Talk", NotificationManager.IMPORTANCE_HIGH
        ).apply {
            enableVibration(true)
            setShowBadge(true)
        }
        context.getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }
}
